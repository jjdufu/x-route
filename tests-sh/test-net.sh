#!/bin/sh
# shellcheck disable=SC2016,SC2317,SC2034
# XRouter: net.sh / vpnroutes.sh 模拟测试（假 ip / ndc / iptables，不触碰本机网络）
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; MOCK="$T/mock"; mkdir -p "$MOCK" "$T/proc/sys/net/ipv4/conf/xr0" "$T/proc/sys/net/ipv6/conf/xr0" "$T/proc/4321"
printf 'crosvm\0' > "$T/proc/4321/cmdline"
echo '4321 (crosvm) S 1 1 1 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 1 0 0 18446744073709551615 0 0 0 0 0 0 0 0 0 0 0 0 17 0 0 0 0 0 0' > "$T/proc/4321/stat"
fail=0; chk() { if eval "$1"; then :; else echo "FAIL: $1"; fail=1; fi; }
trap 'rm -rf "$T"' EXIT
echo 0 > "$T/proc/sys/net/ipv4/ip_forward"
export PATH="$ROOT/tests-sh/mock/net:$PATH" MOCK XR_DATA="$T/data" MODDIR="$ROOT/module" XR_SYSBIN="$ROOT/tests-sh/mock/net" XR_PROC="$T/proc" XR_PROC_BASE="$T/proc" XR_SYSNET="$T/sysnet"
CONF="$XR_DATA/config/config.conf"; RUN="$XR_DATA/run"; LOG="$XR_DATA/log/module.log"; mkdir -p "$XR_DATA/config" "$RUN" "$XR_DATA/log"
cp "$ROOT/module/config/config.conf" "$CONF"
NET="sh $ROOT/module/scripts/net.sh"
# 调用序列金样（tests-sh/golden/net-NN.calls）：每次清空 $MOCK/calls 之前与金样逐行比对；
# XR_GOLDEN_RECORD=1 时改为录制。临时目录路径替换为 @T@。
GOLD="$ROOT/tests-sh/golden"; seg=0
golden() { touch "$MOCK/calls"; sed -e "s#$T#@T@#g" "$MOCK/calls" > "$T/golden.cur"
  if [ -n "${XR_GOLDEN_RECORD:-}" ]; then mkdir -p "$GOLD"; cp "$T/golden.cur" "$GOLD/$1.calls"
  elif ! diff -u "$GOLD/$1.calls" "$T/golden.cur"; then echo "FAIL: 调用序列金样 $1"; fail=1; fi; }
rst() { seg=$((seg+1)); golden "net-$(printf %02d "$seg")"; : > "$MOCK/calls"; }
set_kv() { sh "$ROOT/module/scripts/xr" internal set-kv "$1" "$2" >/dev/null; }
FWD="$MOCK/XR_FWD"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"
echo "192.168.43.0/24 dev wlan1 proto static scope link" > "$MOCK/lnroutes"
echo "30: wlan1    inet 192.168.43.1/24 brd 192.168.43.255 scope global wlan1" > "$MOCK/addr.wlan1"
# 客侧上报的实际路由（含非法项，由运行时过滤）；默认路由应被忽略
mkdir -p "$RUN/guest/guest"
printf '%s\n' "10.8.0.0/24" "192.168.43.0/25" "8.8.8.0/24" "10.9.0.1/24" "bad" "172.29.233.0/24" "0.0.0.0/0" "0.0.0.0/1" "128.0.0.0/1" \
  "10.58.88.2" "10.1.2.3/32" "10.8.0.0/255.255.255.0" "2001:db8:10::/64" "2001:db8::5" "::/0" "::/1" "8000::/1" \
  "not-a-route" "gggg::1" "10.0.0.1/99" "fd7a:7872:e9::/64" "2001:db8:10::1/64" > "$RUN/guest/guest/openvpn.routes"

# 1. up（ndc 可用，热点暴露，蜂窝上游）
$NET up; chk '[ $? -eq 0 ]'
chk '[ "$(cat "$RUN/net.mode")" = ndc ] && [ "$(cat "$RUN/net.up_if")" = rmnet_data2 ]'
chk 'grep -q "^ip addr add 172.29.233.1/24 dev xr0" "$MOCK/calls" && grep -q "^ndc network interface add local xr0" "$MOCK/calls"'
chk 'grep -q "^ip rule add pref 4800 to 172.29.233.0/24 lookup local_network" "$MOCK/calls"'
chk 'grep -q "^ndc ipfwd enable xrouter" "$MOCK/calls" && grep -q "^ndc ipfwd add xr0 rmnet_data2" "$MOCK/calls"'
chk '[ -f "$MOCK/fwd_hook" ] && [ -f "$MOCK/nat_hook" ]'
chk 'grep -qx -- "-s 172.29.233.0/24 -o rmnet_data2 -j MASQUERADE" "$MOCK/XR_NAT"'
chk 'grep -q "10.8.0.0/24" "$RUN/routes.active" && grep -q "8.8.8.0/24" "$RUN/routes.active" && ! grep -q "0.0.0.0" "$RUN/routes.active"'
chk 'grep -qx "10.58.88.2/32" "$RUN/routes.active" && grep -qx "10.1.2.3/32" "$RUN/routes.active"'
chk 'grep -qx "2001:db8:10::/64" "$RUN/routes.active" && grep -qx "2001:db8::5/128" "$RUN/routes.active"'
chk '! grep -q "fd7a:7872:e9" "$RUN/routes.active" && ! grep -q "::/0" "$RUN/routes.active"'
chk 'grep -q "^ndc network route add local xr0 10.8.0.0/24 172.29.233.254" "$MOCK/calls" && grep -q "^ip rule add pref 4801 to 10.8.0.0/24 lookup local_network" "$MOCK/calls"'
chk 'grep -q "^ndc network route add local xr0 8.8.8.0/24 172.29.233.254" "$MOCK/calls"'
chk 'grep -q "^ndc network route add local xr0 10.58.88.2/32 172.29.233.254" "$MOCK/calls" && grep -q "^ip rule add pref 4801 to 10.58.88.2/32 lookup local_network" "$MOCK/calls"'
chk 'grep -q "^ndc network route add local xr0 2001:db8:10::/64 fd7a:7872:e9::254" "$MOCK/calls"'
chk 'grep -q "^ip -6 rule add pref 4801 to 2001:db8:10::/64 lookup local_network" "$MOCK/calls"'
chk 'grep -q "^ndc network route add local xr0 2001:db8::5/128 fd7a:7872:e9::254" "$MOCK/calls"'
chk 'grep -c "格式错误\|主机位\|重叠" "$LOG" | grep -qx 8'
# 与共享接口同网段：本地直连优先，记一条 INFO 而不是 ERROR；拒绝原因落盘到 routes.rejected
chk '! grep -q "192.168.43.0/25 与 192.168.43.1/24 重叠" "$LOG"'
chk 'grep -c "\[INFO\] \[vpn\] VPN 路由 192.168.43.0/25 与当前网络 192.168.43.1/24 同网段，本地直连优先" "$LOG" | grep -qx 1'
chk 'grep -q "^192.168.43.0/25	local	192.168.43.1/24$" "$RUN/routes.rejected" && grep -q "^bad	format	$" "$RUN/routes.rejected"'
# 再同步一次：拒绝结果不变 -> 文件不重写、日志不重复
mkdir -p "$T/sysnet/xr0"; touch -t 200001010000 "$RUN/routes.rejected"; $NET sync
chk '[ "$(grep -c "^ip -4 -o addr show dev wlan1" "$MOCK/calls")" -ge 2 ]'   # 确认这次 sync 真的跑了路由检查
chk '[ -n "$(find "$RUN/routes.rejected" -mtime +1000)" ]'
chk 'grep -c "格式错误\|主机位\|重叠" "$LOG" | grep -qx 8 && grep -c "本地直连优先" "$LOG" | grep -qx 1'
# 蜂窝上游 = WAN：出站放行、回包放行、入站丢弃（与 Wi-Fi 上游规则相同）
chk 'grep -qx -- "-i xr0 -o rmnet_data2 -j ACCEPT" "$FWD" && grep -qx -- "-i rmnet_data2 -o xr0 -j DROP" "$FWD"'
chk '! grep -q -- "-i rmnet+" "$FWD"'
# 第一条是流量统计（只计数后 RETURN），其后才是回包放行
chk '[ "$(sed -n 1p "$FWD")" = "-j XR_ACCT" ]'
chk '[ "$(sed -n 2p "$FWD")" = "-o xr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" ] && [ "$(sed -n 3p "$FWD")" = "-i xr0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT" ]'
chk '[ "$(sed -n 4p "$FWD")" = "-i xr0 -o rmnet_data2 -j ACCEPT" ]'
chk 'grep -qx -- "-i wlan1 -o xr0 -d 172.29.233.0/24 -j ACCEPT" "$FWD" && grep -qx -- "-i wlan1 -o xr0 -d 10.8.0.0/24 -j ACCEPT" "$FWD" && grep -qx -- "-i wlan1 -o xr0 -d 8.8.8.0/24 -j ACCEPT" "$FWD"'
chk 'grep -qx -- "-i wlan1 -o xr0 -d 10.58.88.2/32 -j ACCEPT" "$FWD" && grep -qx -- "-i wlan1 -o xr0 -d 10.1.2.3/32 -j ACCEPT" "$FWD"'
chk 'grep -qx -- "-i wlan1 -o xr0 -d 2001:db8:10::/64 -j ACCEPT" "$MOCK/XR_FWD6" && grep -qx -- "-i wlan1 -o xr0 -d 2001:db8::5/128 -j ACCEPT" "$MOCK/XR_FWD6"'
chk '[ "$(tail -2 "$FWD" | tr "\n" "|")" = "-o xr0 -j DROP|-i xr0 -j DROP|" ]'
chk '$NET status | grep -q "\"mode\":\"ndc\",\"up_if\":\"rmnet_data2\",\"expose\":\"lan\",\"expose_if\":\[\"wlan1\"\]"'
# 默认全局，但 VM 未就绪：不得安装接管规则，以免把手机上网搞断
chk '! grep -q "rule add pref 19080" "$MOCK/calls" && ! grep -q "rule add pref 19100" "$MOCK/calls" && [ ! -f "$RUN/net.gw" ]'

# 2. 上游切到 Wi-Fi，XR_EXPOSE=all -> Wi-Fi 也暴露；蜂窝永不暴露
set_kv XR_EXPOSE all
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup wlan0" > "$MOCK/iprule"
mkdir -p "$T/sysnet/xr0"; rst; $NET sync
chk 'grep -q "^ndc ipfwd remove xr0 rmnet_data2" "$MOCK/calls" && grep -q "^ndc ipfwd add xr0 wlan0" "$MOCK/calls"'
chk '[ "$(cat "$RUN/net.expose_if")" = "wlan0 wlan1 " ]'
chk 'grep -qx -- "-i wlan0 -o xr0 -d 10.8.0.0/24 -j ACCEPT" "$FWD"'
chk 'grep -qx -- "-i xr0 -o wlan0 -j ACCEPT" "$FWD" && grep -qx -- "-s 172.29.233.0/24 -o wlan0 -j MASQUERADE" "$MOCK/XR_NAT"'
chk '! grep -qx -- "-i wlan0 -o xr0 -j DROP" "$FWD"'   # all 明确放行了 Wi-Fi 上游局域网
set_kv XR_EXPOSE lan; $NET sync
chk 'grep -qx -- "-i wlan0 -o xr0 -j DROP" "$FWD" && ! grep -q -- "-i wlan0 -o xr0 -d" "$FWD"'   # Wi-Fi 上游同样默认不信任
set_kv XR_EXPOSE all
# 纯蜂窝 + 464xlat：IPv4 实际出口是 v4-rmnet_data2，出站/NAT/ipfwd 都要覆盖
echo "default dev v4-rmnet_data2 proto static scope link" > "$MOCK/rt.rmnet_data2"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"; rst; $NET sync
chk '[ "$(cat "$RUN/net.expose_if")" = "wlan1 " ] && ! grep -q -- "-i rmnet_data2 -o xr0 .*ACCEPT" "$FWD"'
chk '[ "$(cat "$RUN/net.up_out")" = "rmnet_data2 v4-rmnet_data2 " ]'
chk 'grep -q "^ndc ipfwd add xr0 rmnet_data2" "$MOCK/calls" && grep -q "^ndc ipfwd add xr0 v4-rmnet_data2" "$MOCK/calls" && grep -q "^ndc ipfwd remove xr0 wlan0" "$MOCK/calls"'
chk 'grep -qx -- "-s 172.29.233.0/24 -o v4-rmnet_data2 -j MASQUERADE" "$MOCK/XR_NAT" && grep -qx -- "-s 172.29.233.0/24 -o rmnet_data2 -j MASQUERADE" "$MOCK/XR_NAT"'
chk 'grep -qx -- "-i xr0 -o v4-rmnet_data2 -j ACCEPT" "$FWD" && grep -qx -- "-i v4-rmnet_data2 -o xr0 -j DROP" "$FWD" && grep -qx -- "-i rmnet_data2 -o xr0 -j DROP" "$FWD"'
# 464xlat 出口出现/消失（上游名不变）也要重建
rm -f "$MOCK/rt.rmnet_data2"; $NET sync
chk '[ "$(cat "$RUN/net.up_out")" = "rmnet_data2 " ] && ! grep -q v4-rmnet "$FWD"'
# 手机侧不改写 VM 的包：不限协议/端口、不打 MARK/DSCP/TOS；NAT 只按源网段。
# 唯一例外是 XR_MSS 链里按路径 MTU 钳制 SYN 的 MSS（不改载荷，只防大包被上游丢弃）
chk '! grep -v "XR_MSS" "$MOCK/calls" | grep -qE "^iptables .*(-t mangle|--dport|--sport|-p udp|-p tcp|MARK|DSCP|TCPMSS|TOS)"'
chk '[ -z "$(grep -v -- "^-s 172.29.233.0/24 -o [a-z0-9_-]* -j MASQUERADE$" "$MOCK/XR_NAT")" ]'
# 3. 固定热点网段重叠路由被拒绝；去掉 VPN 网段 -> 路由与规则撤销
echo "172.28.222.254/24" > "$RUN/net.hs_gw"
echo "172.28.222.0/24" >> "$RUN/guest/guest/openvpn.routes"; $NET sync
chk '! grep -q "172.28.222.0/24" "$RUN/routes.active" && grep -q "172.28.222.0/24 与 172.28.222.254/24 重叠" "$LOG"'
rm -f "$RUN/net.hs_gw"
set_kv XR_EXPOSE lan; : > "$RUN/guest/guest/openvpn.routes"; rst; $NET sync
chk 'grep -q "^ndc network route remove local xr0 10.8.0.0/24 172.29.233.254" "$MOCK/calls" && grep -q "^ip rule del pref 4801 to 10.8.0.0/24" "$MOCK/calls"'
chk '[ -z "$(cat "$RUN/routes.active")" ] && ! grep -q 10.8.0.0 "$FWD"'
XR_EXPOSE=local; set_kv XR_EXPOSE local; $NET sync
chk '! grep -q -- "-i wlan1" "$FWD" && [ "$(cat "$RUN/net.expose_if")" = " " -o -z "$(tr -d " " < "$RUN/net.expose_if")" ]'
# 4. down
rmdir "$T/sysnet/xr0"; rst; $NET down
chk '[ ! -f "$MOCK/fwd_hook" ] && [ ! -f "$MOCK/nat_hook" ] && [ ! -f "$MOCK/XR_FWD" ] && [ ! -f "$MOCK/XR_NAT" ]'
chk 'grep -q "^ip link del xr0" "$MOCK/calls" && grep -q "^ndc ipfwd disable xrouter" "$MOCK/calls" && grep -q "^ndc network interface remove local xr0" "$MOCK/calls"'
chk '! ls "$RUN"/net.* >/dev/null 2>&1 && [ ! -f "$RUN/net_watch.pid" ]'

# 5. ndc 不可用 -> table 97 回退，ip_forward 改写并在 down 时恢复
echo "10.8.0.0/24" > "$RUN/guest/guest/openvpn.routes"; rst
NDC_FAIL=1 $NET up
chk '[ "$(cat "$RUN/net.mode")" = fallback ] && [ "$(cat "$T/proc/sys/net/ipv4/ip_forward")" = 1 ]'
chk 'grep -q "^ip route replace 172.29.233.0/24 dev xr0 table 97" "$MOCK/calls" && grep -q "^ip rule add pref 4800 to 172.29.233.0/24 lookup 97" "$MOCK/calls"'
chk 'grep -q "^ip rule add pref 18900 iif xr0 lookup rmnet_data2" "$MOCK/calls"'
chk 'grep -q "^ip route replace 10.8.0.0/24 via 172.29.233.254 dev xr0 table 97" "$MOCK/calls" && grep -q "^ip rule add pref 4801 to 10.8.0.0/24 lookup 97" "$MOCK/calls"'
NDC_FAIL=1 $NET down
chk '[ "$(cat "$T/proc/sys/net/ipv4/ip_forward")" = 0 ] && grep -q "^ip route del 10.8.0.0/24 table 97" "$MOCK/calls"'

# 6. 运行模式：全局且就绪 -> 表 233 + pref 19100 + 热点进 xr0；旁路或未就绪则撤销
echo "default via 10.0.0.1" > "$MOCK/devrt.rmnet_data2"
echo "192.168.43.0/24 proto kernel scope link src 192.168.43.1" > "$MOCK/devrt.wlan1"
set_kv XR_MODE global
echo ready > "$RUN/state"
echo 4321 > "$RUN/crosvm.pid"
rst
# 保证 xr0 存在（上次 down 已删）
mkdir -p "$T/sysnet/xr0"
# 上一段 down 清掉了链，需要重新 up
$NET up
chk 'grep -q "^ip rule add pref 19080 fwmark 0x0/0x10000 lookup local_network$" "$MOCK/calls" && grep -q "ip rule add pref 19100 lookup 233" "$MOCK/calls"'
chk 'grep -q "^ip rule add pref 18800 iif xr0 lookup local_network" "$MOCK/calls"'
chk 'grep -q "^ip rule add pref 18900 iif xr0 lookup rmnet_data2" "$MOCK/calls"'
chk 'grep -q "ip route replace default via 172.29.233.254 dev xr0 src 172.29.233.1 table 233" "$MOCK/calls"'
chk 'grep -q "192.168.43.0/24 proto kernel scope link src 192.168.43.1 dev wlan1 table 233" "$MOCK/calls"'
chk '[ "$(cat "$RUN/net.gw")" = block ]'
# 虚拟机 IPv6 未开：本机 / 热点 IPv6 被拒绝（不绕过虚拟机），应用立即回落 IPv4；但本地直连网络（19080）优先直通
chk 'grep -q "^ip -6 route replace unreachable default table 233" "$MOCK/calls" && grep -q "^ip -6 rule add pref 19080 fwmark 0x0/0x10000 lookup local_network$" "$MOCK/calls" && grep -q "^ip -6 rule add pref 19100 lookup 233" "$MOCK/calls"'
chk 'grep -qx -- "-i wlan1 -o rmnet_data2 -j REJECT --reject-with icmp6-adm-prohibited" "$MOCK/XR_FWD6"'
chk '! grep -qx -- "-i xr0 -o rmnet_data2 -j ACCEPT" "$MOCK/XR_FWD6"'
chk 'grep -qx -- "-i wlan1 -o xr0 -j ACCEPT" "$FWD" && grep -qx -- "-i xr0 -o wlan1 -j ACCEPT" "$FWD"'
chk 'grep -qx -- "-i wlan1 -o rmnet_data2 -j DROP" "$FWD"'
# 未就绪立即撤销
rm -f "$RUN/state" "$RUN/crosvm.pid"; rst; $NET sync
chk 'grep -q "ip rule del pref 19100" "$MOCK/calls" && grep -q "ip rule del pref 19080" "$MOCK/calls" && grep -q "ip -6 rule del pref 19080" "$MOCK/calls" && [ ! -f "$RUN/net.gw" ]'
chk '! grep -qx -- "-i wlan1 -o rmnet_data2 -j DROP" "$FWD"'
# 旁路即使就绪也不接管
echo ready > "$RUN/state"; echo 4321 > "$RUN/crosvm.pid"
set_kv XR_MODE bypass; rst; $NET sync
chk '! grep -q "rule add pref 19080" "$MOCK/calls" && ! grep -q "pref 19100 lookup 233" "$MOCK/calls" && [ ! -f "$RUN/net.gw" ]'
# 仍不改写 VM 出站包（XR_MSS 的 MSS 钳制除外）
chk '! grep -v "XR_MSS" "$MOCK/calls" | grep -qE "^iptables .*(-t mangle|--dport|--sport|-p udp|-p tcp|MARK|DSCP|TCPMSS|TOS)"'
chk '! grep -q "^ip -6 rule add pref 19100" "$MOCK/calls" && ! grep -q -- "REJECT" "$MOCK/XR_FWD6"'
$NET down

# 7. IPv6 经邻居代理出网：客侧打开后从上游前缀取地址，不依赖 ip6tables nat；关掉后恢复拒绝
set_kv XR_MODE global; set_kv XR_EXPOSE lan
echo "default via fe80::1 dev rmnet_data2 proto ra metric 1024 pref medium" > "$MOCK/rt6.rmnet_data2"
echo "2409:8a00:1:2::/64 proto kernel metric 256 expires 7000sec pref medium" > "$MOCK/devrt6.main.rmnet_data2"
echo "2409:8a00:1:3::/64 proto static metric 1024 pref medium" > "$MOCK/devrt6.local_network.wlan1"
printf '%s\n' "2: rmnet_data2    inet6 fe80::abcd/64 scope link" "2: rmnet_data2    inet6 2409:8a00:1:2:1111:2222:3333:4444/64 scope global" > "$MOCK/addr6.rmnet_data2"
mkdir -p "$T/sysnet/xr0"; echo ready > "$RUN/state"; echo 4321 > "$RUN/crosvm.pid"; echo 1 > "$RUN/guest/guest/ipv6"
rst; $NET up
WAN="2409:8a00:0001:0002:5054:00ff:fe1d:e9fe"
chk 'grep -q "^ip -6 addr add fd7a:7872:e9::1/64 dev xr0 nodad" "$MOCK/calls" && [ "$(cat "$T/proc/sys/net/ipv6/conf/xr0/disable_ipv6")" = 0 ]'
chk 'grep -q "^ndc network route add local xr0 fd7a:7872:e9::/64" "$MOCK/calls" && grep -q "^ip -6 rule add pref 4800 to fd7a:7872:e9::/64 lookup local_network" "$MOCK/calls"'
chk 'grep -q "^ip -6 rule add pref 18800 iif xr0 lookup local_network" "$MOCK/calls" && grep -q "^ip -6 rule add pref 18900 iif xr0 lookup rmnet_data2" "$MOCK/calls"'
chk 'grep -q "^ip -6 route replace default via fd7a:7872:e9::254 dev xr0 src fd7a:7872:e9::1 table 233" "$MOCK/calls" && grep -q "^ip -6 rule add pref 19100 lookup 233" "$MOCK/calls"'
chk 'grep -q "^ip -6 route replace 2409:8a00:1:2::/64 proto kernel metric 256 pref medium dev rmnet_data2 table 233" "$MOCK/calls"'
chk 'grep -q "^ip -6 route replace 2409:8a00:1:3::/64 proto static metric 1024 pref medium dev wlan1 table 233" "$MOCK/calls"'
chk '[ "$(cat "$RUN/net.gw")" = v6 ] && [ -f "$MOCK/fwd6_hook" ] && [ -f "$RUN/net.v6proxy" ] && [ ! -f "$RUN/net.nat6" ]'
chk '[ "$(cat "$T/proc/sys/net/ipv6/conf/rmnet_data2/proxy_ndp")" = 1 ] && [ "$(cat "$T/proc/sys/net/ipv6/conf/all/forwarding")" = 1 ]'
chk 'grep -q "^ip -6 neigh replace proxy $WAN dev rmnet_data2" "$MOCK/calls"'
chk 'grep -q "^ip -6 route replace $WAN/128 dev xr0" "$MOCK/calls"'
chk '[ "$(cat "$RUN/guest/host/ipv6.wan")" = "$WAN/64" ] && grep -q "IPv6 邻居代理" "$LOG"'
chk '! grep -qE "^ip6tables .*?-t nat -[AN]" "$MOCK/calls" && [ ! -f "$MOCK/XR_NAT6" -o ! -s "$MOCK/XR_NAT6" ]'
chk 'grep -qx -- "-i xr0 -o rmnet_data2 -j ACCEPT" "$MOCK/XR_FWD6" && grep -qx -- "-i wlan1 -o xr0 -j ACCEPT" "$MOCK/XR_FWD6" && grep -qx -- "-i xr0 -o wlan1 -j ACCEPT" "$MOCK/XR_FWD6"'
chk 'grep -qx -- "-i wlan1 -o xr0 -d fd7a:7872:e9::/64 -j ACCEPT" "$MOCK/XR_FWD6" && grep -qx -- "-i rmnet_data2 -o xr0 -j DROP" "$MOCK/XR_FWD6"'
chk '[ "$(tail -2 "$MOCK/XR_FWD6" | tr "\n" "|")" = "-o xr0 -j DROP|-i xr0 -j DROP|" ]'
chk '$NET status | grep -q "\"gw\":\"v6\""'
# 客侧关闭 IPv6（不重启虚拟机）-> 拆除代理并拒绝旁路
echo 0 > "$RUN/guest/guest/ipv6"; rst; $NET sync
chk '[ "$(cat "$RUN/net.gw")" = block ] && [ ! -f "$RUN/net.v6proxy" ] && grep -q "^ip -6 route replace unreachable default table 233" "$MOCK/calls"'
chk '! grep -q "default via fd7a:7872:e9::254" "$MOCK/calls" && ! grep -qx -- "-i wlan1 -o xr0 -j ACCEPT" "$MOCK/XR_FWD6"'
chk 'grep -q "^ip -6 neigh del proxy $WAN dev rmnet_data2" "$MOCK/calls" && [ "$(cat "$T/proc/sys/net/ipv6/conf/rmnet_data2/proxy_ndp")" = 0 ]'
chk '[ ! -s "$RUN/guest/host/ipv6.wan" ]'
# 内核无 ip6 nat 时，只要有可共享前缀，仍走邻居代理
$NET down; echo 1 > "$RUN/guest/guest/ipv6"; mkdir -p "$T/sysnet/xr0"; rst
NAT6_FAIL=1 $NET up
chk '[ "$(cat "$RUN/net.gw")" = v6 ] && [ -f "$RUN/net.v6proxy" ] && [ ! -f "$RUN/net.nat6" ]'
chk '! grep -q "ip6tables nat 不可用" "$LOG" && grep -q "^ip -6 neigh replace proxy $WAN dev rmnet_data2" "$MOCK/calls"'
# 上游只有 /128：无法共享前缀，全局下只拦截
$NET down; printf '%s\n' "2: rmnet_data2    inet6 2409:8a00:1:2:1111:2222:3333:4444/128 scope global" > "$MOCK/addr6.rmnet_data2"
mkdir -p "$T/sysnet/xr0"; echo 1 > "$RUN/guest/guest/ipv6"; echo ready > "$RUN/state"; echo 4321 > "$RUN/crosvm.pid"
rst; $NET up
chk '[ "$(cat "$RUN/net.gw")" = block ] && [ ! -f "$RUN/net.v6proxy" ] && grep -q "没有可共享的 IPv6 前缀" "$LOG"'
chk 'grep -q "^ip -6 route replace unreachable default table 233" "$MOCK/calls"'
# 拦截时下游 IPv6 立即拒绝：导向表 235，再由 XR_FWD6 回 TCP RST / 管理禁止（不靠限速的 unreachable）
chk 'grep -q "^ip -6 rule add pref 19060 iif wlan1 lookup 235" "$MOCK/calls" && grep -q "^ip -6 route replace default dev xr0 table 235" "$MOCK/calls"'
chk 'grep -qx -- "-i wlan1 -o xr0 -p tcp -j REJECT --reject-with tcp-reset" "$MOCK/XR_FWD6" && grep -qx -- "-i wlan1 -o xr0 -j REJECT --reject-with icmp6-adm-prohibited" "$MOCK/XR_FWD6"'
# down 清理全部 IPv6 规则、链与表
rmdir "$T/sysnet/xr0" 2>/dev/null; rst; $NET down
chk 'grep -q "^ip -6 rule del pref 19100" "$MOCK/calls" && grep -q "^ip -6 route flush table 233" "$MOCK/calls" && grep -q "^ip -6 rule del pref 18800" "$MOCK/calls" && grep -q "^ip -6 rule del pref 18900" "$MOCK/calls" && grep -q "^ip -6 rule del pref 4800" "$MOCK/calls"'
chk '[ ! -f "$MOCK/fwd6_hook" ] && [ ! -f "$MOCK/XR_FWD6" ] && [ ! -f "$RUN/net.v6proxy" ]'
chk 'grep -q "^ndc network route remove local xr0 fd7a:7872:e9::/64" "$MOCK/calls"'

# MTU：xr0 与 OpenWrt eth0 跟随上游（网卡 MTU 与上游默认路由 mtu 取最小），上游切换时重设；SYN 按路径 MTU 钳制 MSS
set_kv XR_EXPOSE lan
mkdir -p "$T/sysnet/rmnet_data2" "$T/sysnet/wlan0"; echo 1500 > "$T/sysnet/rmnet_data2/mtu"; echo 1500 > "$T/sysnet/wlan0/mtu"
echo "default via 10.114.199.189 dev rmnet_data2 proto static mtu 1410" > "$MOCK/rt.rmnet_data2"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"; mkdir -p "$T/sysnet/xr0"; rst; $NET up
chk 'grep -q "^ip link set xr0 mtu 1410" "$MOCK/calls" && [ "$(cat "$RUN/net.mtu")" = 1410 ] && [ "$(cat "$RUN/guest/host/mtu")" = 1410 ]'
chk 'grep -q "^iptables -t mangle -A XR_MSS -o xr0 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" "$MOCK/calls"'
chk 'grep -q "^iptables -t mangle -A XR_MSS -o rmnet_data2 -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" "$MOCK/calls"'
chk 'grep -q "^ip6tables -t mangle -A XR_MSS -o xr0 " "$MOCK/calls" && grep -q "^iptables -t mangle -I POSTROUTING 1 -j XR_MSS" "$MOCK/calls"'
rm -f "$MOCK/rt.rmnet_data2"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup wlan0" > "$MOCK/iprule"; rst; $NET sync
chk 'grep -q "^ip link set xr0 mtu 1500" "$MOCK/calls" && [ "$(cat "$RUN/guest/host/mtu")" = 1500 ]'
echo 1280 > "$T/sysnet/wlan0/mtu"; echo 1200 > "$T/sysnet/wlan0/mtu"; rst; $NET sync
chk 'grep -q "^ip link set xr0 mtu 1280" "$MOCK/calls"'   # 下限 1280（IPv6 最小 MTU）
echo 1500 > "$T/sysnet/wlan0/mtu"; rst; $NET down
chk 'grep -q "^iptables -t mangle -D POSTROUTING -j XR_MSS" "$MOCK/calls" && grep -q "^iptables -t mangle -X XR_MSS" "$MOCK/calls"'
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"

# 调试模式：命令、返回值、错误输出与判断依据写入 debug.log；关闭时不写
rm -f "$XR_DATA/log/debug.log"; rst; $NET up; $NET down
chk '[ ! -f "$XR_DATA/log/debug.log" ]'
set_kv XR_DEBUG 1; rst; $NET up
chk 'grep -q "\[cmd\] rc=0 ip addr add 172.29.233.1/24 dev xr0" "$XR_DATA/log/debug.log"'
chk 'grep -q "\[net\] 同步：上游=rmnet_data2" "$XR_DATA/log/debug.log" && grep -q "接管=block（模式=global" "$XR_DATA/log/debug.log"'
chk 'grep -q "IPv6 拦截：" "$XR_DATA/log/debug.log" && grep -q "\[sysctl\] rc=" "$XR_DATA/log/debug.log"'
$NET down
# 预期内的幂等失败（删除到不存在、重复建链）不写 debug.log；真正的失败照常写（需求 4c）
: > "$XR_DATA/log/debug.log"; rst; IP_NOISE=1 $NET up 2>/dev/null; IP_NOISE=1 $NET up 2>/dev/null; IP_NOISE=1 $NET down 2>/dev/null
chk 'grep -q "^ip rule del" "$MOCK/calls" && grep -q "^iptables -N XR_ACCT" "$MOCK/calls"'
chk '! grep -q "No such file or directory" "$XR_DATA/log/debug.log" && ! grep -q "Chain already exists" "$XR_DATA/log/debug.log"'
: > "$XR_DATA/log/debug.log"; rst; IP_NOISE=1 ADDR_ADD_FAIL=1 $NET up 2>/dev/null; $NET down
chk 'grep -q "rc=2 ip addr add 172.29.233.1/24 dev xr0 | stderr: RTNETLINK answers: File exists" "$XR_DATA/log/debug.log"'
# 没有 ip6 nat 表的机型：只探测一次，之后既不去删 XR_NAT6 挂钩，调试日志里也不出现相关错误
: > "$XR_DATA/log/debug.log"; rst; NAT6_FAIL=1 $NET up; NAT6_FAIL=1 $NET sync; NAT6_FAIL=1 $NET down
chk '! grep -q "XR_NAT6" "$XR_DATA/log/debug.log" && [ "$(grep -c "^ip6tables .*-t nat" "$MOCK/calls")" -le 1 ]'
sh "$ROOT/module/scripts/xr" set XR_DEBUG 0 >/dev/null

# 对时：控制目录里的 host/time 过期（≥30 分钟）或在未来时才重写，平时不写盘
mkdir -p "$RUN/guest/host"; rm -f "$RUN/guest/host/time"
$NET sync; chk '[ "$(cat "$RUN/guest/host/time")" -ge "$(( $(date +%s) - 5 ))" ]'
echo 123 > "$RUN/guest/host/time"; $NET sync; chk '[ "$(cat "$RUN/guest/host/time")" -gt 123 ]'
t0="$(( $(date +%s) - 60 ))"; echo "$t0" > "$RUN/guest/host/time"; $NET sync; chk '[ "$(cat "$RUN/guest/host/time")" = "$t0" ]'
tf="$(( $(date +%s) + 86400 ))"; echo "$tf" > "$RUN/guest/host/time"; $NET sync; chk '[ "$(cat "$RUN/guest/host/time")" -lt "$tf" ]'

rst

# 切换与预备态修复回归：未就绪不降 xr0 MTU、就绪后下沉；全局 DNS 劫持/SNAT/IPv6 拒绝、孤立非 SYN 包 RST、上游切换递增 net.gen
rm -f "$RUN/state" "$RUN/crosvm.pid" "$RUN/guest/guest/ipv6"
set_kv XR_MODE global
echo "default via 10.114.199.189 dev rmnet_data2 proto static mtu 1410" > "$MOCK/rt.rmnet_data2"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"
mkdir -p "$T/sysnet/xr0"; echo 1500 > "$T/sysnet/xr0/mtu"; : > "$MOCK/calls"; $NET up
chk '! grep -q "^ip link set xr0 mtu " "$MOCK/calls" && [ "$(cat "$T/sysnet/xr0/mtu")" = 1500 ] && [ "$(cat "$RUN/guest/host/mtu")" = 1410 ]'
echo ready > "$RUN/state"; echo 4321 > "$RUN/crosvm.pid"; : > "$MOCK/calls"; $NET sync
chk 'grep -q "^ip link set xr0 mtu 1410" "$MOCK/calls" && [ "$(cat "$RUN/net.mtu")" = 1410 ]'
chk 'grep -q "^ip rule add pref 4802 iif lo to 198.18.0.0/15 lookup 233" "$MOCK/calls"'
chk '[ -f "$MOCK/dns_hook" ] && grep -qx -- "-o p2p+ -j RETURN" "$MOCK/XR_DNS" && grep -qx -- "-o wifi-aware+ -j RETURN" "$MOCK/XR_DNS" && grep -qx -- "-p udp --dport 53 -j DNAT --to-destination 172.29.233.254:53" "$MOCK/XR_DNS" && grep -qx -- "-p tcp --dport 53 -j DNAT --to-destination 172.29.233.254:53" "$MOCK/XR_DNS"'
chk 'grep -qx -- "-o xr0 -p udp --dport 53 -j SNAT --to-source 172.29.233.1" "$MOCK/XR_NAT" && grep -qx -- "-o xr0 -p tcp --dport 53 -j SNAT --to-source 172.29.233.1" "$MOCK/XR_NAT"'
chk 'grep -qx -- "-j XR_OUT6" "$MOCK/hook6.OUTPUT" && grep -qx -- "-o p2p+ -j RETURN" "$MOCK/XR_OUT6" && grep -qx -- "-o wifi-aware+ -j RETURN" "$MOCK/XR_OUT6" && grep -qx -- "-p udp --dport 53 -j REJECT --reject-with icmp6-adm-prohibited" "$MOCK/XR_OUT6" && grep -qx -- "-p tcp --dport 53 -j REJECT --reject-with tcp-reset" "$MOCK/XR_OUT6"'
chk 'grep -qx -- "-o rmnet_data2 -d 2000::/3 -m owner --uid-owner 10000-2147483647 -p tcp -j REJECT --reject-with tcp-reset" "$MOCK/XR_OUT6"'
chk 'grep -qx -- "-o rmnet_data2 -d 2000::/3 -m owner --uid-owner 10000-2147483647 -j REJECT --reject-with icmp6-adm-prohibited" "$MOCK/XR_OUT6"'
chk 'grep -qx -- "-i xr0 -p tcp ! --syn -m conntrack --ctstate NEW -j REJECT --reject-with tcp-reset" "$FWD"'
chk 'grep -qx -- "-i xr0 -o rmnet_data2 -d 10.0.0.0/8 -p tcp -j REJECT --reject-with tcp-reset" "$FWD"'
chk 'grep -qx -- "-i xr0 -o rmnet_data2 -d 172.16.0.0/12 -p tcp -j REJECT --reject-with tcp-reset" "$FWD"'
chk 'grep -qx -- "-i xr0 -o rmnet_data2 -d 192.168.0.0/16 -p tcp -j REJECT --reject-with tcp-reset" "$FWD"'
chk 'grep -qx -- "-i xr0 -o rmnet_data2 -d 192.168.0.0/16 -j REJECT --reject-with icmp-host-unreachable" "$FWD"'
gen0="$(cat "$RUN/net.gen" 2>/dev/null || echo "0 none")"; g0="${gen0%% *}"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup wlan0" > "$MOCK/iprule"; : > "$MOCK/calls"; $NET sync
gen1="$(cat "$RUN/net.gen" 2>/dev/null || echo "0 none")"; g1="${gen1%% *}"
chk '[ "$g1" -gt "$g0" ] && [ "$(cat "$RUN/guest/host/net.gen")" = "$gen1" ]'
chk '! grep -q -- "-o wlan0 -d 192.168.0.0/16" "$FWD"'
# 切网零丢包顺序：新出口 XR_FWD 放行规则必须先于 ip rule 18900 切流生效
ln_fwd="$(grep -n "^iptables -A XR_FWD -i xr0 -o wlan0 -j ACCEPT$" "$MOCK/calls" | head -n 1 | cut -d: -f1)"
ln_rul="$(grep -n "^ip rule add pref 18900 iif xr0 lookup wlan0$" "$MOCK/calls" | head -n 1 | cut -d: -f1)"
chk '[ -n "$ln_fwd" ] && [ -n "$ln_rul" ] && [ "$ln_fwd" -lt "$ln_rul" ]'
# 客侧启用可用 IPv6 前缀（gw=v6）：撤掉 XR_OUT6，但保留 v4 XR_DNS 与 4802 Fake-IP 规则
printf '%s\n' "2: wlan0    inet6 2409:8a00:1:2:1111:2222:3333:4444/64 scope global" > "$MOCK/addr6.wlan0"
echo "default via fe80::1 dev wlan0 proto ra metric 1024 pref medium" > "$MOCK/rt6.wlan0"
echo "2409:8a00:1:2::/64 proto kernel metric 256 pref medium" > "$MOCK/devrt6.main.wlan0"
echo "1" > "$RUN/guest/guest/ipv6"; $NET sync
chk '[ "$(cat "$RUN/net.gw")" = v6 ] && ! grep -qx -- "-j XR_OUT6" "$MOCK/hook6.OUTPUT" 2>/dev/null && [ -f "$MOCK/dns_hook" ]'
# 切回旁路模式：撤掉 XR_DNS、4802 Fake-IP 规则、端口 53 SNAT 与 ! --syn tcp-reset
: > "$MOCK/calls"; set_kv XR_MODE bypass; $NET sync
chk 'grep -q "^ip rule del pref 4802$" "$MOCK/calls" && [ ! -f "$MOCK/dns_hook" ] && ! grep -q -- "--dport 53" "$MOCK/XR_NAT" && ! grep -q -- "tcp-reset" "$FWD"'
# 两段式上游切换（wlan0 -> 无 -> rmnet_data2）：断网写 none 且保留 18800 + 安装 18900 unreachable 防回环；恢复时再次递增 net.gen
: > "$MOCK/calls"; : > "$MOCK/iprule"; $NET sync
gen_off="$(cat "$RUN/net.gen" 2>/dev/null || echo "0 none")"; g_off="${gen_off%% *}"
chk '[ "$g_off" -gt "$g1" ] && [ "${gen_off#* }" = none ] && [ "$(cat "$RUN/guest/host/net.gen")" = "$gen_off" ]'
chk 'grep -qx "ip rule add pref 18800 iif xr0 lookup local_network" "$MOCK/calls"'
chk 'grep -qx "ip rule add pref 18900 iif xr0 unreachable" "$MOCK/calls" && grep -qx "ip -6 rule add pref 18900 iif xr0 unreachable" "$MOCK/calls"'
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"; $NET sync
gen_on="$(cat "$RUN/net.gen" 2>/dev/null || echo "0 none")"; g_on="${gen_on%% *}"
chk '[ "$g_on" -gt "$g_off" ] && [ "${gen_on#* }" = rmnet_data2 ] && [ "$(cat "$RUN/guest/host/net.gen")" = "$gen_on" ]'
# CarLink / Wi-Fi Direct (p2p0)：蜂窝上游不变时动态拉起与断开
# 1) P2P 未拉起前：OpenVPN 推送的 192.168.49.0/24 与 10.58.88.0/24 均正常生效
set_kv XR_EXPOSE lan
set_kv XR_MODE global
echo "0" > "$RUN/guest/guest/ipv6"
echo "192.168.44.0/24 dev wlan1 proto static scope link" > "$MOCK/lnroutes"
echo "30: wlan1    inet 192.168.44.1/24 scope global wlan1" > "$MOCK/addr.wlan1"
rm -f "$MOCK/rt6.local_network" "$MOCK/addr.p2p0" "$MOCK/devrt.p2p0" "$MOCK/devrt6.local_network.p2p0"
printf '%s\n' "10.58.88.0/24" "192.168.49.0/24" > "$RUN/guest/guest/openvpn.routes"
: > "$MOCK/calls"; $NET sync
chk 'grep -qx "192.168.49.0/24" "$RUN/routes.active" && grep -qx "10.58.88.0/24" "$RUN/routes.active"'
local_before="$(cat "$RUN/net.local")"
gen_p2p0="$(cat "$RUN/net.gen")"
# 19080 本地直连规则必须先于 19100 全局兜底规则安装，确保 P2P 首包零延迟直通无竞态窗口
ln_loc4="$(grep -n "^ip rule add pref 19080 fwmark 0x0/0x10000 lookup local_network$" "$MOCK/calls" | head -n 1 | cut -d: -f1)"
ln_gw4="$(grep -n "^ip rule add pref 19100 lookup 233$" "$MOCK/calls" | head -n 1 | cut -d: -f1)"
ln_loc6="$(grep -n "^ip -6 rule add pref 19080 fwmark 0x0/0x10000 lookup local_network$" "$MOCK/calls" | head -n 1 | cut -d: -f1)"
ln_gw6="$(grep -n "^ip -6 rule add pref 19100 lookup 233$" "$MOCK/calls" | head -n 1 | cut -d: -f1)"
chk '[ -n "$ln_loc4" ] && [ -n "$ln_gw4" ] && [ "$ln_loc4" -lt "$ln_gw4" ] && [ -n "$ln_loc6" ] && [ -n "$ln_gw6" ] && [ "$ln_loc6" -lt "$ln_gw6" ]'
# 2) 车联以 CLIENT 加入车机 P2P（蜂窝上游 rmnet_data2 不变）：不暴露管理面、不进 XR_FWD/19060、冲突的 4801 VPN 路由自动退让、table 233 同步双栈直连路由，且不递增 net.gen
echo "192.168.49.0/24 proto kernel scope link src 192.168.49.115" > "$MOCK/devrt.p2p0"
echo "fe80::/64 proto static metric 1024 pref medium" > "$MOCK/devrt6.local_network.p2p0"
echo "fe80::/64 dev p2p0 proto static metric 1024 pref medium" > "$MOCK/rt6.local_network"
echo "31: p2p0    inet 192.168.49.115/24 scope global p2p0" > "$MOCK/addr.p2p0"
printf '%s\n' "192.168.49.0/24 dev p2p0 proto static scope link" "192.168.44.0/24 dev wlan1 proto static scope link" > "$MOCK/lnroutes"
: > "$MOCK/calls"; $NET sync
chk '[ "$(cat "$RUN/net.local")" != "$local_before" ] && [ "$(cat "$RUN/net.gen")" = "$gen_p2p0" ]'
chk '[ "$(cat "$RUN/net.expose_if")" = "wlan1 " ] && ! grep -q "p2p0" "$FWD" && ! grep -q "p2p0" "$MOCK/XR_FWD6"'
chk '! grep -q "^ip -6 rule add pref 19060 iif p2p0 " "$MOCK/calls" && grep -q "^ip -6 rule add pref 19060 iif wlan1 lookup 235$" "$MOCK/calls"'
chk 'grep -q "^ip route replace 192.168.49.0/24 proto kernel scope link src 192.168.49.115 dev p2p0 table 233$" "$MOCK/calls"'
chk 'grep -q "^ip -6 route replace fe80::/64 proto static metric 1024 pref medium dev p2p0 table 233$" "$MOCK/calls"'
chk '! grep -qx "192.168.49.0/24" "$RUN/routes.active" && grep -qx "10.58.88.0/24" "$RUN/routes.active"'
chk 'grep -q "^192.168.49.0/24	local	192.168.49.115/24$" "$RUN/routes.rejected" && grep -q "^ip rule del pref 4801 to 192.168.49.0/24$" "$MOCK/calls"'
chk '[ ! -s "$RUN/guest/host/local.routes" ]'
# 3) 停车断开 P2P：同网段 OpenVPN 路由自动恢复，仍不递增 net.gen
echo "192.168.44.0/24 dev wlan1 proto static scope link" > "$MOCK/lnroutes"
rm -f "$MOCK/rt6.local_network" "$MOCK/addr.p2p0" "$MOCK/devrt.p2p0" "$MOCK/devrt6.local_network.p2p0"
: > "$MOCK/calls"; $NET sync
chk 'grep -qx "192.168.49.0/24" "$RUN/routes.active" && grep -q "VPN 路由 192.168.49.0/24 已恢复经 VPN" "$LOG"'
chk '[ "$(cat "$RUN/net.local")" = "$local_before" ] && [ "$(cat "$RUN/net.gen")" = "$gen_p2p0" ]'
# 4) 办公室 Wi-Fi 同网段退让同步给客机 host/local.routes，切回蜂窝后自动清空，down 时彻底清理
printf '%s\n' "10.58.88.0/24" "192.168.50.0/24" > "$RUN/guest/guest/openvpn.routes"
echo "2: wlan0    inet 192.168.50.189/24 scope global wlan0" > "$MOCK/addr.wlan0"
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup wlan0" > "$MOCK/iprule"
$NET sync
chk 'grep -qx "192.168.50.0/24" "$RUN/guest/host/local.routes" && ! grep -qx "192.168.50.0/24" "$RUN/routes.active"'
echo "11000:	from all fwmark 0x0/0xffff iif lo lookup rmnet_data2" > "$MOCK/iprule"
$NET sync
chk '[ ! -s "$RUN/guest/host/local.routes" ] && grep -qx "192.168.50.0/24" "$RUN/routes.active"'
: > "$RUN/guest/guest/openvpn.routes"
$NET down
chk '[ ! -e "$RUN/net.gen" ] && [ ! -e "$RUN/net.local" ] && [ ! -e "$RUN/guest/host/net.gen" ] && [ ! -e "$RUN/guest/host/local.routes" ]'

# 宿主机 TCP BBR、4 MiB 套接字缓冲上限与 MTU 黑洞探测自动调优及 down 原样恢复
mkdir -p "$T/proc/sys/net/core" "$T/proc/sys/net/ipv4" "$T/sysnet/xr0"
echo "reno cubic bbr" > "$T/proc/sys/net/ipv4/tcp_available_congestion_control"
echo "cubic" > "$T/proc/sys/net/ipv4/tcp_congestion_control"
echo "524288" > "$T/proc/sys/net/core/rmem_max"
echo "524288" > "$T/proc/sys/net/core/wmem_max"
printf '4096\t131072\t1048576\n' > "$T/proc/sys/net/ipv4/tcp_rmem"
printf '4096\t65536\t2097152\n' > "$T/proc/sys/net/ipv4/tcp_wmem"
echo "0" > "$T/proc/sys/net/ipv4/tcp_mtu_probing"
$NET up
chk '[ "$(cat "$T/proc/sys/net/ipv4/tcp_congestion_control")" = bbr ]'
chk '[ "$(cat "$T/proc/sys/net/core/rmem_max")" = 4194304 ] && [ "$(cat "$T/proc/sys/net/core/wmem_max")" = 4194304 ]'
chk '[ "$(cat "$T/proc/sys/net/ipv4/tcp_rmem")" = "4096 131072 4194304" ] && [ "$(cat "$T/proc/sys/net/ipv4/tcp_wmem")" = "4096 65536 4194304" ]'
chk '[ "$(cat "$T/proc/sys/net/ipv4/tcp_mtu_probing")" = 1 ]'
$NET down
chk '[ "$(cat "$T/proc/sys/net/ipv4/tcp_congestion_control")" = cubic ]'
chk '[ "$(cat "$T/proc/sys/net/core/rmem_max")" = 524288 ] && [ "$(cat "$T/proc/sys/net/core/wmem_max")" = 524288 ]'
chk '[ "$(cat "$T/proc/sys/net/ipv4/tcp_rmem")" = "4096	131072	1048576" ] && [ "$(cat "$T/proc/sys/net/ipv4/tcp_wmem")" = "4096	65536	2097152" ]'
chk '[ "$(cat "$T/proc/sys/net/ipv4/tcp_mtu_probing")" = 0 ] && ! ls "$RUN"/*.orig >/dev/null 2>&1'
if [ "$fail" = 0 ]; then echo "test-net OK"; else echo "test-net FAILED"; exit 1; fi
