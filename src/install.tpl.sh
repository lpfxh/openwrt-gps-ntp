#!/bin/sh
# =====================================================================
#  OpenWrt / ImmortalWrt  +  USB GPS  ->  局域网 NTP 授时服务器 一键安装脚本
#
#  用法（路由器上，root）:
#      sh install.sh
#  可选环境变量（写在命令前面，例如  GPS_OFFSET=0.085 GPS_MODE=prefer sh install.sh）:
#      MIRROR       软件源镜像，默认 https://mirror.nju.edu.cn ；填 official 使用官方源
#      GPS_DEV      GPS 串口设备，默认 auto（自动识别 /dev/ttyACM0 或 /dev/ttyUSB0）
#      GPS_OFFSET   NMEA 延迟补偿（秒），默认 0.0；校准过的值可填在这里
#      GPS_MODE     noselect(仅监视,默认) / normal(普通参与) / prefer(主时间源)
#      NTP_SERVERS  上游网络时间服务器，默认 "ntp.aliyun.com ntp.tencent.com ntp.ntsc.ac.cn"
#      EXTRA_KMODS  额外 USB 串口驱动，例如 "ch341 pl2303 cp210x ftdi"（u-blox 不需要）
#      WITH_WEB     1=安装网页管理页面(默认)  0=不安装
#      DHCP_OPT42   1=通过本机 DHCP 下发 NTP 服务器地址(选项42)  0=不设置(默认)
#
#  脚本可重复执行（幂等），不会修改网络 / 防火墙 / 代理 等其它设置。
# =====================================================================

MIRROR="${MIRROR:-https://mirror.nju.edu.cn}"
GPS_DEV="${GPS_DEV:-auto}"
GPS_OFFSET="${GPS_OFFSET:-0.0}"
GPS_MODE="${GPS_MODE:-noselect}"
NTP_SERVERS="${NTP_SERVERS:-ntp.aliyun.com ntp.tencent.com ntp.ntsc.ac.cn}"
EXTRA_KMODS="${EXTRA_KMODS:-}"
WITH_WEB="${WITH_WEB:-1}"
DHCP_OPT42="${DHCP_OPT42:-0}"

TMPD=/tmp/gpsntp-install
KVER=$(uname -r)

log()  { echo "[gpsntp] $*"; }
warn() { echo "[gpsntp] 警告: $*" >&2; }
die()  { echo "[gpsntp] 错误: $*" >&2; exit 1; }

keep() {   # 加入升级保留列表
	grep -qxF "$1" /etc/sysupgrade.conf 2>/dev/null || echo "$1" >> /etc/sysupgrade.conf
}

[ "$(id -u)" = 0 ] || die "请使用 root 用户运行"
[ -f /etc/openwrt_release ] || die "这不是 OpenWrt 系统"
. /etc/openwrt_release
case "$GPS_MODE" in noselect|normal|prefer) ;; *) die "GPS_MODE 只能是 noselect / normal / prefer" ;; esac

rm -rf "$TMPD"; mkdir -p "$TMPD"
log "系统: $DISTRIB_DESCRIPTION  ($DISTRIB_TARGET, 内核 $KVER)"

# ---------------------------------------------------------------------
# 1. 软件包管理器 & 镜像源（使用临时源文件，不改动系统源配置）
# ---------------------------------------------------------------------
mirror_sed() {
	if [ "$MIRROR" = official ]; then cat
	else sed -E "s#https?://downloads\.(immortalwrt|openwrt)\.org#${MIRROR}/\1#g"
	fi
}

if command -v apk >/dev/null 2>&1; then
	PM=apk
	FEEDS="$TMPD/repos.list"
	cat /etc/apk/repositories.d/distfeeds.list 2>/dev/null | grep -v '^#' | grep . | mirror_sed > "$FEEDS"
	grep -v '^#' /etc/apk/repositories.d/customfeeds.list 2>/dev/null | grep . >> "$FEEDS"
	pm_update() { apk --repositories-file "$FEEDS" update >/dev/null 2>&1; }
	pm_add()    { apk --repositories-file "$FEEDS" add "$@"; }
	pm_avail()  { apk --repositories-file "$FEEDS" search -x "$1" 2>/dev/null | grep -q "^$1-[0-9]"; }
	pm_inst()   { apk info -e "$1" >/dev/null 2>&1; }
else
	PM=opkg
	FEEDS="$TMPD/opkg.conf"
	grep -v '^src' /etc/opkg.conf > "$FEEDS"
	mirror_sed < /etc/opkg/distfeeds.conf | grep '^src' >> "$FEEDS"
	grep '^src' /etc/opkg/customfeeds.conf 2>/dev/null >> "$FEEDS"
	pm_update() { opkg -f "$FEEDS" update >/dev/null 2>&1; }
	pm_add()    { opkg -f "$FEEDS" install "$@"; }
	pm_avail()  { opkg -f "$FEEDS" find "$1" 2>/dev/null | grep -q "^$1 - "; }
	pm_inst()   { opkg list-installed "$1" 2>/dev/null | grep -q "^$1 - "; }
fi
log "包管理器: $PM   镜像: $MIRROR"
log "更新软件源列表..."
pm_update || warn "部分软件源更新失败（通常不影响），继续"
pm_avail gpsd || die "无法从软件源获取软件包。请检查路由器能否上网/DNS 是否正常，或换 MIRROR=official 重试"

# ---------------------------------------------------------------------
# 2. USB 串口驱动（先走软件源；若固件是自编译导致内核哈希不匹配，
#    则从官方 kmods 归档中取同内核版本的模块，校验 vermagic 后加载）
# ---------------------------------------------------------------------
TARGET_BASE=$(grep -oE 'https?://[^ ]*/targets/[^ ]*/packages(/packages\.adb)?' "$FEEDS" | head -1 | sed -E 's#/packages(/packages\.adb)?$##')
REF_VERMAGIC=$(modinfo "$(ls /lib/modules/$KVER/*.ko 2>/dev/null | head -1)" 2>/dev/null | sed -n 's/^vermagic:[[:space:]]*//p')

kmod_from_archive() {   # $1=包名  $2=模块名
	local pkg=$1 mod=$2 idx dirs d list f w ko vm
	[ -n "$TARGET_BASE" ] || return 1
	idx=$(wget -q -T 20 -O - "$TARGET_BASE/kmods/" 2>/dev/null) || return 1
	dirs=$(echo "$idx" | grep -oE "href=\"$KVER-[^\"/]+/" | sed 's/^href="//; s#/$##' | sort -u)
	[ -n "$dirs" ] || { warn "归档中没有内核 $KVER 的模块目录"; return 1; }
	for d in $dirs; do
		list=$(wget -q -T 20 -O - "$TARGET_BASE/kmods/$d/" 2>/dev/null) || continue
		f=$(echo "$list" | grep -oE "href=\"$pkg[-_][0-9][^\"]*\.(apk|ipk)\"" | head -1 | sed 's/^href="//; s/"$//')
		[ -n "$f" ] || continue
		w="$TMPD/k-$mod"; rm -rf "$w"; mkdir -p "$w"
		wget -q -T 30 -O "$w/pkg" "$TARGET_BASE/kmods/$d/$f" || continue
		( cd "$w" && case "$f" in
			*.apk) apk extract --allow-untrusted pkg >/dev/null 2>&1 ;;
			*.ipk) tar -xzOf pkg ./data.tar.gz | tar -xzf - ;;
		esac )
		ko=$(find "$w" -name "$mod.ko" | head -1)
		[ -n "$ko" ] || continue
		vm=$(modinfo "$ko" 2>/dev/null | sed -n 's/^vermagic:[[:space:]]*//p')
		if [ -n "$REF_VERMAGIC" ] && [ "$vm" != "$REF_VERMAGIC" ]; then
			warn "$d/$f vermagic 不匹配（$vm），跳过"; continue
		fi
		insmod "$ko" 2>/dev/null || grep -q "^$(echo $mod | tr - _) " /proc/modules || { warn "$f 加载失败"; continue; }
		cp "$ko" "/lib/modules/$KVER/$mod.ko"
		keep "/lib/modules/$KVER/$mod.ko"
		log "已从归档 $d 安装 $mod.ko"
		return 0
	done
	return 1
}

install_kmod() {   # $1=包名  $2=模块名
	local pkg=$1 mod=$2
	if [ -e "/lib/modules/$KVER/$mod.ko" ]; then
		log "驱动 $mod 已存在"
	elif pm_avail "$pkg" && pm_add "$pkg" >/dev/null 2>&1 && [ -e "/lib/modules/$KVER/$mod.ko" ]; then
		log "驱动 $pkg 已从软件源安装"
	else
		log "软件源没有与当前内核匹配的 $pkg，尝试从 kmods 归档获取..."
		kmod_from_archive "$pkg" "$mod" || { warn "无法安装驱动 $pkg"; return 1; }
	fi
	echo "$mod" > "/etc/modules.d/60-gpsntp-$mod"
	keep "/etc/modules.d/60-gpsntp-$mod"
	grep -q "^$(echo $mod | tr - _) " /proc/modules || insmod "/lib/modules/$KVER/$mod.ko" 2>/dev/null
	return 0
}

install_kmod kmod-usb-acm cdc-acm
if [ -n "$EXTRA_KMODS" ]; then
	install_kmod kmod-usb-serial usbserial
	for k in $EXTRA_KMODS; do
		case "$k" in
			ch341)  install_kmod kmod-usb-serial-ch341  ch341 ;;
			pl2303) install_kmod kmod-usb-serial-pl2303 pl2303 ;;
			cp210x) install_kmod kmod-usb-serial-cp210x cp210x ;;
			ftdi)   install_kmod kmod-usb-serial-ftdi   ftdi_sio ;;
			*) warn "未知驱动 $k" ;;
		esac
	done
fi

# ---------------------------------------------------------------------
# 3. 软件包：gpsd + chrony (+ 网页)
# ---------------------------------------------------------------------
PKGS="gpsd chrony"
if [ "$WITH_WEB" = 1 ] && pm_inst luci-base; then
	PKGS="$PKGS luci-app-chrony"
	pm_avail luci-i18n-chrony-zh-cn && PKGS="$PKGS luci-i18n-chrony-zh-cn"
fi
log "安装软件包: $PKGS"
pm_add $PKGS >/dev/null 2>&1 || pm_add $PKGS || die "软件包安装失败"

# ---------------------------------------------------------------------
# 4. 识别 GPS 设备
# ---------------------------------------------------------------------
if [ "$GPS_DEV" = auto ]; then
	sleep 2
	GPS_DEV=""
	for d in /dev/ttyACM0 /dev/ttyUSB0 /dev/ttyACM1 /dev/ttyUSB1; do
		[ -e "$d" ] && { GPS_DEV=$d; break; }
	done
	if [ -z "$GPS_DEV" ]; then
		GPS_DEV=/dev/ttyACM0
		warn "没有找到 GPS 串口设备（请确认已插上 GPS），先按 $GPS_DEV 配置"
	fi
fi
log "GPS 设备: $GPS_DEV"

# ---------------------------------------------------------------------
# 5. 配置
# ---------------------------------------------------------------------
log "关闭系统自带 sysntpd（避免与 chrony 冲突）"
uci -q set system.ntp.enabled='0'
uci -q set system.ntp.enable_server='0'
uci commit system
/etc/init.d/sysntpd stop    >/dev/null 2>&1
/etc/init.d/sysntpd disable >/dev/null 2>&1

log "配置 gpsd"
uci -q get gpsd.core >/dev/null || uci set gpsd.core=gpsd
uci set gpsd.core.enabled='1'
uci set gpsd.core.port='2947'
uci set gpsd.core.listen_globally='0'
uci -q delete gpsd.core.devices
uci -q delete gpsd.core.device
uci add_list gpsd.core.devices="$GPS_DEV"
uci commit gpsd

log "配置 chrony 上游服务器: $NTP_SERVERS"
while uci -q delete chrony.@pool[0];   do :; done
while uci -q delete chrony.@server[0]; do :; done
for s in $NTP_SERVERS; do
	sec=$(uci add chrony server)
	uci set chrony.$sec.hostname="$s"
	uci set chrony.$sec.iburst='1'
	uci set chrony.$sec.maxpoll='10'
done
uci -q get chrony.allow >/dev/null || { uci set chrony.allow=allow; uci set chrony.allow.interface='lan'; }
uci commit chrony

log "写入 GPS 参考时钟到 /etc/chrony/chrony.conf（模式 $GPS_MODE，偏移 $GPS_OFFSET s）"
CONF=/etc/chrony/chrony.conf
sed -i '/^# >>> gpsntp/,/^# <<< gpsntp/d' "$CONF"
sed -i '/^refclock SHM 0/d; /^local stratum/d; /^# ---- GPS/d; /^# keep serving the LAN/d; /^noclientlog/d; /^# Don.t log client accesses/d' "$CONF"
REF="refclock SHM 0:perm=0666 refid GPS precision 1e-1 offset $GPS_OFFSET delay 0.2 poll 3"
case "$GPS_MODE" in
	prefer)   REF="$REF trust prefer" ;;
	noselect) REF="$REF noselect" ;;
esac
cat >> "$CONF" <<EOF
# >>> gpsntp (由 install.sh 生成，可在网页 服务->GPS 授时 中修改)
$REF
# GPS 与外网都不可用时，仍以本机时钟(stratum 10)为局域网授时
local stratum 10 orphan
# <<< gpsntp
EOF
keep "$CONF"

if [ "$DHCP_OPT42" = 1 ]; then
	LANIP=$(uci -q get network.lan.ipaddr | cut -d/ -f1)
	if [ -n "$LANIP" ]; then
		uci -q del_list dhcp.lan.dhcp_option="42,$LANIP"
		uci add_list dhcp.lan.dhcp_option="42,$LANIP"
		uci commit dhcp
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
		log "DHCP 选项 42 已设置为 $LANIP"
	else
		warn "LAN 不是静态地址，跳过 DHCP 选项 42"
	fi
fi

# ---------------------------------------------------------------------
# 6. 网页管理页面  (服务 -> GPS 授时)
# ---------------------------------------------------------------------
write_web_files() {
@@WEBFILES@@
}

if [ "$WITH_WEB" = 1 ] && pm_inst luci-base; then
	log "安装网页页面 服务 -> GPS 授时"
	mkdir -p /usr/share/rpcd/ucode /usr/share/rpcd/acl.d /usr/share/luci/menu.d /www/luci-static/resources/view/gpsntp
	write_web_files
	for f in /usr/share/rpcd/ucode/gpsntp.uc /usr/share/rpcd/acl.d/luci-app-gpsntp.json \
	         /usr/share/luci/menu.d/luci-app-gpsntp.json /www/luci-static/resources/view/gpsntp/status.js; do
		keep "$f"
	done
	if ! pm_inst rpcd-mod-ucode; then
		pm_add rpcd-mod-ucode >/dev/null 2>&1 || warn "缺少 rpcd-mod-ucode，网页 GPS 页面可能无法取数据"
	fi
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache
	/etc/init.d/rpcd restart >/dev/null 2>&1
elif [ "$WITH_WEB" = 1 ]; then
	warn "未安装 LuCI，跳过网页页面"
fi

# ---------------------------------------------------------------------
# 7. 启动服务（chronyd 先启动，以 0666 权限创建共享内存，gpsd 再接入）
# ---------------------------------------------------------------------
log "启动服务"
/etc/init.d/gpsd stop >/dev/null 2>&1
/etc/init.d/chronyd enable;  /etc/init.d/chronyd restart
sleep 2
/etc/init.d/gpsd enable;     /etc/init.d/gpsd restart
sleep 6

echo
log "================ 安装完成 ================"
pidof chronyd >/dev/null && log "chronyd: 运行中" || warn "chronyd 未运行，查看: logread | grep chrony"
pidof gpsd    >/dev/null && log "gpsd:    运行中" || warn "gpsd 未运行，查看: logread | grep gpsd"
chronyc -n sources 2>/dev/null
LANIP=$(ip -4 addr show br-lan 2>/dev/null | sed -n 's/.*inet \([0-9.]*\).*/\1/p' | head -1)
echo
log "局域网 NTP 服务器地址: ${LANIP:-<路由器LAN地址>}"
[ "$WITH_WEB" = 1 ] && log "网页管理: http://${LANIP:-<路由器LAN地址>}/  -> 服务 -> GPS 授时"
log "GPS 定位前列表里 GPS 显示 '?' 属正常，请把接收器放到窗边/室外。"
log "校准：先保持 noselect 运行 30 分钟以上，在网页中“填入建议值”，再切换为“主时间源”。"
rm -rf "$TMPD"
