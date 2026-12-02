#!/bin/sh
# shellcheck disable=SC2016,SC2317,SC2034
# XRouter: xr 命令行测试（假 crosvm / 假 net.sh / 假 getprop）
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
fail=0; chk() { if eval "$1"; then :; else echo "FAIL: $1"; fail=1; fi; }
mkdir -p "$T/bin" "$T/mod"
cp -a "$ROOT/module/." "$T/mod/"
printf '#!/bin/sh\ncase "$1" in sys.boot_completed) echo 1;; sys.user.0.ce_available) echo true;; esac\n' > "$T/bin/getprop"; chmod +x "$T/bin/getprop"
# 假 net.sh：记录调用；status 输出固定 JSON
cat > "$T/mod/scripts/net.sh" <<EOS
#!/bin/sh
echo "net \$*" >> "$T/net.calls"
[ "\$1" = status ] && printf '{"mode":"ndc","up_if":"wlan0","expose":"lan","expose_if":["wlan1"],"vm_ip":"172.29.233.254","host_ip":"172.29.233.1"}\n'
[ "\$1" = sync ] && printf '10.8.0.0/24\n' > "$T/data/run/routes.active"
[ "\$1" = sync ] && printf '192.168.9.0/24\treserved\t192.168.9.1/24\n' > "$T/data/run/routes.rejected"
exit 0
EOS
export XR_DAEMON_FOREGROUND=1 PATH="$T/bin:$PATH" XR_DATA="$T/data" MODDIR="$T/mod" CROSVM="$ROOT/tests-sh/mock/crosvm" FAKE_ARGS="$T/args"
XR="sh $T/mod/scripts/xr"
trap '$XR stop >/dev/null 2>&1; rm -rf "$T"' EXIT
CONF="$XR_DATA/config/config.conf"; IMG="$XR_DATA/images"; ROOTFS="$IMG/openwrt-rootfs.img"; RUN="$XR_DATA/run"; LOG="$XR_DATA/log/module.log"
FUSE="$XR_DATA/config/vm_booting.fuse"; LAST_GOOD="$XR_DATA/config/last_good"; TRIPPED="$XR_DATA/config/tripped"
mkdir -p "$XR_DATA/config" "$IMG" "$RUN" "$XR_DATA/log"
cp "$T/mod/config/config.conf" "$CONF"
sed -i 's/^READY_TIMEOUT_SEC=.*/READY_TIMEOUT_SEC="6"/; s/^STABLE_SEC=.*/STABLE_SEC="5"/' "$CONF"
echo k > "$IMG/Image"; truncate -s 300M "$ROOTFS"
J() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }

# get / set
chk 'grep -qx "XR_HOTSPOT_SUBNET=\"172.28.222.254/24\"" "$ROOT/module/config/config.conf"'   # 默认网关地址（非空）
chk '$XR get | grep -qx "XR_EXPOSE=lan" && [ "$($XR get | wc -l)" -eq 25 ]'
cp "$CONF" "$T/conf.bak"
# 内嵌分流管理开关：仅接受 0/1，无需重启
chk '$XR set XR_CLASH_UI 1 | grep -qx "{\"ok\":true,\"restart\":false}" && grep -qx "XR_CLASH_UI=\"1\"" "$CONF"'
chk '! $XR set XR_CLASH_UI yes >/dev/null && grep -qx "XR_CLASH_UI=\"1\"" "$CONF"'
$XR set XR_CLASH_UI 0 >/dev/null
# 通知显示：取值校验，改后不需重启，并请求守护进程立即刷新通知
rm -f "$RUN/notify.force"
chk '$XR set XR_NOTIFY_TRAFFIC wan | grep -qx "{\"ok\":true,\"restart\":false}" && grep -qx "XR_NOTIFY_TRAFFIC=\"wan\"" "$CONF" && [ -f "$RUN/notify.force" ]'
chk '! $XR set XR_NOTIFY_TRAFFIC speed >/dev/null && grep -qx "XR_NOTIFY_TRAFFIC=\"wan\"" "$CONF"'
$XR set XR_NOTIFY_TRAFFIC total >/dev/null
cp "$CONF" "$T/conf.bak"
out="$($XR set VM_MEM_MB 99999)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "\"ok\":false" && cmp -s "$CONF" "$T/conf.bak"'
out="$($XR set 'X;rm' 1)"; chk '[ $? -ne 0 ] && cmp -s "$CONF" "$T/conf.bak"'
# 固定热点网段：格式与冲突在设置时校验，返回具体原因；空值恢复跟随安卓
chk '$XR set XR_HOTSPOT_SUBNET 10.233.0.1/24 | grep -q "\"ok\":true" && grep -qx "XR_HOTSPOT_SUBNET=\"10.233.0.1/24\"" "$CONF"'
out="$($XR set XR_HOTSPOT_SUBNET 172.29.233.9/24)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "冲突" && grep -qx "XR_HOTSPOT_SUBNET=\"10.233.0.1/24\"" "$CONF"'
out="$($XR set XR_HOTSPOT_SUBNET 8.8.8.1/24)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "私网网关" && grep -qx "XR_HOTSPOT_SUBNET=\"10.233.0.1/24\"" "$CONF"'
chk '$XR set XR_HOTSPOT_SUBNET "" | grep -q "\"ok\":true" && grep -qx "XR_HOTSPOT_SUBNET=\"\"" "$CONF"'
$XR set XR_HOTSPOT_SUBNET 172.28.222.254/24 >/dev/null
out="$($XR set VPN_ROUTES "8.8.8.0/24")"; chk '[ $? -ne 0 ] && cmp -s "$CONF" "$T/conf.bak"'
# 未知键应被拒绝（已删除手工网段）
out="$($XR set VM_MEM_MB)"; chk '[ $? -eq 2 ]'
chk '[ "$($XR set VM_MEM_MB 768)" = "{\"ok\":true,\"restart\":false}" ] && grep -qx "VM_MEM_MB=\"768\"" "$CONF"'
# AUTOSTART 未手动成功启动过 -> 拒绝并保持 0
out="$($XR set AUTOSTART 1)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "手动启动成功" && grep -qx "AUTOSTART=\"0\"" "$CONF"'
# status 停止态
s="$($XR status-json)"
chk 'echo "$s" | J "d[\"vm\"][\"running\"] is False and d[\"vm\"][\"state\"]==\"stopped\" and d[\"share\"][\"mode\"]==\"off\" and d[\"config\"][\"VM_MEM_MB\"]==\"768\" and d[\"net\"][\"mode\"]==\"ndc\"" | grep -qx True'
chk '$XR status-line | grep -q "^已停止 / - / 172.29.233.254 / 管理访问=lan / VPN网段=0$"'
chk '! $XR running'
# 启动 -> 稳定 -> 自启允许；需重启键提示 restart=true
$XR start; chk '[ $? -eq 0 ] && $XR running'
chk '[ "$($XR set XR_DNS "1.1.1.1")" = "{\"ok\":true,\"restart\":true}" ]'
$XR set XR_DNS "223.5.5.5 119.29.29.29" >/dev/null
sleep 10
chk '$XR status-line | grep -q "^运行中 / 运行中 /"'
chk '[ "$($XR set AUTOSTART 1)" = "{\"ok\":true,\"restart\":false}" ] && grep -qx "AUTOSTART=\"1\"" "$CONF"'
# 客侧上报路由：sync 后读入；被拒绝的网段出现在 routes_rejected
: > "$T/net.calls"
mkdir -p "$RUN/guest/guest" "$RUN/guest/host"
printf '%s\n' "10.8.0.0/24" "192.168.9.0/24" > "$RUN/guest/guest/openvpn.routes"
echo up > "$RUN/guest/guest/openvpn.status"
echo "10.8.0.5" > "$RUN/guest/guest/openvpn.addr"
$XR sync >/dev/null
chk 'grep -qx "net sync" "$T/net.calls"'
s="$($XR status-json)"
chk 'echo "$s" | J "d[\"vpn\"][\"status\"]==\"up\" and d[\"vpn\"][\"addr\"]==\"10.8.0.5\" and d[\"vpn\"][\"routes_active\"]==[\"10.8.0.0/24\"] and d[\"vpn\"][\"routes_rejected\"]==[\"192.168.9.0/24\"] and d[\"vm\"][\"running\"] is True and d[\"vm\"][\"last_good_match\"] is True" | grep -qx True'
chk 'echo "$s" | J "d[\"vpn\"][\"routes_local\"]==[]" | grep -qx True'
# 与当前网络同网段的路由单列为 routes_local（本地直连），不算在 routes_rejected 里
printf '192.168.31.0/24\tlocal\t192.168.31.205/24\n192.168.9.0/24\treserved\t192.168.9.1/24\n' > "$RUN/routes.rejected"
chk '$XR status-json | J "d[\"vpn\"][\"routes_local\"]==[{\"route\":\"192.168.31.0/24\",\"with\":\"192.168.31.205/24\"}] and d[\"vpn\"][\"routes_rejected\"]==[\"192.168.9.0/24\"]" | grep -qx True'
printf '192.168.9.0/24\treserved\t192.168.9.1/24\n' > "$RUN/routes.rejected"
# IPv6：客侧未上报时为 null 且不能切换；上报后读实际状态；切换写控制命令、等客侧确认、再同步手机侧
chk 'echo "$s" | J "d[\"ipv6\"] is None" | grep -qx True'
out="$(XR_IPV6_WAIT=1 $XR ipv6 on)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "服务未就绪"'
echo 0 > "$RUN/guest/guest/ipv6"
chk '$XR status-json | J "d[\"ipv6\"] is False" | grep -qx True'
( sleep 2; echo 1 > "$RUN/guest/guest/ipv6" ) &
: > "$T/net.calls"; out="$($XR ipv6 on)"
chk '[ "$out" = "{\"ok\":true}" ] && grep -q "^on [0-9]*$" "$RUN/guest/host/ipv6.cmd" && grep -qx "net sync" "$T/net.calls"'
chk '$XR status-json | J "d[\"ipv6\"] is True" | grep -qx True'
out="$(XR_IPV6_WAIT=1 $XR ipv6 off)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "服务未响应" && grep -q "^off " "$RUN/guest/host/ipv6.cmd"'
out="$($XR ipv6 maybe)"; chk '[ $? -eq 2 ]'
: > "$T/net.calls"; $XR sync >/dev/null
# 从内部存储导入占位 ovpn（无密钥）；运行中写入控制目录（带时间戳，重复导入也会重载），不得写入日志
export XR_MEDIA="$T/media"; mkdir -p "$XR_MEDIA/Download/vpn" "$XR_MEDIA/.hidden" "$XR_MEDIA/Music"
printf 'client\ndev tun\nremote 127.0.0.1 1194\n' > "$XR_MEDIA/Download/vpn/home.ovpn"
printf 'x' > "$XR_MEDIA/Download/vpn/notes.txt"; printf 'abc\001\002defghij' > "$XR_MEDIA/Download/vpn/bin.conf"
chk '[ "$($XR ls "$XR_MEDIA" | tr "\n" " ")" = "d/Download d/Music " ]'
chk '[ "$($XR ls /storage/emulated/0/Download/vpn ovpn | tr "\n" " ")" = "f/bin.conf f/home.ovpn " ] && [ -z "$($XR ls /storage/emulated/0/Download/vpn)" ]'
chk '! $XR ls /data/adb >/dev/null && ! $XR ls "$XR_MEDIA/../" >/dev/null'
chk '$XR vpn-import /storage/emulated/0/Download/vpn/home.ovpn | grep -q "\"ok\":true"'
chk 'grep -q "remote 127.0.0.1 1194" "$RUN/guest/host/openvpn.ovpn" && grep -q "^enable [0-9]*$" "$RUN/guest/host/openvpn.cmd" && [ -f "$XR_DATA/config/openvpn.ovpn" ]'
chk '$XR vpn-import /storage/emulated/0/Download/vpn/bin.conf | grep -q "\"ok\":false" && ! $XR vpn-import /data/adb/x.ovpn >/dev/null'
# 隧道名取自导入文件名；组网页按隧道列表渲染（多条 OpenVPN 隧道各自状态 / 地址 / 网段）
chk '[ "$(cat "$XR_DATA/config/openvpn.name")" = home ]'
printf '%s\n' "tun0|xrouter|10.8.0.5/24|1342|10.8.0.0/24,192.168.9.0/24" "tun1|office|10.9.0.6/24|1322|192.168.50.0/24" > "$RUN/guest/guest/openvpn.tunnels"
chk '$XR status-json | J "[t[\"name\"] for t in d[\"vpn\"][\"tunnels\"]]==[\"home\",\"office\"] and d[\"vpn\"][\"tunnels\"][1][\"mtu\"]==1322 and d[\"vpn\"][\"tunnels\"][0][\"routes\"]==[\"10.8.0.0/24\",\"192.168.9.0/24\"]" | grep -qx True'
rm -f "$RUN/guest/guest/openvpn.tunnels"
chk '$XR status-json | J "len(d[\"vpn\"][\"tunnels\"])==1 and d[\"vpn\"][\"tunnels\"][0][\"name\"]==\"home\"" | grep -qx True'
# OpenVPN 启停与持久开关（导入默认开启）
chk '[ "$(cat "$XR_DATA/config/openvpn.enabled")" = 1 ]'
chk '$XR status-json | J "d[\"vpn\"][\"configured\"] is True and d[\"vpn\"][\"enabled\"] is True" | grep -qx True'
echo up > "$RUN/guest/guest/openvpn.status"
( sleep 1; echo down > "$RUN/guest/guest/openvpn.status" ) &
chk '$XR vpn-disable | grep -q "\"ok\":true"'
wait
chk '[ "$(cat "$XR_DATA/config/openvpn.enabled")" = 0 ] && grep -q "^disable [0-9]*$" "$RUN/guest/host/openvpn.cmd"'
chk '$XR status-json | J "d[\"vpn\"][\"enabled\"] is False" | grep -qx True'
echo down > "$RUN/guest/guest/openvpn.status"
( sleep 1; echo connecting > "$RUN/guest/guest/openvpn.status" ) &
out="$($XR vpn-enable)"
chk '[ "$out" = "{\"ok\":true}" ] && grep -q "^enable [0-9]*$" "$RUN/guest/host/openvpn.cmd" && [ "$(cat "$XR_DATA/config/openvpn.enabled")" = 1 ]'
wait
echo down > "$RUN/guest/guest/openvpn.status"
out="$(XR_VPN_WAIT=1 $XR vpn-enable)"
chk '[ $? -ne 0 ] && echo "$out" | grep -q "未响应"'
mv -f "$XR_DATA/config/openvpn.ovpn" "$XR_DATA/config/openvpn.ovpn.bak"
out="$($XR vpn-enable)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "未导入配置"'
mv -f "$XR_DATA/config/openvpn.ovpn.bak" "$XR_DATA/config/openvpn.ovpn"
# 多配置管理：WebUI 导入默认不自动启用（传 0），直接出现在 profiles 列表，可按配置 ID 独立启动 / 停止 / 删除
printf 'client\ndev tun\nremote 127.0.0.1 1195\n' > "$XR_MEDIA/Download/vpn/office-hk.ovpn"
printf 'client\ndev tun\nremote 127.0.0.1 1196\n' > "$XR_MEDIA/Download/vpn/公司内网.ovpn"
out="$($XR vpn-import /storage/emulated/0/Download/vpn/office-hk.ovpn 0)"
chk 'echo "$out" | J "d[\"ok\"] and d[\"id\"]==\"office_hk\" and d[\"name\"]==\"office-hk\"" | grep -qx True'
chk '[ "$(cat "$XR_DATA/config/vpn/office_hk.enabled")" = 0 ]'
out_cjk="$($XR vpn-import /storage/emulated/0/Download/vpn/公司内网.ovpn 0)"
cjk_id="$(echo "$out_cjk" | J "d[\"id\"]")"
chk 'echo "$out_cjk" | J "d[\"ok\"] and d[\"name\"]==\"公司内网\"" | grep -qx True'
echo 1 > "$RUN/guest/guest/openvpn.multi"
prev_cmd="$(cat "$RUN/guest/host/openvpn.cmd" 2>/dev/null)"
( i=0; while [ $i -lt 30 ]; do c="$(cat "$RUN/guest/host/openvpn.cmd" 2>/dev/null)"; if [ -n "$c" ] && [ "$c" != "$prev_cmd" ]; then printf '%s\n' "$c" > "$RUN/guest/guest/openvpn.ack"; break; fi; sleep 0.1; i=$((i+1)); done ) &
chk '$XR vpn-enable office_hk | grep -qx "{\"ok\":true}" && [ "$(cat "$RUN/guest/host/vpn/office_hk.enabled")" = 1 ] && [ "$(cat "$XR_DATA/config/vpn/home.enabled")" = 1 ]'
wait
printf '%s\n' "tun0|home|10.8.0.5/24|1400|10.8.0.0/24" "tun1|office_hk|10.9.0.6/24|1400|192.168.50.0/24" > "$RUN/guest/guest/openvpn.tunnels"
chk '$XR status-json | J "{p[\"name\"]:(p[\"status\"],p[\"addr\"]) for p in d[\"vpn\"][\"profiles\"] if p[\"id\"] in (\"home\",\"office_hk\")}=={\"home\":(\"up\",\"10.8.0.5/24\"),\"office-hk\":(\"up\",\"10.9.0.6/24\")}" | grep -qx True'
prev_cmd="$(cat "$RUN/guest/host/openvpn.cmd" 2>/dev/null)"
( i=0; while [ $i -lt 30 ]; do c="$(cat "$RUN/guest/host/openvpn.cmd" 2>/dev/null)"; if [ -n "$c" ] && [ "$c" != "$prev_cmd" ]; then printf '%s\n' "$c" > "$RUN/guest/guest/openvpn.ack"; break; fi; sleep 0.1; i=$((i+1)); done ) &
chk '$XR vpn-disable office_hk | grep -qx "{\"ok\":true}" && [ "$(cat "$RUN/guest/host/vpn/office_hk.enabled")" = 0 ] && [ "$(cat "$XR_DATA/config/vpn/home.enabled")" = 1 ]'
wait
rm -f "$RUN/guest/guest/openvpn.tunnels"
prev_del_cmd="$(cat "$RUN/guest/host/openvpn.cmd" 2>/dev/null)"
chk '$XR vpn-delete office_hk | grep -qx "{\"ok\":true}" && [ ! -e "$XR_DATA/config/vpn/office_hk.ovpn" ] && [ ! -e "$RUN/guest/host/vpn/office_hk.ovpn" ]'
# 删除已停用配置（office_hk）时，即使仍有启用配置（home），也立即更新 openvpn.cmd 通知 LuCI 清理
chk '[ "$(cat "$RUN/guest/host/openvpn.cmd")" != "$prev_del_cmd" ]'
chk '$XR vpn-delete "$cjk_id" | grep -qx "{\"ok\":true}" && [ ! -e "$XR_DATA/config/vpn/${cjk_id}.ovpn" ]'
# UTF-8 BOM + 中文注释 .ovpn 允许导入并剥离 BOM；未启用导入（传 0）也立即下发 openvpn.cmd 使 LuCI 可见
mkdir -p "$XR_MEDIA/Download/vpn_utf8"
printf '\357\273\277# 公司组网节点\nclient\ndev tun\nremote 127.0.0.1 1197\n' > "$XR_MEDIA/Download/vpn_utf8/bom_cn.ovpn"
prev_imp_cmd="$(cat "$RUN/guest/host/openvpn.cmd" 2>/dev/null)"
out_bom="$($XR vpn-import /storage/emulated/0/Download/vpn_utf8/bom_cn.ovpn 0)"
chk 'echo "$out_bom" | J "d[\"ok\"] and d[\"id\"]==\"bom_cn\"" | grep -qx True && [ "$(cat "$RUN/guest/host/openvpn.cmd")" != "$prev_imp_cmd" ]'
chk 'head -c 5 "$XR_DATA/config/vpn/bom_cn.ovpn" | grep -qx "# 公"'
rm -rf "$XR_MEDIA/Download/vpn_utf8"
# LuCI 反向对账：客机确认当前命令后，在 LuCI 中新增 luci_only 并删除 bom_cn -> SukiSU 自动同步，且可在 SukiSU 中删除 luci_only
cp -f "$RUN/guest/host/openvpn.cmd" "$RUN/guest/guest/openvpn.ack"
mkdir -p "$RUN/guest/guest/vpn"
cp -f "$XR_DATA/config/vpn/home.ovpn" "$RUN/guest/guest/vpn/home.ovpn"
printf 'client\ndev tun\nremote 127.0.0.1 1198\n' > "$RUN/guest/guest/vpn/luci_only.ovpn"
printf 'rev=luci_rev_1\nhome|1|xr_home|1:1\nluci_only|0|luci_only|2:2\n' > "$RUN/guest/guest/openvpn.uci"
chk '$XR status-json | J "sorted(p[\"id\"] for p in d[\"vpn\"][\"profiles\"])==[\"home\",\"luci_only\"]" | grep -qx True'
chk '[ ! -e "$XR_DATA/config/vpn/bom_cn.ovpn" ] && [ -f "$XR_DATA/config/vpn/luci_only.ovpn" ]'
chk '$XR vpn-delete luci_only | grep -qx "{\"ok\":true}" && [ ! -e "$XR_DATA/config/vpn/luci_only.ovpn" ] && [ ! -e "$RUN/guest/host/vpn/luci_only.ovpn" ]'
rm -rf "$RUN/guest/guest/vpn" "$RUN/guest/guest/openvpn.uci" "$RUN/vpn.guest_rev"
# 累计流量分来源：写 host/acct.cmd，虚拟机回 guest/acct（首行回显 ts）
( i=0; while [ $i -lt 30 ]; do c="$(cat "$RUN/guest/host/acct.cmd" 2>/dev/null)"; if [ -n "$c" ]; then printf 'ts=%s\n1 2 3 4 5 6 7 8\n' "${c#* }" > "$RUN/guest/guest/acct"; break; fi; sleep 0.1; i=$((i+1)); done ) &
out="$($XR traffic-split)"
chk 'echo "$out" | J "d[\"ok\"] and d[\"phone\"][\"wan\"]=={\"up\":1,\"down\":2} and d[\"phone\"][\"total\"]=={\"up\":4,\"down\":6} and d[\"hotspot\"][\"lan\"]=={\"up\":7,\"down\":8} and d[\"hotspot\"][\"total\"]=={\"up\":12,\"down\":14}" | grep -qx True'
wait
rm -f "$RUN/guest/host/acct.cmd" "$RUN/guest/guest/acct"
out="$($XR traffic-split 1)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "未响应"'
# OpenWrt 负载与设备（guest_stats）：旧系统盘不发请求；有新鲜数据不等待并发出下一次请求；无数据约 2.5 s 后超时
ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
rm -f "$RUN/guest/guest/stats.cap" "$RUN/guest/guest/stats" "$RUN/guest/host/stats.cmd"
chk '$XR status-json | J "d[\"guest_stats\"]=={\"ok\":False,\"reason\":\"unsupported\"}" | grep -qx True && [ ! -e "$RUN/guest/host/stats.cmd" ]'
echo 1 > "$RUN/guest/guest/stats.cap"
printf 'ts=1\ncpu_pct=12\nmem_pct=43\nload1=0.15\ndev_hotspot=2\nhs=on\n' > "$RUN/guest/guest/stats"
t0="$(ms)"; s="$($XR status-json)"; t1="$(ms)"
chk 'echo "$s" | J "d[\"guest_stats\"]==dict(ok=True, age_s=d[\"guest_stats\"][\"age_s\"], cpu_pct=12, mem_pct=43, load1=\"0.15\", devices=dict(total=3, phone=1, hotspot=2, source=\"openwrt\")) and d[\"guest_stats\"][\"age_s\"] <= 15" | grep -qx True'
chk '[ $((t1 - t0)) -lt 500 ] && [ -n "$(cat "$RUN/guest/host/stats.cmd")" ]'
rm -f "$RUN/guest/guest/stats"
t0="$(ms)"; s="$($XR status-json)"; t1="$(ms)"
chk 'echo "$s" | J "d[\"guest_stats\"]=={\"ok\":False,\"reason\":\"timeout\"}" | grep -qx True && [ $((t1 - t0)) -ge 2400 ] && [ $((t1 - t0)) -lt 4000 ]'
# xr guest-stats：回显本次请求的 ts 才算数
prev_sc="$(cat "$RUN/guest/host/stats.cmd")"
( i=0; while [ $i -lt 30 ]; do c="$(cat "$RUN/guest/host/stats.cmd" 2>/dev/null)"; if [ -n "$c" ] && [ "$c" != "$prev_sc" ]; then printf 'ts=%s\ncpu_pct=7\nhs=off\n' "$c" > "$RUN/guest/guest/stats"; break; fi; sleep 0.1; i=$((i+1)); done ) &
out="$($XR guest-stats)"; rc=$?
chk '[ $rc -eq 0 ] && echo "$out" | J "d[\"ok\"] and d[\"cpu_pct\"]==7 and d[\"mem_pct\"] is None and d[\"age_s\"]==0" | grep -qx True'
wait
rm -f "$RUN/guest/guest/stats.cap" "$RUN/guest/guest/stats" "$RUN/guest/host/stats.cmd"
# 配置备份（config-export / config-import）：后台 sh 循环扮演客机 xrouter-backup
echo 1 > "$RUN/guest/guest/backup.cap"; rm -f "$T/bk.err" "$T/bk.stop" "$T/bk.calls"
mkdir -p "$T/bksrc/etc/config"; echo "config system" > "$T/bksrc/etc/config/x"
( last=""; i=0; while [ ! -e "$T/bk.stop" ] && [ $i -lt 600 ]; do
    c="$(cat "$RUN/guest/host/backup.cmd" 2>/dev/null)"
    if [ -n "$c" ] && [ "$c" != "$last" ]; then
      last="$c"; ts="${c#* }"; echo "$c" >> "$T/bk.calls"
      if [ -e "$T/bk.err" ]; then printf 'ts=%s\nerr sysupgrade -r 失败\n' "$ts" > "$RUN/guest/guest/backup.ack"
      elif [ "${c%% *}" = export ]; then
        tar -czf "$RUN/guest/guest/backup.tar.gz" -C "$T/bksrc" etc
        printf 'ts=%s\nok\nfw=24.10.4 r28959\nsize=%s\n' "$ts" "$(wc -c < "$RUN/guest/guest/backup.tar.gz")" > "$RUN/guest/guest/backup.ack"
      else
        cp "$RUN/guest/host/backup.in.tar.gz" "$T/bk.in" 2>/dev/null; printf 'ts=%s\nok\n' "$ts" > "$RUN/guest/guest/backup.ack"
      fi
    fi; sleep 0.1; i=$((i+1)); done ) &
bkpid=$!
out="$(XR_DOWNLOAD="$XR_MEDIA/Download" $XR config-export)"
zip="$(echo "$out" | J 'd.get("path", "")')"
chk 'echo "$out" | J "d[\"ok\"] and d[\"firmware\"]==\"24.10.4 r28959\" and d[\"vpn\"] >= 1 and d[\"size\"] > 0" | grep -qx True'
chk 'case "$zip" in "$XR_MEDIA/Download/xrouter-config-"*.zip) [ -f "$zip" ] ;; *) false ;; esac'
chk 'python3 - "$zip" <<"PY"
import hashlib, json, sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); names = set(z.namelist()); m = json.loads(z.read("manifest.json"))
assert {"manifest.json", "phone/config.conf", "openwrt/backup.tar.gz"} <= names, names
assert any(n.startswith("phone/vpn/") and n.endswith(".ovpn") for n in names), names
assert m["kind"] == "xrouter-config" and m["format"] == 1 and set(m["files"]) == names - {"manifest.json"}
assert all(hashlib.sha256(z.read(n)).hexdigest() == h for n, h in m["files"].items())
assert "VM_DISK_SIZE_MB" not in z.read("phone/config.conf").decode()
PY'
chk '[ -z "$(ls -d "$RUN"/cfgexp.* 2>/dev/null)" ] && [ ! -e "$RUN/guest/guest/backup.tar.gz" ] && [ -z "$(ls -A "$XR_MEDIA/Download" | grep "^\.xrouter-config")" ]'
# xr ls … zip：只列目录与 .zip
chk '[ "$($XR ls "$XR_MEDIA/Download" zip | tr "\n" " ")" = "d/vpn f/${zip##*/} " ]'
# 导入：改动手机配置与一个 VPN 文件后还原；OpenWrt 先收到 import
cp "$CONF" "$T/conf.before"; for f in "$XR_DATA/config/vpn/"*.ovpn; do vpnf="$f"; break; done; cp "$vpnf" "$T/vpn.before"
sed -i 's/^XR_DNS=.*/XR_DNS="9.9.9.9"/' "$CONF"; echo "# changed" >> "$vpnf"
out="$($XR config-import "$zip")"
# 测试配置里 READY_TIMEOUT_SEC=6、STABLE_SEC=5 超出合法范围，VM_SHARE_PATH 指向的 /data/media/0 在测试机上不存在：这三项记入 skipped，不中止导入
chk 'echo "$out" | J "d[\"ok\"] and d[\"restart\"] is True and \"XR_DNS\" in d[\"applied\"] and sorted(x[\"key\"] for x in d[\"skipped\"])==[\"READY_TIMEOUT_SEC\",\"STABLE_SEC\",\"VM_SHARE_PATH\"] and \"VM_DISK_SIZE_MB\" not in d[\"applied\"]" | grep -qx True'
chk 'grep -qx "XR_DNS=\"$(sed -n "s/^XR_DNS=\"\(.*\)\"$/\1/p" "$T/conf.before")\"" "$CONF" && cmp -s "$vpnf" "$T/vpn.before"'
chk 'grep -q "^import " "$T/bk.calls" && tar -tzf "$T/bk.in" | grep -qx "etc/config/x" && [ ! -e "$RUN/guest/host/backup.in.tar.gz" ] && [ -z "$(ls -d "$XR_DATA"/config/vpn.prev.* 2>/dev/null)" ]'
chk 'grep -q "配置已导入：${zip##*/}（跳过 3 项）" "$LOG"'
# 客机还原失败：手机侧配置与 VPN 不变
touch "$T/bk.err"; sed -i 's/^XR_DNS=.*/XR_DNS="9.9.9.9"/' "$CONF"; echo "# changed" >> "$vpnf"; cp "$CONF" "$T/conf.mid"; cp "$vpnf" "$T/vpn.mid"
out="$($XR config-import "$zip")"; rc=$?
chk '[ $rc -ne 0 ] && echo "$out" | J "not d[\"ok\"] and \"sysupgrade -r 失败\" in d[\"error\"]" | grep -qx True && cmp -s "$CONF" "$T/conf.mid" && cmp -s "$vpnf" "$T/vpn.mid"'
# 改坏一个字节：校验失败，什么都不改
rm -f "$T/bk.err"; python3 -c 'import sys, zipfile; p=sys.argv[1]; i=zipfile.ZipFile(p).getinfo("phone/config.conf"); b=bytearray(open(p,"rb").read()); o=i.header_offset+30+len(i.filename)+len(i.extra)+2; b[o]^=0xff; open(p,"wb").write(b)' "$zip"; n_calls="$(wc -l < "$T/bk.calls")"
out="$($XR config-import "$zip")"; rc=$?
chk '[ $rc -ne 0 ] && echo "$out" | grep -q "校验失败\|备份包无效" && cmp -s "$CONF" "$T/conf.mid" && [ "$(wc -l < "$T/bk.calls")" = "$n_calls" ]'
cp "$T/conf.before" "$CONF"; cp "$T/vpn.before" "$vpnf"
# 旧系统盘（无 backup.cap）：导出与导入都拒绝，不写 host/backup.cmd
rm -f "$RUN/guest/guest/backup.cap" "$RUN/guest/host/backup.cmd"
out="$($XR config-export)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "当前系统盘不支持配置备份"'
out="$($XR config-import "$zip")"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "当前系统盘不支持配置备份" && [ ! -e "$RUN/guest/host/backup.cmd" ]'
out="$($XR config-import /data/adb/x.zip)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "路径无效"'
touch "$T/bk.stop"; wait "$bkpid"
chk '! grep -q "127.0.0.1 1194" "$LOG"'
chk '$XR set XR_EXPOSE all >/dev/null'; i=0; while [ "$(grep -c "net sync" "$T/net.calls")" -lt 2 ] && [ $i -lt 20 ]; do sleep 0.1; i=$((i+1)); done
chk '[ "$(grep -c "net sync" "$T/net.calls")" -eq 2 ]'   # 后台执行，稍等
# 日志统一：不再有分类查看 / 清空命令
out="$($XR log xr 5)"; chk '[ $? -eq 2 ]'; out="$($XR log-clear all)"; chk '[ $? -eq 2 ]'
# 日志导出：普通日志 .zip（文件名带日期时间，脱敏），调试开启时诊断导出另含快照与调试日志
mkdir -p "$T/dl"
export XR_DOWNLOAD="$T/dl"
printf 'module-body password=hunter2\n' > "$LOG"
printf 'console-body\n' > "$RUN/console.log"
printf 'ctl-body\n' > "$RUN/vm-ctl.log"
printf 'vmm-body\n' > "$XR_DATA/log/vmm.log"
printf 'dbg-body\n' > "$XR_DATA/log/debug.log"
out="$($XR log-export)"
chk 'echo "$out" | grep -q "\"ok\":true"'
tgz="$(echo "$out" | python3 -c "import sys,json; print(json.load(sys.stdin)[\"path\"])")"
chk 'echo "$tgz" | grep -qE "/xrouter-logs-[0-9]{8}-[0-9]{6}\.zip$" && [ -f "$tgz" ]'
python3 - "$tgz" <<'PYZ' || fail=1
import sys, zipfile, os
t = zipfile.ZipFile(sys.argv[1])
if t.testzip() is not None:
    print("FAIL: zip 校验"); sys.exit(1)
base = os.path.basename(sys.argv[1])[:-4]
names = {n for n in t.namelist() if not n.endswith("/")}
need = {f"{base}/{n}" for n in ("summary.txt", "module.log", "console.log", "vm-ctl.log", "vmm.log")}
if names != need:
    print("FAIL: 普通日志包内文件", names); sys.exit(1)
m = t.read(f"{base}/module.log")
if b"module-body" not in m or b"hunter2" in m:
    print("FAIL: module.log 内容或脱敏", m); sys.exit(1)
PYZ
out="$($XR diag-export)"
chk 'echo "$out" | grep -q "\"ok\":true"'
dg="$(echo "$out" | python3 -c "import sys,json; print(json.load(sys.stdin)[\"path\"])")"
chk 'echo "$dg" | grep -qE "/xrouter-diag-[0-9]{8}-[0-9]{6}\.zip$"'
zl() { python3 -c "import zipfile,sys; print(\"\n\".join(zipfile.ZipFile(sys.argv[1]).namelist()))" "$1"; }
chk 'zl "$dg" | grep -q "/debug.log$" && zl "$dg" | grep -q "/phone.txt$" && zl "$dg" | grep -q "/module.log$"'
chk '[ -z "$(find "$T/dl" -name "*.gz")" ]'   # 全部导出都是 zip
$XR stop; chk '! $XR running'
out="$($XR config-export)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "服务未运行"'
# vpn_set：VM 未运行时按配置 ID 启用被拒绝、停用只改持久开关
chk '! $XR running && [ -f "$XR_DATA/config/vpn/home.ovpn" ]'
out="$($XR vpn-enable home)"; chk '[ $? -eq 1 ] && echo "$out" | grep -q "服务未运行"'
chk '$XR vpn-disable home | grep -qx "{\"ok\":true}" && [ "$(cat "$XR_DATA/config/vpn/home.enabled")" = 0 ]'
out="$($XR vpn-enable no_such)"; chk '[ $? -eq 1 ] && echo "$out" | grep -q "配置不存在"'
out="$($XR vpn-enable "a/b")"; chk '[ $? -eq 1 ] && echo "$out" | grep -q "配置无效"'
echo up > "$RUN/guest/guest/openvpn.status"; echo "10.8.0.5" > "$RUN/guest/guest/openvpn.addr"; rm -f "$RUN/routes.active"
printf 'installed=1\nrunning=1\nport=9093\n' > "$RUN/guest/guest/openclash.status"
chk '$XR status-json | J "d[\"vpn\"][\"status\"]==\"down\" and d[\"vpn\"][\"addr\"]==\"\" and d[\"vpn\"][\"routes_rejected\"]==[] and d[\"clash\"]=={\"installed\":False,\"running\":False,\"port\":9090}" | grep -qx True'
# 熔断：存在 tripped 时自启和启动都被拒绝，ack-trip 后恢复
$XR set AUTOSTART 0 >/dev/null; date > "$TRIPPED"
out="$($XR set AUTOSTART 1)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "熔断" && grep -qx "AUTOSTART=\"0\"" "$CONF"'
chk '$XR status-json | J "d[\"vm\"][\"tripped\"] is not None" | grep -qx True'
$XR start; chk '[ $? -ne 0 ] && ! $XR running'
$XR ack-trip; chk '[ ! -f "$TRIPPED" ]'
# WebUI 异步启停：start-bg 立即返回，真正启动在后台完成并写 bg.rc
echo old-boot > "$RUN/console.log"
t0="$(date +%s)"; out="$($XR start-bg)"; t1="$(date +%s)"
chk '[ "$out" = "{\"ok\":true}" ] && [ $((t1 - t0)) -le 1 ]'
chk '! grep -q old-boot "$RUN/console.log"'
i=0; while [ ! -f "$RUN/bg.rc" ] && [ $i -lt 60 ]; do sleep 0.25; i=$((i+1)); done
chk '[ "$(cat "$RUN/bg.rc")" = 0 ] && $XR running'
chk '$XR boot-tail -1 -1 | python3 -c "import sys; f=sys.stdin.read().split(chr(31)); sys.exit(0 if f[0]==\"R0\" else 1)"'
out="$($XR stop-bg)"; chk '[ "$out" = "{\"ok\":true}" ]'
i=0; while $XR running && [ $i -lt 80 ]; do sleep 0.25; i=$((i+1)); done
chk '! $XR running'
i=0; while [ ! -f "$RUN/bg.rc" ] && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done
chk '[ "$(cat "$RUN/bg.rc")" = 0 ]'
# boot-tail：按字节偏移增量读取、截断后从头读、去掉控制字符、超长只给末尾 6KB
BT() { $XR boot-tail "$@" | python3 -c "import sys; f=sys.stdin.buffer.read().split(b'\x1f'); print(\"|\".join(x.decode().replace(chr(10), \"/\") for x in f))"; }
printf 'l1\nl2\n' > "$RUN/console.log"; rm -f "$RUN/boot.log"
chk '[ "$(BT -1 -1)" = "R0|Sstopped|0||6|" ]'
chk '[ "$(BT 0 0)" = "R0|Sstopped|0||6|l1/l2/" ]'
printf 'l3\033[0m\r\n' >> "$RUN/console.log"
chk '[ "$(BT 0 6)" = "R0|Sstopped|0||14|l3[0m/" ]'
chk '[ "$(BT 0 12345678)" = "R0|Sstopped|0||14|l1/l2/l3[0m/" ]'
head -c 10000 /dev/zero | tr '\0' a > "$RUN/console.log"
chk '[ "$($XR boot-tail -1 0 | python3 -c "import sys; print(len(sys.stdin.buffer.read().split(b\"\x1f\")[5]))")" = 6144 ]'
# 手机侧一路读 run/boot.log（开机过程日志），不再读 module.log
printf '09:00:01 [vm] 准备启动\n' > "$RUN/boot.log"; echo noise >> "$LOG"
chk '[ "$(BT 0 0 | cut -d"|" -f3,4)" = "27|09:00:01 [vm] 准备启动/" ]'
rm -f "$RUN/boot.log"
rm -f "$RUN/bg.rc"; chk '$XR boot-tail -1 -1 | grep -q "^R-"'
echo ready > "$RUN/state"; chk '[ "$(BT -1 -1 | cut -d"|" -f2)" = Sready ]'; rm -f "$RUN/state"
# 快速路径：boot-tail 在 ensure_dirs 之前执行
chk '[ "$(sed -n "/^pub fn run(/,\$p" "$ROOT/rust/xr/src/cli.rs" | grep -n "cmd == \"boot-tail\"" | cut -d: -f1)" -lt "$(sed -n "/^pub fn run(/,\$p" "$ROOT/rust/xr/src/cli.rs" | grep -n "env.ensure_dirs()" | head -1 | cut -d: -f1)" ]'
# xr set 不在前台跑规则重建（WebUI 点击路径上异步拉起 net.sh sync / internal net sync）
chk 'sed -n "/^fn after_set(/,/^}/p" "$ROOT/rust/xr/src/cli.rs" | grep -q "spawn"'
# CLI 分发金样（tests-sh/golden/cli-dispatch.txt）：每个顶层子命令用最小参数调用一次（VM 已停），
# 记录"子命令 -> 退出码 -> stdout 末行 JSON 的 ok -> stderr 是否为空"；XR_GOLDEN_RECORD=1 时改为录制
D() {
  name="$1"; shift
  timeout 15 sh "$T/mod/scripts/xr" "$@" </dev/null >"$T/d.out" 2>"$T/d.err"; rc=$?
  ok="$(tail -n 1 "$T/d.out" | python3 -c 'import json,sys
try:
    d = json.loads(sys.stdin.read())
    print(d.get("ok", "-") if isinstance(d, dict) else "-")
except Exception:
    print("-")')"
  if [ -s "$T/d.err" ]; then e=stderr; else e=quiet; fi
  echo "$name -> $rc -> $ok -> $e" >> "$T/dispatch.cur"
  # 完整 stdout 金样（tests-sh/golden/cli-stdout.txt）：临时目录归一为 TMP，日期时间归一为 T，6 位以上数字（时间戳、文件名时间）归一为 N
  { echo "== $name"; sed -E "s#$T#TMP#g; s/[0-9]{4}-[0-9]{2}-[0-9]{2}[ T][0-9]{2}:[0-9]{2}:[0-9]{2}/T/g; s/[0-9]{6,}/N/g" "$T/d.out"; } >> "$T/stdout.cur"
}
: > "$T/dispatch.cur"; : > "$T/stdout.cur"
D "(none)"
D bogus bogus
D running running
D stop stop
D status-json status-json
D status-line status-line
D get get
D "set(no args)" set
D "set VM_MEM_MB" set VM_MEM_MB 768
D traffic traffic
D traffic-reset traffic-reset
D traffic-split traffic-split
D "guest-stats 0" guest-stats 0
D "ipv6(no arg)" ipv6
D ack-trip ack-trip
D "expand(no arg)" expand
D sync sync
D "vpn-enable(no id)" vpn-enable
D "vpn-disable(no id)" vpn-disable
D "vpn-delete no_such" vpn-delete no_such
D "vpn-import(no arg)" vpn-import
D "ls(no arg)" ls
D config-export config-export
D "config-import(no arg)" config-import
D project project
D luci luci
D log-export log-export
D diag-export diag-export
D "uninstall-now(no confirm)" uninstall-now
D clash-ping clash-ping
D "clash-call(empty)" clash-call
D "clash-ws-close(empty)" clash-ws-close
D "internal(none)" internal
D "internal bogus" internal bogus
D "internal dump-config-keys" internal dump-config-keys
D "internal config-hash" internal config-hash
D "internal valid-kv ok" internal valid-kv VM_MEM_MB 768
D "internal valid-kv bad" internal valid-kv VM_MEM_MB 99999
D "internal set-kv(no args)" internal set-kv
D "internal vm(none)" internal vm
D "internal vm status" internal vm status
D "internal traffic" internal traffic
D "internal diag-snap" internal diag-snap
D "internal uninstall-worker(no args)" internal uninstall-worker
if [ -n "${XR_GOLDEN_RECORD:-}" ]; then mkdir -p "$ROOT/tests-sh/golden"; cp "$T/dispatch.cur" "$ROOT/tests-sh/golden/cli-dispatch.txt"
else chk 'diff -u "$ROOT/tests-sh/golden/cli-dispatch.txt" "$T/dispatch.cur"'; fi
# 04f：完整 stdout 金样再补几条有实际输出的调用（VM 已停、无 clash 通道）
D "ls vpn dir" ls /storage/emulated/0/Download/vpn ovpn
D "ls storage root" ls /storage/emulated/0
D "clash-call ping" clash-call '{"op":"ping"}'
D "clash-call bad json" clash-call '{'
D "clash-call array" clash-call '[1]'
D "clash-stream bad args" clash-stream "" x
D "clash-stream no channel" clash-stream w1 /logs
D "clash-ws-send no channel" clash-ws-send w1 text hi
D "clash-ws-close no channel" clash-ws-close w1
D "boot-tail" boot-tail -1 -1
D "vpn-delete no_such" vpn-delete no_such
D "vpn-import bad path" vpn-import /data/adb/x.ovpn
D "internal net status" internal net status
D "internal net bogus" internal net bogus
D "traffic json" traffic json
if [ -n "${XR_GOLDEN_RECORD:-}" ]; then cp "$T/stdout.cur" "$ROOT/tests-sh/golden/cli-stdout.txt"
else chk 'diff -u "$ROOT/tests-sh/golden/cli-stdout.txt" "$T/stdout.cur"'; fi
# stdout 写失败（D5-B）：写到 /dev/full 得到 ENOSPC，命令以 141 结束，stderr 不含 panic 文本
$XR status-json >/dev/full 2>"$T/full.err"; rc=$?
chk '[ "$rc" -eq 141 ] && ! grep -qi panic "$T/full.err"'
$XR get >/dev/full 2>"$T/full.err"; rc=$?
chk '[ "$rc" -eq 141 ] && ! grep -qi panic "$T/full.err"'

# 日志时区（需求 4a）：XR_TZ_OFFSET 覆盖手机时区，module.log 新行的小时与该偏移下的当前小时一致（允许跨小时）；
# 用两个相差很大的偏移，避免与宿主时区巧合；不设置时回退 date +%z，只要求正常运行
for tzc in "+0800 UTC-8" "-1100 UTC+11"; do
  off=${tzc% *}; ptz=${tzc#* }
  h0=$(TZ=$ptz date +%H); XR_TZ_OFFSET=$off $XR set XR_DEBUG 0 >/dev/null; h1=$(TZ=$ptz date +%H)
  lh=$(tail -n 1 "$LOG" | cut -c12-13)
  chk 'tail -n 1 "$LOG" | grep -q "调试模式已关闭" && { [ "$lh" = "$h0" ] || [ "$lh" = "$h1" ]; }'
done
chk '$XR set XR_DEBUG 0 >/dev/null && tail -n 1 "$LOG" | grep -q "^[0-9-]\{10\} [0-9:]\{8\} .*调试模式已关闭"'
# 立即卸载：必须带 confirm；模块目录名与 id 不符时拒绝（开发树里不会删源码）；
# 正常时立即返回并同步删除模块目录（不遗留 remove 标记触发管理器恢复按钮），脱离会话的后台进程跑 uninstall.sh 再清理数据
out="$($XR uninstall-now)"; chk '[ $? -eq 2 ] && [ -d "$T/mod/scripts" ]'
out="$($XR uninstall-now confirm)"; chk '[ $? -ne 0 ] && echo "$out" | grep -q "模块目录异常" && [ -d "$T/mod/scripts" ] && [ ! -e "$T/mod/remove" ]'
mkdir -p "$T/mods" "$T/upd/xrouter"; cp -a "$T/mod" "$T/mods/xrouter"
printf '#!/bin/sh
echo "ran ${0%%/*}" > "%s/uninst.ran"
' "$T" > "$T/mods/xrouter/uninstall.sh"
t0=$(date +%s); out="$(MODDIR="$T/mods/xrouter" XR_MODULES_UPDATE="$T/upd" sh "$T/mods/xrouter/scripts/xr" uninstall-now confirm)"; t1=$(date +%s)
chk '[ "$out" = "{\"ok\":true}" ] && [ $((t1 - t0)) -le 1 ] && [ ! -e "$T/mods/xrouter" ] && [ ! -e "$T/mods/xrouter/remove" ]'
i=0; while [ ! -f "$T/uninst.ran" ] && [ $i -lt 40 ]; do sleep 0.25; i=$((i+1)); done
chk '[ ! -e "$T/mods/xrouter" ] && [ ! -e "$T/upd/xrouter" ] && [ -f "$T/uninst.ran" ]'
# 用法错误
out="$($XR bogus)"; chk '[ $? -eq 2 ]'
out="$($XR expand abc)"; chk '[ $? -eq 2 ]'
if [ "$fail" = 0 ]; then echo "test-xr OK"; else echo "test-xr FAILED"; exit 1; fi
