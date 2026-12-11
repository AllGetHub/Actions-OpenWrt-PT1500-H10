#!/bin/sh
#
# PT1500-H10 WAN 退避：主用 pon0(PPPoE) 不通时启用 lan4 备份，恢复后回切
#
# 设计要点：
#   - 用计数器而不是单次判断，避开 PPPoE 重拨十几秒的抖动
#   - 回切时先 ifdown wan4，避免两条默认路由并存（双 NAT 出口会让连接飘）
#   - 状态文件放 /tmp，重启清零
#
# cron: * * * * * /usr/bin/wan-failover.sh

STATE=/tmp/wan-failover.cnt
FAIL_TH=3     # 连续 3 分钟拨不上才切换
OK_TH=2       # 连续 2 分钟正常才回切

is_up() {
	ubus call "network.interface.$1" status 2>/dev/null | grep -q '"up": true'
}

cnt=$(cat "$STATE" 2>/dev/null || echo 0)
case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac

if is_up wan; then
	# 主用正常
	if [ "$cnt" -ge "$OK_TH" ] && is_up wan4; then
		ifdown wan4 2>/dev/null
		logger -t wan-failover "primary recovered, back to pon0"
	fi
	echo 0 > "$STATE"
else
	cnt=$((cnt + 1))
	echo "$cnt" > "$STATE"
	if [ "$cnt" -ge "$FAIL_TH" ]; then
		if ! is_up wan4; then
			uci set network.wan4.auto='1'
			uci commit network
			ifup wan4 2>/dev/null
			logger -t wan-failover "primary down ${cnt}x, failover to lan4"
		fi
	fi
fi
