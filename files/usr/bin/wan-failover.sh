#!/bin/sh
#
# PT1500-H10 主备 WAN 切换
#
# 拓扑前提：**只有一个宽带**，所以不做负载均衡，只做主备。
#   主用 wan   : pon0（光纤 PPPoE）
#   备用 wan4  : lan4 + DHCP  （接 CPE，或另一台猫的 LAN 口）
#   备用 wan4p : lan4 + PPPoE （另一台猫桥接，由本机拨号）
#   用哪个由 /etc/config/wan_failover 的 backup 决定：dhcp | pppoe | off
#
# 设计要点：
#   1) 事件驱动优先。netifd 对 PPPoE 掉线的判定（5 次 LCP echo ≈ 25 秒）本身
#      就是权威信号，hotplug 一响就响应，不再叠加分钟级二次确认。
#   2) 防抖靠「短暂等待自愈」，不靠大阈值。掉线后等 detect_delay 再确认，
#      多数 PPPoE 重拨 5~15 秒就能回来，等得住就不用切。
#   3) 回切要慢。主用 uptime ≥ back_delay 才拆备用。这段时间两条默认路由并存
#      是安全的：pon0 metric 0 压过 wan4 metric 40，流量早已回到光纤。
#   4) cron 每 2 分钟兜底，防 netifd 卡死不发 hotplug。
#
# 调用：
#   wan-failover.sh                     cron 兜底巡检
#   wan-failover.sh --event ifdown wan  hotplug 掉线
#   wan-failover.sh --event ifup   wan  hotplug 恢复
#
# 参数都在 /etc/config/wan_failover（sysupgrade 保留）。
# 不要在这个文件里改数字：/usr/bin 会被固件升级覆盖。

CFG=wan_failover
STATE=/tmp/wan_failover.state
IFACE_BK_DHCP=wan4
IFACE_BK_PPPOE=wan4p

log() { logger -t wan-failover "$*"; }
opt() { uci -q get "$CFG.settings.$1" 2>/dev/null; }

is_up() {
	ubus call "network.interface.$1" status 2>/dev/null | grep -q '"up": true'
}

# ubus 的 status 里带 uptime（秒），用它判断「稳定多久」。
# 不依赖 jsonfilter —— 默认镜像里不一定有这个二进制。
uptime_of() {
	ubus call "network.interface.$1" status 2>/dev/null \
		| sed -n 's/.*"uptime": *\([0-9][0-9]*\).*/\1/p'
}

backup_iface() {
	case "$(opt backup)" in
		pppoe) echo "$IFACE_BK_PPPOE" ;;
		off)   echo "" ;;
		*)     echo "$IFACE_BK_DHCP" ;;
	esac
}

start_backup() {
	B=$(backup_iface)
	if [ -z "$B" ]; then
		log "backup=off，不切换"
		return 0
	fi
	if is_up "$B"; then
		return 0
	fi
	uci set "network.$B.auto=1"
	uci commit network
	ifup "$B" >/dev/null 2>&1
	log "主用不可用 → 启用备用 $B"
}

stop_backup() {
	B=$(backup_iface)
	[ -z "$B" ] && return 0
	if is_up "$B"; then
		ifdown "$B" >/dev/null 2>&1
	fi
	# 关键：auto 也要复位。只 ifdown 不改 auto 的话，
	# 下次重启备用口会自己起来跟光纤抢默认路由。
	uci set "network.$B.auto=0"
	uci commit network
	log "主用已稳定 → 关闭备用 $B"
}

P=$(opt primary)
[ -n "$P" ] || P=wan

# ============ 事件模式（hotplug 调用）============
if [ "$1" = "--event" ]; then
	ACT="$2"
	EV_IF="$3"
	[ "$EV_IF" = "$P" ] || exit 0
	case "$ACT" in
	ifdown)
		# 明确放弃光纤的机器不做这套反应
		[ "$(opt prefer_primary)" = "0" ] && exit 0
		D=$(opt detect_delay)
		[ -n "$D" ] || D=15
		log "检测到 $P 掉线，等 ${D}s 看能否自愈"
		sleep "$D"
		if is_up "$P"; then
			log "$P 在 ${D}s 内自愈，不切换"
			exit 0
		fi
		start_backup
		;;
	ifup)
		BD=$(opt back_delay)
		[ -n "$BD" ] || BD=300
		log "$P 已恢复，uptime 满 ${BD}s 后关闭备用"
		;;
	esac
	exit 0
fi

# ============ cron 兜底 ============
[ "$(opt enabled)" = "1" ] || exit 0

if [ "$(opt prefer_primary)" = "0" ]; then
	start_backup
	exit 0
fi

NOW=$(date +%s)

if is_up "$P"; then
	rm -f "$STATE"
	U=$(uptime_of "$P")
	[ -n "$U" ] || U=0
	BD=$(opt back_delay)
	[ -n "$BD" ] || BD=300
	B=$(backup_iface)
	if [ -n "$B" ] && [ "$U" -ge "$BD" ] && is_up "$B"; then
		stop_backup
	fi
else
	# 记下「第一次看到 down」的时间戳；连续 down 超过 detect_delay 才切，
	# 避免 cron 正好撞上一次十来秒的短暂重拨
	FIRST=$(cat "$STATE" 2>/dev/null)
	case "$FIRST" in
		''|*[!0-9]*) FIRST=$NOW; echo "$NOW" > "$STATE" ;;
	esac
	D=$(opt detect_delay)
	[ -n "$D" ] || D=15
	if [ $((NOW - FIRST)) -ge "$D" ]; then
		start_backup
	fi
fi
