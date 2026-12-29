#!/bin/bash
# SPDX-License-Identifier: MIT
# 私有扩展构建脚本（由上游 Scripts/Packages.sh 自动 source，保持上游文件零冲突）
# 1) 通用部分对所有编译目标生效（含 IPQ807X / AP8220 与 Cudy TR3000）
# 2) 下方 Cudy TR3000 专属部分由 WRT_CONFIG 严格隔离，不影响其他设备

# 通用网络调优：默认启用 TCP BBR（kmod-tcp-bbr 由 Config/PRIVATE.txt 内置并随 kmodloader 自动加载）
# 沿用 OpenWrt 默认 fq_codel 配合 Linux 6.18 内部 TCP pacing，与 WAN 口 SQM CAKE 兼容
mkdir -p ./files/etc/sysctl.d
cat > ./files/etc/sysctl.d/99-bbr.conf <<'EOF'
# Enable TCP BBR congestion control by default (Linux 6.18 internal pacing + fq_codel)
net.core.default_qdisc=fq_codel
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_slow_start_after_idle=0
EOF
echo "Applied common TCP BBR sysctl configuration (./files/etc/sysctl.d/99-bbr.conf)."

if [[ "${WRT_CONFIG:-}" != CUDY-TR3000* ]]; then
	return 0 2>/dev/null || exit 0
fi

echo "Applying Cudy TR3000 customizations..."

# 1. 引入 whzhni1/luci-app-tailscale（现代 LuCI 管理界面 + 内置 <10MB 核心热升级/回滚/apk 自更新）
# 方案 A：仅内置 LuCI 与运行依赖，不将 tailscaled 固化进只读 SquashFS，避免升级后浪费 ROM 空间
TS_LUCI_TMP="./package/.tmp-whzhni1-luci-app-tailscale"
rm -rf "$TS_LUCI_TMP" "./package/luci-app-tailscale"
git clone --depth=1 --single-branch --branch main \
	"https://github.com/whzhni1/luci-app-tailscale.git" "$TS_LUCI_TMP"
cp -rf "$TS_LUCI_TMP/luci-app-tailscale" "./package/luci-app-tailscale"
rm -rf "$TS_LUCI_TMP"

# 2. 根治 Cudy TR3000 (MT7981 GMAC0 + RTL8221B-VB-CG) 在 6.18 下 2500base-x→sgmii 首次建链 SerDes 错位问题
# 配合 6.18 已合入的 phylink/realtek in-band 补丁（737-01 / 789-v7.0 / 793-v7.0）：
# - 2.5G 时自动走 2500base-x outband
# - 1G/100M 时自动走 SGMII in-band，与 RTL8221B 芯片硬复位默认状态（0x70d0）一致，消除首次开机假 UP
TR3000_DTSI="./target/linux/mediatek/dts/mt7981b-cudy-tr3000-v1.dtsi"
if [ -f "$TR3000_DTSI" ] && ! grep -q 'managed = "in-band-status";' "$TR3000_DTSI"; then
	awk '{
		print
		if ($0 ~ /phy-mode = "2500base-x";/) {
			print "\t\tmanaged = \"in-band-status\";"
		}
	}' "$TR3000_DTSI" > "${TR3000_DTSI}.tmp" && mv -f "${TR3000_DTSI}.tmp" "$TR3000_DTSI"
	echo "Patched $TR3000_DTSI with managed = \"in-band-status\"; for gmac0"
fi

# 3. 注入 Cudy TR3000 (MT7981B / 512MB RAM / 2.5G WAN) 专属运行期调优配置
mkdir -p ./files/etc/sysctl.d ./files/etc/uci-defaults ./files/etc/hotplug.d/ieee80211

cat > ./files/etc/sysctl.d/99-cudy-tr3000.conf <<'EOF'
# Cudy TR3000 v1 (256MB / MT7981B / 512MB RAM / 2.5G WAN) 专属网络与内存调优
net.core.default_qdisc=fq_codel
net.core.rmem_max=4194304
net.core.wmem_max=4194304
net.core.netdev_max_backlog=4096
net.netfilter.nf_conntrack_max=65536
vm.swappiness=60
EOF

cat > ./files/etc/uci-defaults/99-cudy-tr3000-optimize <<'EOF'
#!/bin/sh
# Cudy TR3000 首次启动专属优化（仅执行一次，后续可由用户在 LuCI 自由修改）

# 1. 双核 Cortex-A53 开启 Packet Steering 均衡网络软中断
uci -q set network.globals.packet_steering='1'
uci -q commit network

# 2. 时区、可靠 NTP 源与 ZRAM 压缩内存配置（512MB RAM 防 OpenClash + Tailscale OOM）
uci -q set system.@system[0].zonename='Asia/Shanghai'
uci -q set system.@system[0].timezone='CST-8'
uci -q set system.@system[0].zram_comp_algo='lz4'
uci -q set system.@system[0].zram_size_mb='256'
uci -q delete system.ntp.server
uci -q add_list system.ntp.server='ntp.aliyun.com'
uci -q add_list system.ntp.server='ntp.tencent.com'
uci -q add_list system.ntp.server='time.apple.com'
uci -q add_list system.ntp.server='time.cloudflare.com'
uci -q set system.ntp.enabled='1'
uci -q commit system

# 3. 强制启用 LAN 口 DHCPv4（跳过 OpenWrt SNAPSHOT 异步 dhcp_probe 竞态，避免 OpenClash 重启 dnsmasq 后丢失 dhcp-range）
uci -q set dhcp.lan.force='1'
uci -q commit dhcp

# 4. 防火墙保持关闭硬件流表卸载 + 开启 FullCone（确保 OpenClash / SQM 正常生效）
uci -q set firewall.@defaults[0].flow_offloading='0'
uci -q set firewall.@defaults[0].flow_offloading_hw='0'
uci -q set firewall.@defaults[0].fullcone='1'
uci -q commit firewall

# 5. 若 /etc/config/wireless 已生成则立即触发一次首启 Wi-Fi 调优（与 hotplug 共用标记防重复）
if [ -x /etc/hotplug.d/ieee80211/99-cudy-tr3000-wifi ] && [ -s /etc/config/wireless ]; then
	ACTION=add /etc/hotplug.d/ieee80211/99-cudy-tr3000-wifi
fi

exit 0
EOF
chmod 0755 ./files/etc/uci-defaults/99-cudy-tr3000-optimize

# 4. 首次 Wi-Fi 设备就绪后自动配置 CN / 2.4G HE40 / 5G HE160（按 radio 仅执行一次，兼容异步固件加载且不覆盖用户后续修改）
cat > ./files/etc/hotplug.d/ieee80211/99-cudy-tr3000-wifi <<'EOF'
#!/bin/sh
[ "$ACTION" = "add" ] || exit 0
[ -s /etc/config/wireless ] || exit 0

MARKER_DIR="/etc/.tr3000-wifi-tuned"
mkdir -p "$MARKER_DIR"

. /lib/functions.sh
changed=0

tune_radio() {
	local sec="$1"
	local band country
	[ -f "$MARKER_DIR/$sec" ] && return 0

	config_get band "$sec" band
	config_get country "$sec" country

	case "$band" in
		2g)
			[ -z "$country" ] || [ "$country" = "US" ] && uci -q set "wireless.$sec.country=CN"
			uci -q set "wireless.$sec.htmode=HE40"
			uci -q delete "wireless.$sec.auto_htmode"
			uci -q delete "wireless.$sec.channels"
			touch "$MARKER_DIR/$sec"
			changed=1
			;;
		5g)
			[ -z "$country" ] || [ "$country" = "US" ] && uci -q set "wireless.$sec.country=CN"
			uci -q set "wireless.$sec.htmode=HE160"
			uci -q delete "wireless.$sec.auto_htmode"
			uci -q delete "wireless.$sec.channels"
			touch "$MARKER_DIR/$sec"
			changed=1
			;;
	esac
}

config_load wireless
config_foreach tune_radio wifi-device

if [ "$changed" = "1" ]; then
	uci -q commit wireless
fi

exit 0
EOF
chmod 0755 ./files/etc/hotplug.d/ieee80211/99-cudy-tr3000-wifi

echo "Cudy TR3000 customizations applied successfully!"
