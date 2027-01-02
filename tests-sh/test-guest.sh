#!/bin/sh
# shellcheck disable=SC2016,SC2317,SC2034
# XRouter: 虚拟机内脚本（xrouter-tunmtu / xrouter-vpnstat / xrouter-acct）模拟测试：假 ip / nft / logger，假 /sys/class/net
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LX="$ROOT/openwrt/files/usr/libexec"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail=0; chk() { if eval "$1"; then :; else echo "FAIL: $1"; fail=1; fi; }
mkdir -p "$T/bin" "$T/sys/eth0" "$T/ctl/host" "$T/ctl/guest"
export XRG_SYSNET="$T/sys" XRG_CTL="$T/ctl" XRG_TUN="$T/tun" XRG_TMP="$T/vs" PATH="$T/bin:$PATH" MOCK="$T"
echo 1500 > "$T/sys/eth0/mtu"
cat > "$T/bin/ip" <<'EOF'
#!/bin/sh
echo "ip $*" >> "$MOCK/ip.calls"
case "$*" in
  "link set dev "*" mtu "*) echo "$6" > "$XRG_SYSNET/$4/mtu" ;;
  "-4 -o addr show dev tun0") echo "5: tun0    inet 10.8.0.5/24 scope global tun0" ;;
  "-4 -o addr show dev tun1") ;;
  "-6 -o addr show dev tun1 scope global") echo "6: tun1    inet6 fd00:9::6/64 scope global" ;;
  "-4 route show dev tun0") printf '%s\n' "0.0.0.0/1 via 10.8.0.1" "10.8.0.0/24 proto kernel" "192.168.31.0/24 via 10.8.0.1" ;;
  "-4 route show dev tun1") echo "192.168.50.0/24 via 10.9.0.1" ;;
esac
exit 0
EOF
cat > "$T/bin/nft" <<'EOF'
#!/bin/sh
echo "nft $*" >> "$MOCK/nft.calls"
[ "$1" = -f ] && cp "$2" "$MOCK/nft.last"
[ "$1" = list ] && [ -f "$MOCK/nft.last" ] && exit 0
[ "$1" = list ] && exit 1
exit 0
EOF
printf '#!/bin/sh\necho "$*" >> "$MOCK/logger.calls"\n' > "$T/bin/logger"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/pidof"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/uci"
chmod +x "$T/bin/"*
TM="sh $LX/xrouter-tunmtu"; VS="sh $LX/xrouter-vpnstat"
# busybox sh（独立 applet 模式）优先用自带的 ip / nft 等，假命令不生效：跳过
[ "$(command -v ip)" = "$T/bin/ip" ] || { echo "test-guest skip (applets shadow mocks)"; exit 0; }

# 1. 每条 tun* 各按外层协议扣封装开销（不写死 tun0）；上游 MTU 取手机侧 host/mtu
mkdir -p "$T/sys/tun0" "$T/sys/tun1"; echo 1500 > "$T/sys/tun0/mtu"; echo 1500 > "$T/sys/tun1/mtu"
echo 1410 > "$T/ctl/host/mtu"
$TM proto tun0 udp4; $TM proto tun1 tcp6; $TM apply
chk '[ "$(cat "$T/sys/tun0/mtu")" = 1342 ] && [ "$(cat "$T/sys/tun1/mtu")" = 1308 ]'
chk '[ "$($TM show | tr "\n" ";")" = "tun0 1342 1302 1282;tun1 1308 1268 1248;" ]'
# MSS 钳制：独立表原子替换（先建再删再定义），进出每条隧道、IPv4 / IPv6 分开
chk 'head -n 3 "$T/nft.last" | tr "\n" ";" | grep -qx "table inet xrouter_tun;delete table inet xrouter_tun;table inet xrouter_tun {;"'
chk 'grep -q "oifname \"tun0\" meta nfproto ipv4 tcp flags & (syn|rst) == syn tcp option maxseg size > 1302 tcp option maxseg size set 1302" "$T/nft.last"'
chk 'grep -q "iifname \"tun1\" meta nfproto ipv6 .* size set 1248" "$T/nft.last"'
chk '[ "$(grep -c "priority mangle" "$T/nft.last")" = 2 ] && ! sed -n "/chain output/,/}/p" "$T/nft.last" | grep -q iifname'
# 内容不变不重复加载
n="$(grep -c "^nft -f" "$T/nft.calls")"; $TM apply; chk '[ "$(grep -c "^nft -f" "$T/nft.calls")" = "$n" ]'
# 2. 上游变化：只改 MTU 不重启；外层未知按 udp6；下限 1280
echo 1500 > "$T/ctl/host/mtu"; $TM proto tun1 bogus; $TM apply
chk '[ "$(cat "$T/sys/tun0/mtu")" = 1432 ] && [ "$(cat "$T/sys/tun1/mtu")" = 1412 ]'
echo 1300 > "$T/ctl/host/mtu"; $TM apply; chk '[ "$(cat "$T/sys/tun0/mtu")" = 1280 ]'
echo 9000 > "$T/ctl/host/mtu"; echo 1400 > "$T/sys/eth0/mtu"; $TM apply; chk '[ "$(cat "$T/sys/tun0/mtu")" = 1432 ]'
XRG_ETH0_CAP=1 $TM apply; chk '[ "$(cat "$T/sys/tun0/mtu")" = 1332 ]'
rm -f "$T/ctl/host/mtu"; $TM apply; chk '[ "$(cat "$T/sys/tun0/mtu")" = 1332 ]'
# 隧道消失：清掉记录与规则
rm -rf "$T/sys/tun0"; $TM apply; chk '[ ! -f "$T/tun/tun0.proto" ] && ! grep -q tun0 "$T/nft.last"'
mkdir -p "$T/sys/tun0"; echo 1500 > "$T/sys/tun0/mtu"
chk '$TM bad >/dev/null; [ $? -eq 2 ]'

# 3. 隧道上报：每条一行（名称、地址、MTU、路由；分半默认路由不上报），汇总兼容旧版
echo home > "$T/tun/tun0.name"
$VS
chk '[ "$(cat "$T/ctl/guest/openvpn.status")" = up ] && [ "$(cat "$T/ctl/guest/openvpn.addr")" = 10.8.0.5/24 ] && [ "$(cat "$T/ctl/guest/openvpn.if")" = tun0 ]'
chk '[ "$(sed -n 1p "$T/ctl/guest/openvpn.tunnels")" = "tun0|home|10.8.0.5/24|1500|10.8.0.0/24,192.168.31.0/24" ]'
chk '[ "$(sed -n 2p "$T/ctl/guest/openvpn.tunnels")" = "tun1|tun1|fd00:9::6/64|1312|192.168.50.0/24" ]'
chk '[ "$(sort "$T/ctl/guest/openvpn.routes" | tr "\n" " ")" = "10.8.0.0/24 192.168.31.0/24 192.168.50.0/24 " ]'
# 内容没变不重写（避免刷闪存）
touch -d "2001-01-01" "$T/ctl/guest/openvpn.tunnels"; $VS; chk '[ "$(date -r "$T/ctl/guest/openvpn.tunnels" +%Y)" = 2001 ]'
rm -rf "$T/sys/tun0" "$T/sys/tun1"; $VS
chk '[ "$(cat "$T/ctl/guest/openvpn.status")" = down ] && [ ! -s "$T/ctl/guest/openvpn.tunnels" ] && [ ! -s "$T/ctl/guest/openvpn.routes" ]'

# 4. 分来源流量计数表：手机 / 热点 × 公网 / 内网
rm -f "$T/nft.last"; sh "$LX/xrouter-acct" init
chk 'grep -q "^table inet xrouter_acct {" "$T/nft.last" && [ "$(grep -c "^  counter " "$T/nft.last")" = 8 ] && grep -q "hook forward priority -5" "$T/nft.last"'
chk 'grep -q "iifname \"eth1\" oifname \"tun\*\" counter name hs_lan_up return" "$T/nft.last" && grep -q "ip saddr 172.29.233.1 counter name ph_wan_up return" "$T/nft.last"'
chk '! grep -qE "chain (fwd|forward) " "$T/nft.last"'   # fwd 是 nft 关键字
cat > "$T/bin/nft" <<'EOF'
#!/bin/sh
[ "$1" = list ] && [ "$2" = counters ] && printf 'table inet xrouter_acct {\n\tcounter ph_wan_up {\n\t\tpackets 3 bytes 100\n\t}\n\tcounter hs_lan_dn {\n\t\tpackets 9 bytes 4096\n\t}\n}\n'
exit 0
EOF
chk '[ "$(sh "$LX/xrouter-acct" show)" = "100 0 0 0 0 0 0 4096" ]'

# 5. OpenClash 状态上报（xrouter-clashstat）：未安装 / 核心未启动 / 已安装+已启动
export XRG_CLASH_UI="$T/zb"
mkdir -p "$XRG_CLASH_UI"
sh "$LX/xrouter-clashstat"
chk 'grep -qx "installed=0" "$T/ctl/guest/openclash.status" && grep -qx "running=0" "$T/ctl/guest/openclash.status" && grep -qx "port=9090" "$T/ctl/guest/openclash.status"'
echo "<html>zashboard</html>" > "$XRG_CLASH_UI/index.html"
printf '#!/bin/sh\n[ "$1" = clash ] && exit 0; exit 1\n' > "$T/bin/pidof"
printf '#!/bin/sh\n[ "$3" = "openclash.config.cn_port" ] && echo 9092; exit 0\n' > "$T/bin/uci"
chmod +x "$T/bin/pidof" "$T/bin/uci"
sh "$LX/xrouter-clashstat"
chk 'grep -qx "installed=1" "$T/ctl/guest/openclash.status" && grep -qx "running=1" "$T/ctl/guest/openclash.status" && grep -qx "port=9092" "$T/ctl/guest/openclash.status"'
touch -d "2001-01-01" "$T/ctl/guest/openclash.status"
sh "$LX/xrouter-clashstat"
chk '[ "$(date -r "$T/ctl/guest/openclash.status" +%Y)" = 2001 ]'

# 6. OpenClash hvc1 内部通道（xrouter-clashd）：ui 静态读取 + 越权拦截 + 本地 HTTP 代理 + WebSocket
if command -v ruby >/dev/null 2>&1 && ruby -rjson -rsocket -e 'exit 0' 2>/dev/null; then
  ruby - "$LX/xrouter-clashd" "$XRG_CLASH_UI" <<'PYRB' || fail=1
require "json"
require "socket"
require "digest/sha1"

clashd, ui_dir = ARGV
srv = TCPServer.new("127.0.0.1", 0)
port = srv.addr[1]
t_srv = Thread.new do
  loop do
    c = srv.accept
    Thread.new(c) do |s|
      req = +""
      req << s.readpartial(4096) until req.include?("\r\n\r\n")
      hdr, rest = req.split("\r\n\r\n", 2)
      first = hdr.lines.first.to_s
      if first.start_with?("GET /version")
        auth = hdr[/^Authorization:\s*(.+)$/i, 1].to_s.strip
        body = JSON.generate(version: "mihomo-test", auth: auth)
        s.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
      elsif first.start_with?("POST /cache/dns/flush")
        auth = hdr[/^Authorization:\s*(.+)$/i, 1].to_s.strip
        clen = hdr[/^Content-Length:\s*(.+)$/i, 1].to_s.strip
        if auth == "Bearer topsecret" && clen == "0"
          s.write("HTTP/1.1 204 No Content\r\n\r\n")
        else
          s.write("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
        end
      elsif first.start_with?("GET /ws")
        key = hdr[/^Sec-WebSocket-Key:\s*(.+)$/i, 1].to_s.strip
        acc = [Digest::SHA1.digest("#{key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11")].pack("m0")
        s.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{acc}\r\n\r\n")
        msg = '{"down":1024}'.b
        s.write([0x81, msg.bytesize].pack("CC") + msg)
        sleep 0.2
        s.write([0x88, 2, 1000].pack("CCn"))
      end
    ensure
      s.close rescue nil
    end
  end
rescue StandardError
  nil
end

env = {
  "XRG_HVC_DEV" => "-",
  "XRG_CLASH_UI" => ui_dir,
  "XRG_CLASH_PORT" => port.to_s,
  "XRG_CLASH_SECRET" => "topsecret",
  "XRG_CLASH_RUNNING" => "1"
}
IO.popen(env, ["ruby", clashd], "r+") do |io|
  io.puts(JSON.generate(id: 1, op: "ping"))
  r1 = JSON.parse(io.gets)
  abort("ping failed: #{r1}") unless r1["ok"] && r1["installed"] && r1["running"] && r1["port"] == port

  io.puts(JSON.generate(id: 2, op: "ui", path: "index.html"))
  r2 = JSON.parse(io.gets)
  abort("ui index failed: #{r2}") unless r2["ok"] && r2["body_b64"].unpack1("m0").include?("zashboard")

  File.binwrite(File.join(ui_dir, "logo.webp"), "RIFFwebp")
  io.puts(JSON.generate(id: 21, op: "ui", path: "logo.webp"))
  r21 = JSON.parse(io.gets)
  abort("ui webp mime failed: #{r21}") unless r21["ok"] && r21["mime"] == "image/webp"

  io.puts(JSON.generate(id: 3, op: "ui", path: "../etc/passwd"))
  r3 = JSON.parse(io.gets)
  abort("ui traversal not blocked: #{r3}") if r3["ok"]

  io.puts(JSON.generate(id: 4, op: "req", method: "GET", path: "/version", headers: { "Authorization" => "Bearer xrouter-internal" }))
  r4 = JSON.parse(io.gets)
  body4 = JSON.parse(r4["body_b64"].unpack1("m0"))
  abort("req proxy failed: #{r4} #{body4}") unless r4["status"] == 200 && body4["auth"] == "Bearer topsecret"

  io.puts(JSON.generate(id: 41, op: "req", method: "POST", path: "/cache/dns/flush"))
  r41 = JSON.parse(io.gets)
  abort("dns flush proxy failed: #{r41}") unless r41["ok"] && r41["status"] == 204

  io.puts(JSON.generate(id: 5, op: "ws_open", ws_id: "w1", path: "/ws?token=xrouter-internal"))
  got = []
  3.times { got << JSON.parse(io.gets) }
  unless got.any? { |g| g["op"] == "ws_open_ok" } && got.any? { |g| g["op"] == "ws_msg" && g["data"].include?("1024") }
    abort("ws failed: #{got}")
  end
end
srv.close
PYRB
fi

# 7. OpenClash / Argon 首次开机离线安装（--no-network 避免无网超时阻塞 70s）、登录页关图去模糊、去 sleep 5 与自启软链检查
AR_DEF="$ROOT/openwrt/files/etc/uci-defaults/25-xrouter-argon"
OC_DEF="$ROOT/openwrt/files/etc/uci-defaults/30-xrouter-openclash"
OC_RDY="$ROOT/openwrt/files/etc/init.d/xrouter-ready"
chk '[ ! -e "$ROOT/openwrt/files/etc/uci-defaults/25-xrouter-aurora" ] && [ -x "$AR_DEF" ]'
chk 'grep -q "apk add --no-network " "$AR_DEF" && grep -q "apk add --no-network " "$OC_DEF"'
chk '! grep -En "^[[:space:]]*apk add " "$ROOT/openwrt/files/etc/uci-defaults/"* | grep -v -- "--no-network"'
chk 'grep -q "online_wallpaper=.none." "$AR_DEF" && grep -q "blur=.0." "$AR_DEF" && grep -q "login_style=.centered." "$AR_DEF"'
chk 'grep -q "length(bgArry.bgUrl) > 0" "$AR_DEF" && grep -q "luci.main.mediaurlbase=./luci-static/argon." "$AR_DEF"'
chk 'grep -q "sleep 5" "$OC_DEF" && grep -q "sleep 5" "$ROOT/openwrt/files/etc/init.d/xrouter-net"'
chk 'grep -q "/etc/init.d/openclash enable" "$OC_DEF" && ! grep -q "/etc/init.d/openclash disable" "$OC_DEF"'
chk 'grep -q "openclash.config.enable=0" "$OC_DEF"'
chk 'grep -q "/etc/init.d/openclash enabled" "$OC_RDY" && grep -q "/etc/init.d/openclash boot" "$OC_RDY"'

# 8. xrouter-vpn 上报 IPv6 状态：内容不变不替换 guest/ipv6（控制目录在手机闪存上），临时文件写在客机 /tmp
VPN_INIT="$ROOT/openwrt/files/etc/init.d/xrouter-vpn"
mkdir -p "$T/ip6/usr/libexec" "$T/ip6/tmp" "$T/ip6/ctl/guest"
printf '#!/bin/sh\ncat "%s/ip6/state"\n' "$T" > "$T/ip6/usr/libexec/xrouter-ipv6"; chmod +x "$T/ip6/usr/libexec/xrouter-ipv6"
sed -n '/# ipv6-report-begin/,/# ipv6-report-end/p' "$VPN_INIT" | sed -e "s# /tmp/xrouter-ipv6.state# $T/ip6/tmp/xrouter-ipv6.state#g" -e "s#/usr/libexec/xrouter-ipv6 #$T/ip6/usr/libexec/xrouter-ipv6 #g" > "$T/ip6/step.sh"
chk '[ "$(grep -c . "$T/ip6/step.sh")" -ge 3 ] && ! grep -q "> \"\${CTL}/guest/ipv6.tmp\"" "$VPN_INIT"'
echo "1" > "$T/ip6/state"
CTL="$T/ip6/ctl" sh "$T/ip6/step.sh"
chk '[ "$(cat "$T/ip6/ctl/guest/ipv6")" = 1 ] && [ ! -e "$T/ip6/ctl/guest/ipv6.tmp" ]'
touch -t 200001010000 "$T/ip6/ctl/guest/ipv6"
CTL="$T/ip6/ctl" sh "$T/ip6/step.sh"
chk '[ -n "$(find "$T/ip6/ctl/guest/ipv6" -mtime +1000)" ]'   # 第二轮内容相同：不替换
echo "0" > "$T/ip6/state"
CTL="$T/ip6/ctl" sh "$T/ip6/step.sh"
chk '[ "$(cat "$T/ip6/ctl/guest/ipv6")" = 0 ] && [ -z "$(find "$T/ip6/ctl/guest/ipv6" -mtime +1000)" ]'

# 9. xrouter-diag：nft 规则用 terse（不含 set 元素）并单列各 set 元素数；新增「监听端口」段（需求 4c）
mkdir -p "$T/diagbin"
cat > "$T/diagbin/nft" <<'EON'
#!/bin/sh
case "$*" in
  "-t list ruleset") printf 'table inet fw4 {\n\tset oc_v4 {\n\t\ttype ipv4_addr\n\t}\n\tchain forward {\n\t\tjump xr_fwd\n\t}\n}\n' ;;
  "-t list sets") printf 'table inet fw4 {\n\tset oc_v4 {\n\t\ttype ipv4_addr\n\t}\n}\n' ;;
  "list set inet fw4 oc_v4") printf 'table inet fw4 {\n\tset oc_v4 {\n\t\ttype ipv4_addr\n\t\telements = { 1.1.1.1, 2.2.2.0/24,\n\t\t\t     3.3.3.3 }\n\t}\n}\n' ;;
  *) exit 1 ;;
esac
EON
cat > "$T/diagbin/netstat" <<'EON'
#!/bin/sh
printf '%s\n' "Active Internet connections" "Proto Recv-Q Send-Q Local Foreign State" "tcp 0 0 172.29.233.254:22 0.0.0.0:* LISTEN" "tcp 0 0 :::80 :::* LISTEN"
EON
cat > "$T/diagbin/ss" <<'EON'
#!/bin/sh
printf '%s\n' "Total: 42" "TCP:   12 (estab 5, closed 1, orphaned 0, timewait 1)"
EON
chmod +x "$T/diagbin/"*
PATH="$T/diagbin:$PATH" sh "$LX/xrouter-diag" > "$T/diag.out" 2>&1
chk 'grep -q "^## nft 规则（terse" "$T/diag.out" && grep -q "jump xr_fwd" "$T/diag.out" && ! grep -q "elements" "$T/diag.out"'
chk 'grep -qx "inet fw4 oc_v4 3" "$T/diag.out"'
chk 'grep -qx "## 内存与连接跟踪" "$T/diag.out" && grep -q "Total: 42" "$T/diag.out"'
chk 'grep -q "tail -n 200 /tmp/openclash.log" "$LX/xrouter-diag"'
chk 'grep -qx "## 监听端口" "$T/diag.out" && grep -qx "172.29.233.254:22" "$T/diag.out" && grep -qx ":::80" "$T/diag.out" && grep -q "无 tentative/dadfailed 地址" "$T/diag.out"'
chk '! grep -q "## nft（前 400 行）" "$T/diag.out"'

# 10. xrouter-stats：CPU 两次采样差值、内存占用、邻居表去重计数（FAILED 不计），第二次调用不 sleep；watch 循环按 host/stats.cmd 应答（需求 8）
P="$T/stproc"; mkdir -p "$P/sys/net/netfilter" "$T/stbin" "$T/sttmp"
echo "cpu  100 0 100 700 100 0 0 0 0 0" > "$P/stat"
printf 'MemTotal:       1000 kB\nMemFree:         100 kB\nMemAvailable:    570 kB\n' > "$P/meminfo"
echo "0.15 0.10 0.05 1/80 123" > "$P/loadavg"
echo "19967.12 30000.00" > "$P/uptime"
echo 123 > "$P/sys/net/netfilter/nf_conntrack_count"
cat > "$T/stbin/ip" <<'EOS'
#!/bin/sh
case "$*" in
  "-4 neigh show dev eth1") printf '%s\n' "192.168.9.2 lladdr aa:bb:cc:dd:ee:01 REACHABLE" "192.168.9.3 lladdr aa:bb:cc:dd:ee:02 FAILED" ;;
  "-6 neigh show dev eth1") echo "fe80::1 lladdr aa:bb:cc:dd:ee:01 STALE" ;;
esac
EOS
printf '#!/bin/sh\necho "sleep $*" >> "%s/sleep.calls"\n' "$T" > "$T/stbin/sleep"
chmod +x "$T/stbin/"*
ST="sh $LX/xrouter-stats"
XRG_PROC="$P" XRG_TMP="$T/sttmp" PATH="$T/stbin:$PATH" $ST > "$T/st1.out"
chk '[ "$(cat "$T/sleep.calls")" = "sleep 1" ] && ! grep -q "^cpu_pct=" "$T/st1.out"'
echo "cpu  200 0 150 1000 100 0 0 0 0 0" > "$P/stat"
XRG_PROC="$P" XRG_TMP="$T/sttmp" PATH="$T/stbin:$PATH" $ST > "$T/st2.out"
chk '[ "$(grep -c . "$T/sleep.calls")" = 1 ]'   # 第二次调用有上次采样：不 sleep
chk '[ "$(cat "$T/st2.out")" = "$(printf "cpu_pct=33\nmem_pct=43\nload1=0.15\nuptime=19967\nconntrack=123\nhs=off\ndev_hotspot=1")" ]'
mkdir -p "$T/stw/ctl/host" "$T/stw/ctl/guest"
printf '#!/bin/sh\necho cpu_pct=5\n' > "$T/stw/xrouter-stats"; chmod +x "$T/stw/xrouter-stats"
sed -n '/# stats-cmd-begin/,/# stats-cmd-end/p' "$VPN_INIT" | sed -e "s#/usr/libexec/xrouter-stats#$T/stw/xrouter-stats#g" -e "s#/tmp/xrouter-stats.out#$T/stw/out#g" > "$T/stw/step.sh"
chk '[ "$(grep -c . "$T/stw/step.sh")" -ge 6 ]'
printf 'laststats=""\n. "%s/stw/step.sh"\n' "$T" > "$T/stw/round.sh"
CTL="$T/stw/ctl" sh "$T/stw/round.sh"
chk '[ ! -e "$T/stw/ctl/guest/stats" ]'   # 无请求不写
echo 111 > "$T/stw/ctl/host/stats.cmd"
printf 'laststats=""\n. "%s/stw/step.sh"\ntouch -t 200001010000 "$CTL/guest/stats"\n. "%s/stw/step.sh"\n' "$T" "$T" > "$T/stw/round.sh"
CTL="$T/stw/ctl" sh "$T/stw/round.sh"
chk '[ "$(head -n 1 "$T/stw/ctl/guest/stats")" = ts=111 ] && grep -qx cpu_pct=5 "$T/stw/ctl/guest/stats" && [ ! -e "$T/stw/ctl/guest/stats.tmp" ]'
chk '[ -n "$(find "$T/stw/ctl/guest/stats" -mtime +1000)" ]'   # 同一请求第二轮不重写
chk 'grep -q "echo 1 > \"\${CTL}/guest/stats.cap\"" "$VPN_INIT"'

# 11. xrouter-backup：导出 / 导入（sysupgrade 原生格式）、校验失败不还原、watch 同一请求只执行一次（需求 9a）
BK="$T/bk"; mkdir -p "$BK/bin" "$BK/ctl/host" "$BK/ctl/guest" "$BK/tmp" "$BK/src/etc/config" "$BK/bad/usr"
echo "config interface 'lan'" > "$BK/src/etc/config/network"; echo x > "$BK/bad/usr/x"
printf "DISTRIB_RELEASE='24.10.2'\nDISTRIB_REVISION='r28739'\n" > "$BK/release"
cat > "$BK/bin/sysupgrade" <<EOS
#!/bin/sh
echo "sysupgrade \$*" >> "$BK/sysupgrade.calls"
case "\$1" in
  -b) tar -czf "\$2" -C "$BK/src" etc ;;
  -r) [ -s "\$2" ] ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$BK/bin/sysupgrade"
BKR() { XRG_CTL="$BK/ctl" XRG_TMP="$BK/tmp" XRG_RELEASE="$BK/release" PATH="$BK/bin:$PATH" sh "$LX/xrouter-backup" "$@"; }
BKR export 111
chk '[ "$(sed -n 1,3p "$BK/ctl/guest/backup.ack")" = "$(printf "ts=111\nok\nfw=24.10.2 r28739")" ] && [ "$(sed -n 4p "$BK/ctl/guest/backup.ack")" = "size=$(($(wc -c < "$BK/ctl/guest/backup.tar.gz") + 0))" ]'
chk 'tar -tzf "$BK/ctl/guest/backup.tar.gz" | grep -qx "etc/config/network" && [ ! -e "$BK/ctl/guest/backup.tar.gz.tmp" ] && [ -z "$(ls "$BK/tmp")" ]'
cp "$BK/ctl/guest/backup.tar.gz" "$BK/ctl/host/backup.in.tar.gz"
BKR import 222
chk '[ "$(cat "$BK/ctl/guest/backup.ack")" = "$(printf "ts=222\nok")" ] && grep -q "^sysupgrade -r " "$BK/sysupgrade.calls" && [ -z "$(ls "$BK/tmp")" ]'
head -c 300 /dev/urandom > "$BK/ctl/host/backup.in.tar.gz"; : > "$BK/sysupgrade.calls"
BKR import 333
chk '[ "$(cat "$BK/ctl/guest/backup.ack")" = "$(printf "ts=333\nerr 归档损坏")" ] && ! grep -q -- "-r" "$BK/sysupgrade.calls"'
tar -czf "$BK/ctl/host/backup.in.tar.gz" -C "$BK/bad" usr
BKR import 444
chk '[ "$(cat "$BK/ctl/guest/backup.ack")" = "$(printf "ts=444\nerr 不是 OpenWrt 配置备份")" ] && ! grep -q -- "-r" "$BK/sysupgrade.calls"'
rm -f "$BK/ctl/host/backup.in.tar.gz"; BKR import 555
chk '[ "$(cat "$BK/ctl/guest/backup.ack")" = "$(printf "ts=555\nerr 未找到归档")" ]'
# watch 单步：同一个 backup.cmd 连续两轮只执行一次；无请求不写
mkdir -p "$BK/w/ctl/host" "$BK/w/ctl/guest"
printf '#!/bin/sh\necho "$*" >> "%s/w/run.calls"\n' "$BK" > "$BK/w/xrouter-backup"; chmod +x "$BK/w/xrouter-backup"
sed -n '/# backup-cmd-begin/,/# backup-cmd-end/p' "$VPN_INIT" | sed -e "s#/usr/libexec/xrouter-backup#$BK/w/xrouter-backup#g" > "$BK/w/step.sh"
chk '[ "$(grep -c . "$BK/w/step.sh")" -ge 6 ]'
printf 'lastbackup=""\n. "%s/w/step.sh"\n. "%s/w/step.sh"\n' "$BK" "$BK" > "$BK/w/round.sh"
CTL="$BK/w/ctl" sh "$BK/w/round.sh"
chk '[ ! -e "$BK/w/run.calls" ] && [ -z "$(ls "$BK/w/ctl/guest")" ]'
echo "export 777" > "$BK/w/ctl/host/backup.cmd"
CTL="$BK/w/ctl" sh "$BK/w/round.sh"
chk '[ "$(cat "$BK/w/run.calls")" = "export 777" ]'
chk 'grep -q "echo 1 > \"\${CTL}/guest/backup.cap\"" "$VPN_INIT"'
chk 'grep -qx "set firewall\.vpn\.input=.ACCEPT." "$ROOT/openwrt/files/etc/uci-defaults/10-xrouter" && grep -qx "set firewall\.vpn\.input=.ACCEPT." "$ROOT/openwrt/files/etc/init.d/xrouter-net"'
chk '! grep -q "firewall\.vpn\.network" "$ROOT/openwrt/files/etc/uci-defaults/10-xrouter" && grep -q "delete firewall\.vpn\.network" "$ROOT/openwrt/files/etc/init.d/xrouter-net"'
chk 'grep -q "rebind_protection=.0." "$ROOT/openwrt/files/etc/uci-defaults/10-xrouter" && grep -q "rebind_protection=.0." "$ROOT/openwrt/files/etc/init.d/xrouter-net"'
chk 'grep -q "filter_aaaa=.1." "$ROOT/openwrt/files/etc/uci-defaults/20-xrouter-ipv6" && grep -q "filter_aaaa=" "$ROOT/openwrt/files/usr/libexec/xrouter-ipv6"'
chk '! grep -q "echo \"fast-io\"" "$VPN_INIT"'
chk 'grep -q "^net.core.somaxconn=4096$" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf" && grep -q "^net.ipv4.tcp_max_syn_backlog=4096$" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf"'

# 12. xrouter-tunmtu 上限封顶：服务端推送 tun-mtu=1400 时，Wi-Fi(1500) 下不得抬高到 1432；切 5G(1410) 降至 1342，切回 Wi-Fi 恢复到 1400
rm -rf "$T/sys/tun0" "$T/sys/tun1" "$T/tun"
mkdir -p "$T/sys/tun0" "$T/tun"
echo 1400 > "$T/sys/tun0/mtu"
echo 1500 > "$T/ctl/host/mtu"
$TM proto tun0 udp4 1400; $TM apply
chk '[ "$(cat "$T/sys/tun0/mtu")" = 1400 ] && [ "$($TM show)" = "tun0 1400 1360 1340" ]'
echo 1410 > "$T/ctl/host/mtu"; $TM apply
chk '[ "$(cat "$T/sys/tun0/mtu")" = 1342 ] && [ "$($TM show)" = "tun0 1342 1302 1282" ]'
echo 1500 > "$T/ctl/host/mtu"; $TM apply
chk '[ "$(cat "$T/sys/tun0/mtu")" = 1400 ] && [ "$($TM show)" = "tun0 1400 1360 1340" ]'
rm -rf "$T/sys/tun0"; $TM apply
chk '[ ! -f "$T/tun/tun0.cap" ] && [ ! -f "$T/tun/tun0.proto" ]'

# 13. OpenVPN 双向同步（xrouter-vpnsync）、热插拔钩子（90-xrouter）、路由去重、公网路由豁免与 best_gw 脱敏
VP="$T/vp"; mkdir -p "$VP/bin" "$VP/ctl/host/vpn" "$VP/ctl/guest" "$VP/ovpn" "$VP/tmp"
: > "$VP/uci.db"
cat > "$VP/bin/uci" <<'EOU'
#!/bin/sh
[ "$1" = -q ] && shift
DB="$VP_DB"
case "$1" in
  show) grep "^${2}\." "$DB" 2>/dev/null || true ;;
  get)
    v="$(awk -F= -v k="$2" '$1==k{sub(/^[^=]*=/,""); gsub(/^'\''|'\''$/,""); print; f=1; exit} END{exit(f?0:1)}' "$DB" 2>/dev/null)" || exit 1
    printf '%s\n' "$v" ;;
  set)
    k="${2%%=*}"; val="${2#*=}"; val="${val#\'}"; val="${val%\'}"
    grep -v "^${k}=" "$DB" > "$DB.tmp" 2>/dev/null || : > "$DB.tmp"
    if [ "$val" = openvpn ] && [ "${k#openvpn.}" = "${k##*.}" ]; then
      printf '%s=%s\n' "$k" "$val" >> "$DB.tmp"
    else
      printf "%s='%s'\n" "$k" "$val" >> "$DB.tmp"
    fi
    mv -f "$DB.tmp" "$DB" ;;
  delete)
    grep -vE "^${2}(=|\.)" "$DB" > "$DB.tmp" 2>/dev/null || : > "$DB.tmp"
    mv -f "$DB.tmp" "$DB" ;;
  commit) echo "commit $2" >> "$VP_CALLS" ;;
esac
exit 0
EOU
cat > "$VP/init-ovpn" <<'EOI'
#!/bin/sh
echo "openvpn $1" >> "$VP_CALLS"
exit 0
EOI
printf '#!/bin/sh\nexit 0\n' > "$VP/hotplug-bin"
chmod +x "$VP/bin/uci" "$VP/init-ovpn" "$VP/hotplug-bin"
VPS() {
  VP_DB="$VP/uci.db" VP_CALLS="$VP/calls" XRG_CTL="$VP/ctl" XRG_OVPN_DIR="$VP/ovpn" XRG_TMP="$VP/tmp" \
    XRG_INIT_OVPN="$VP/init-ovpn" XRG_HOTPLUG_BIN="$VP/hotplug-bin" PATH="$VP/bin:$PATH" sh "$LX/xrouter-vpnsync" "$@"
}
# 13a. 预置残缺僵尸节 xr_zombie（配置文件已被 LuCI 删除 unlink）+ LuCI 原生创建的 luci_re（未同步过）
printf '%s\n' \
  "openvpn.custom_config=openvpn" "openvpn.custom_config.config='/etc/openvpn/my-vpn.conf'" \
  "openvpn.xr_zombie=openvpn" "openvpn.xr_zombie.enabled='1'" "openvpn.xr_zombie.config='$VP/ovpn/xr_zombie.conf'" \
  "openvpn.luci_re=openvpn" "openvpn.luci_re.enabled='1'" "openvpn.luci_re.config='$VP/ovpn/luci_re.ovpn'" > "$VP/uci.db"
printf 'client\nremote 198.51.100.10 1194\n' > "$VP/ovpn/luci_re.ovpn"
# 手机侧导入未启用的 home（enabled=0）并执行 apply：僵尸节被清除、LuCI 的 luci_re 保留且不触发 stop、home 写入 UCI 且不含覆盖用户脚本的 up/down
printf 'client\nremote 198.51.100.20 1194\nup /etc/rtvpn/watch.sh\n' > "$VP/ctl/host/vpn/home.ovpn"
echo 0 > "$VP/ctl/host/vpn/home.enabled"
echo "disable 101" > "$VP/ctl/host/openvpn.cmd"
VPS apply
chk '! grep -q "xr_zombie" "$VP/uci.db" && grep -q "^openvpn\.luci_re=openvpn$" "$VP/uci.db" && grep -q "^openvpn\.xr_home=openvpn$" "$VP/uci.db"'
chk '! grep -q "^up /etc/openvpn/xrouter-up.sh$" "$VP/ovpn/xr_home.conf" && grep -qx "openvpn reload" "$VP/calls"'
chk '[ "$(cat "$VP/ctl/guest/openvpn.ack")" = "disable 101" ] && [ -s "$VP/ctl/guest/vpn/luci_re.ovpn" ] && [ -s "$VP/ctl/guest/vpn/home.ovpn" ]'
chk 'grep -q "^luci_re|1|luci_re|" "$VP/ctl/guest/openvpn.uci" && grep -q "^home|0|xr_home|" "$VP/ctl/guest/openvpn.uci"'
# 13b. 无变更再次 poll：不重写 guest/openvpn.uci（保护闪存）
rev1="$(head -n 1 "$VP/ctl/guest/openvpn.uci")"
VPS poll
chk '[ "$(head -n 1 "$VP/ctl/guest/openvpn.uci")" = "$rev1" ]'
# 13c. 在 LuCI 中删除 xr_home（模拟只 unlink 配置文件）：poll 自动清除残留 UCI 节并更新版本号，移除 guest/vpn/home.ovpn
rm -f "$VP/ovpn/xr_home.conf"
VPS poll
rev2="$(head -n 1 "$VP/ctl/guest/openvpn.uci")"
chk '[ "$rev2" != "$rev1" ] && ! grep -q "^home|" "$VP/ctl/guest/openvpn.uci" && [ ! -e "$VP/ctl/guest/vpn/home.ovpn" ] && ! grep -q "xr_home" "$VP/uci.db"'
# 13d. 手机侧随后也删除 luci_re（此时已在 .xrouter-known 中）：apply 彻底删除 luci_re 并 stop openvpn
rm -f "$VP/ctl/host/vpn/home.ovpn" "$VP/ctl/host/vpn/home.enabled"
: > "$VP/calls"; echo "disable 102" > "$VP/ctl/host/openvpn.cmd"
VPS apply
chk '! grep -q "luci_re" "$VP/uci.db" && [ ! -e "$VP/ovpn/luci_re.ovpn" ] && grep -qx "openvpn stop" "$VP/calls"'

# 13e. 90-xrouter 热插拔脚本：被 source 时不得 exit，且能把 INSTANCE 名与外层协议传给 xrouter-up.sh
HP="$ROOT/openwrt/files/etc/hotplug.d/openvpn/90-xrouter"
chk '! grep -Eq "(^|[[:space:]];?)exit([[:space:]]|\$)" "$HP"'
mkdir -p "$T/hpbin"
printf '#!/bin/sh\necho "up name=${XR_INSTANCE} act=${ACTION}" >> "%s/hp.calls"\n' "$T" > "$T/hpbin/up.sh"
printf '#!/bin/sh\necho "dn name=${XR_INSTANCE} act=${ACTION}" >> "%s/hp.calls"\n' "$T" > "$T/hpbin/dn.sh"
chmod +x "$T/hpbin/up.sh" "$T/hpbin/dn.sh"
sed -e "s#/etc/openvpn/xrouter-up.sh#$T/hpbin/up.sh#g" -e "s#/etc/openvpn/xrouter-down.sh#$T/hpbin/dn.sh#g" "$HP" > "$T/hpbin/hook.sh"
( ACTION=up INSTANCE=xr_aligw_re . "$T/hpbin/hook.sh"; echo after >> "$T/hp.calls" )
chk '[ "$(tr "\n" ";" < "$T/hp.calls")" = "up name=xr_aligw_re act=up;after;" ]'

# 13f. xrouter-vpnstat 路由去重 + OpenClash @localnetwork 公网路由同步 + xrouter-diag best_gw 脱敏
mkdir -p "$T/sys/tun0" "$T/tun"; echo 1342 > "$T/sys/tun0/mtu"; echo aligw_re > "$T/tun/tun0.name"
cat > "$T/bin/ip" <<'EOF'
#!/bin/sh
case "$*" in
  "-4 -o addr show dev tun0") echo "5: tun0    inet 10.58.88.10/24 scope global tun0" ;;
  "-4 route show dev tun0") printf '%s\n' "10.58.88.0/24 proto kernel" "10.58.88.0/24 via 10.58.88.1" "47.94.238.107 via 10.58.88.1" ;;
esac
exit 0
EOF
printf '#!/bin/sh\n[ "$1" = clash ] && exit 0; exit 1\n' > "$T/bin/pidof"
cat > "$T/bin/nft" <<'EOF'
#!/bin/sh
echo "nft $*" >> "$MOCK/oc_nft.calls"
case "$*" in
  "list set inet fw4 localnetwork") exit 0 ;;
  "get element inet fw4 localnetwork "*) exit 0 ;;
  "add element inet fw4 localnetwork "*) exit 0 ;;
esac
exit 0
EOF
chmod +x "$T/bin/ip" "$T/bin/pidof" "$T/bin/nft"
$VS
chk '[ "$(cat "$T/ctl/guest/openvpn.tunnels")" = "tun0|aligw_re|10.58.88.10/24|1342|10.58.88.0/24,47.94.238.107" ]'
chk 'grep -qx "nft add element inet fw4 localnetwork { 47.94.238.107 }" "$T/oc_nft.calls" && ! grep -q "10.58.88.0/24" "$T/oc_nft.calls"'
cat > "$T/diagbin/logread" <<'EOD'
#!/bin/sh
printf '%s\n' "net_route_v4_best_gw query: dst 0.0.0.0" "net_route_v4_best_gw query: dst 47.101.165.36" "[ocloud]: [https://ocloud.example.com]" "[https://[2001:db8::88]:8443/api]"
EOD
chmod +x "$T/diagbin/logread"
PATH="$T/diagbin:$PATH" sh "$LX/xrouter-diag" > "$T/diag2.out" 2>&1
chk 'grep -q "dst 0.0.0.0" "$T/diag2.out" && grep -q "dst <VPN服务器>" "$T/diag2.out" && ! grep -q "47.101.165.36" "$T/diag2.out"'
chk 'grep -q "\[ocloud\]: \[<URL>\]" "$T/diag2.out" && ! grep -q "2001:db8::88" "$T/diag2.out"'
chk 'grep -q "USE_PROCD=1" "$VPN_INIT" && grep -q "procd_set_param respawn" "$VPN_INIT" && grep -q "^/etc/openvpn/$" "$ROOT/openwrt/files/etc/sysupgrade.conf"'

# 13g. 端到端验证 procd_set_param command：以 /bin/sh 直接拉起 xrouter-vpn watch_loop 时不得把 rc.common shebang 当注释退出，须真实响应 openvpn/stats/sync 命令
WL="$T/wl"; mkdir -p "$WL/ctl/host/vpn" "$WL/ctl/guest" "$WL/libexec" "$WL/tmp" "$WL/ovpn"
: > "$WL/uci.db"; : > "$WL/calls"
printf '#!/bin/sh\nexit 0\n' > "$VP/bin/sync"; chmod +x "$VP/bin/sync"
printf '#!/bin/sh\necho off\n' > "$WL/libexec/xrouter-hotspot"
printf '#!/bin/sh\necho 0\n' > "$WL/libexec/xrouter-ipv6"
printf '#!/bin/sh\necho cpu_pct=7\n' > "$WL/libexec/xrouter-stats"
printf '#!/bin/sh\nexit 0\n' > "$WL/libexec/xrouter-vpnstat"
printf '#!/bin/sh\nexit 0\n' > "$WL/libexec/xrouter-clashstat"
cat > "$WL/libexec/xrouter-vpnsync" <<EOW
#!/bin/sh
exec env VP_DB="$WL/uci.db" VP_CALLS="$WL/calls" XRG_CTL="$WL/ctl" XRG_OVPN_DIR="$WL/ovpn" XRG_TMP="$WL/vptmp" XRG_INIT_OVPN="$VP/init-ovpn" XRG_HOTPLUG_BIN="$VP/hotplug-bin" PATH="$VP/bin:\$PATH" sh "$LX/xrouter-vpnsync" "\$@"
EOW
chmod +x "$WL/libexec/"*
sed -e "s#^CTL=/var/run/xrouter\$#CTL=$WL/ctl#" \
    -e "s#/usr/libexec/#$WL/libexec/#g" \
    -e "s#/tmp/xrouter-#$WL/tmp/xrouter-#g" "$VPN_INIT" > "$WL/xrouter-vpn"
procd_cmd="$(sed -n 's/^[[:space:]]*procd_set_param command //p' "$VPN_INIT" | sed "s#/etc/init.d/xrouter-vpn#$WL/xrouter-vpn#")"
chk '[ "$procd_cmd" = "/bin/sh '"$WL"'/xrouter-vpn watch_loop" ]'
printf 'client\nremote 198.51.100.30 1194\n' > "$WL/ctl/host/vpn/home.ovpn"
echo 1 > "$WL/ctl/host/vpn/home.enabled"
echo "enable 501" > "$WL/ctl/host/openvpn.cmd"
echo "502" > "$WL/ctl/host/stats.cmd"
echo "503" > "$WL/ctl/host/sync.cmd"
PATH="$VP/bin:$PATH" $procd_cmd >/dev/null 2>&1 &
wl_pid=$!
i=0; while [ ! -f "$WL/ctl/guest/sync.ack" ] && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
kill "$wl_pid" 2>/dev/null || true; wait "$wl_pid" 2>/dev/null || true
chk '[ "$(cat "$WL/ctl/guest/hotspot" 2>/dev/null)" = off ] && [ "$(cat "$WL/ctl/guest/ipv6" 2>/dev/null)" = 0 ]'
chk '[ "$(cat "$WL/ctl/guest/openvpn.ack" 2>/dev/null)" = "enable 501" ] && grep -q "^home|1|xr_home|" "$WL/ctl/guest/openvpn.uci"'
chk '[ "$(head -n 1 "$WL/ctl/guest/stats" 2>/dev/null)" = "ts=502" ] && [ "$(cat "$WL/ctl/guest/sync.ack" 2>/dev/null)" = "ts=503" ]'
# 已启用配置覆盖重导（内容变化）时触发 restart 而非仅 reload
: > "$WL/calls"
printf 'client\nremote 198.51.100.99 1194\n' > "$WL/ctl/host/vpn/home.ovpn"
echo "enable 504" > "$WL/ctl/host/openvpn.cmd"
"$WL/libexec/xrouter-vpnsync" apply
chk 'grep -qx "openvpn restart" "$WL/calls"'

# 13h. 上游切换通知（handle_net_gen）：启动已有 net.gen 不误触；首次从空切换触发；断网（none）清 conntrack 并暂停运行中 OpenVPN；恢复时自动拉起已启用配置（若断网期间被停用则不拉起；无 init 回退 SIGHUP）
NG="$T/ng"; mkdir -p "$NG/bin" "$NG/ctl/host"
printf '#!/bin/sh\necho "conntrack $*" >> "%s/calls"\n' "$NG" > "$NG/bin/conntrack"
printf '#!/bin/sh\necho "logger $*" >> "%s/calls"\n' "$NG" > "$NG/bin/logger"
printf '#!/bin/sh\n[ "$1" = openvpn ] && [ -s "%s/ovpn.pid" ] && cat "%s/ovpn.pid" && exit 0\nexit 1\n' "$NG" "$NG" > "$NG/bin/pidof"
cat > "$NG/bin/uci" <<EOU
#!/bin/sh
[ "\$1" = -q ] && shift
[ "\$1" = show ] && [ "\$2" = openvpn ] && cat "$NG/uci.ovpn" 2>/dev/null
exit 0
EOU
cat > "$NG/init-ovpn" <<EOI
#!/bin/sh
echo "init-ovpn \$*" >> "$NG/calls"
case "\$1" in
  stop) : > "$NG/ovpn.pid" ;;
  restart|start) echo 9999 > "$NG/ovpn.pid" ;;
esac
exit 0
EOI
chmod +x "$NG/bin/"* "$NG/init-ovpn"
sed -n '/# net-gen-begin/,/# net-gen-end/p' "$VPN_INIT" > "$NG/netgen.sh"
chk 'grep -q "handle_net_gen()" "$NG/netgen.sh" && grep -q "lastnetgen=\"\$(cat \"\${CTL}/host/net.gen\"" "$VPN_INIT"'
# 启动前已有 net.gen -> 不误触；首次写入真实上游 -> 清 conntrack 并重启；断网 none -> 清 conntrack 并 stop；恢复 -> 即使 pid 为空也重启恢复
echo "openvpn.xr_home.enabled='1'" > "$NG/uci.ovpn"
echo 9999 > "$NG/ovpn.pid"
cat > "$NG/run.sh" <<EONG
CTL="$NG/ctl"
INIT_OVPN="$NG/init-ovpn"
ovpn_paused=0
. "$NG/netgen.sh"
echo "1 wlan0" > "\$CTL/host/net.gen"
lastnetgen="\$(cat "\$CTL/host/net.gen" 2>/dev/null)"
handle_net_gen
rm -f "\$CTL/host/net.gen"
lastnetgen="\$(cat "\$CTL/host/net.gen" 2>/dev/null)"
echo "1 rmnet_data4" > "\$CTL/host/net.gen"
handle_net_gen
echo "2 none" > "\$CTL/host/net.gen"
handle_net_gen
echo "3 wlan0" > "\$CTL/host/net.gen"
handle_net_gen
EONG
PATH="$NG/bin:$PATH" sh "$NG/run.sh"
chk '[ "$(grep -c "^conntrack -F$" "$NG/calls")" = 3 ]'
chk '[ "$(grep -c "^init-ovpn stop$" "$NG/calls")" = 1 ] && [ "$(grep -c "^init-ovpn restart$" "$NG/calls")" = 2 ]'
chk 'grep -q "上游切换（1 rmnet_data4）" "$NG/calls" && grep -q "上游断开（2 none），已清理 conntrack 并暂停隧道" "$NG/calls" && grep -q "上游切换（3 wlan0），已清理 conntrack 并恢复隧道" "$NG/calls"'
# 断网期间用户把 OpenVPN 全部关闭后恢复网络：不得误拉起 OpenVPN
: > "$NG/calls"; echo 9999 > "$NG/ovpn.pid"; echo "openvpn.xr_home.enabled='0'" > "$NG/uci.ovpn"
cat > "$NG/run_dis.sh" <<EONG
CTL="$NG/ctl"
INIT_OVPN="$NG/init-ovpn"
ovpn_paused=0
. "$NG/netgen.sh"
lastnetgen="3 wlan0"
echo "4 none" > "\$CTL/host/net.gen"
handle_net_gen
echo "5 wlan0" > "\$CTL/host/net.gen"
handle_net_gen
EONG
PATH="$NG/bin:$PATH" sh "$NG/run_dis.sh"
chk '[ "$(grep -c "^init-ovpn stop$" "$NG/calls")" = 1 ] && [ "$(grep -c "^init-ovpn restart$" "$NG/calls")" = 0 ]'
# 无 OpenVPN 运行时切网：只清 conntrack，不启停 OpenVPN
: > "$NG/calls"; : > "$NG/ovpn.pid"
cat > "$NG/run2.sh" <<EONG
CTL="$NG/ctl"
INIT_OVPN="$NG/init-ovpn"
ovpn_paused=0
. "$NG/netgen.sh"
lastnetgen=""
echo "4 rmnet_data4" > "\$CTL/host/net.gen"
handle_net_gen
EONG
PATH="$NG/bin:$PATH" sh "$NG/run2.sh"
chk '[ "$(grep -c "^conntrack -F$" "$NG/calls")" = 1 ] && [ "$(grep -c "^init-ovpn" "$NG/calls")" = 0 ]'
# 回退路径（无 INIT_OVPN）：发 SIGHUP 打断等待
( trap 'echo HUP > "'"$NG"'/hup"; exit 0' HUP; i=0; while [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done ) &
hup_pid=$!
echo "$hup_pid" > "$NG/ovpn.pid"
cat > "$NG/run3.sh" <<EONG
CTL="$NG/ctl"
INIT_OVPN="$NG/no-such-init"
ovpn_paused=0
. "$NG/netgen.sh"
lastnetgen="4 rmnet_data4"
echo "5 wlan0" > "\$CTL/host/net.gen"
handle_net_gen
EONG
PATH="$NG/bin:$PATH" sh "$NG/run3.sh"
i=0; while [ ! -f "$NG/hup" ] && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
kill "$hup_pid" 2>/dev/null || true; wait "$hup_pid" 2>/dev/null || true
chk '[ "$(cat "$NG/hup" 2>/dev/null)" = HUP ]'

# 13i. OpenVPN 外层服务器 IP 自动豁免 OpenClash（@localnetwork + 首次/重建清旧 UDP conntrack，绝不上报给手机，停用后自动清理）
OC="$T/oc"; mkdir -p "$OC/bin" "$OC/ctl/guest" "$OC/sys/tun0" "$OC/tun" "$OC/tmp" "$OC/ovpn" "$OC/proc/4242/fd" "$OC/proc/net"
echo 1340 > "$OC/sys/tun0/mtu"; echo "tun0" > "$OC/tun/tun0.name"
printf 'client\nremote 198.51.100.20 1194\nremote 1.vpn.example.com 1194\nremote 192.168.1.1 1194\n' > "$OC/ovpn/a.conf"
ln -s 'socket:[88888]' "$OC/proc/4242/fd/7"
# 203.0.113.30 little-endian hex = 1E7100CB (0xCB=203, 0x00=0, 0x71=113, 0x1E=30)
printf '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n   0: FEE91DAC:CFF7 1E7100CB:E0A8 01 00000000:00000000 00:00000000 00000000     0        0 88888 2 0 0\n' > "$OC/proc/net/udp"
cat > "$OC/bin/ip" <<'EOI'
#!/bin/sh
case "$*" in
  "-4 -o addr show dev tun0") echo "5: tun0    inet 10.58.88.10/24 scope global tun0" ;;
  "-4 route show dev tun0") printf '%s\n' "10.58.88.0/24 proto kernel" "47.94.238.107 via 10.58.88.1" ;;
esac
exit 0
EOI
cat > "$OC/bin/pidof" <<EOP
#!/bin/sh
case "\$1" in
  clash*) exit 0 ;;
  openvpn) [ -f "$OC/ovpn.up" ] && { echo 4242; exit 0; } ;;
esac
exit 1
EOP
cat > "$OC/bin/nft" <<EON
#!/bin/sh
echo "nft \$*" >> "$OC/calls"
case "\$*" in
  "list set inet fw4 localnetwork") exit 0 ;;
  "get element inet fw4 localnetwork "*) [ -f "$OC/nft.rebuilt" ] && exit 1; exit 0 ;;
  "add element inet fw4 localnetwork "*) exit 0 ;;
  "delete element inet fw4 localnetwork "*) exit 0 ;;
esac
exit 0
EON
printf '#!/bin/sh\necho "conntrack $*" >> "%s/calls"\n' "$OC" > "$OC/bin/conntrack"
chmod +x "$OC/bin/"*
# xrouter-up.sh 写入 trusted_ip 到 <dev>.remote，且含 1 秒延迟补报；xrouter-down.sh 清理它
chk 'grep -q "( sleep 1; /usr/libexec/xrouter-vpnstat )" "$ROOT/openwrt/files/etc/openvpn/xrouter-up.sh"'
sed -e "s#/usr/libexec/xrouter-tunmtu#true#g" -e "s#/usr/libexec/xrouter-vpnstat#true#g" -e "s#/var/run/xrouter#$OC/ctl#g" -e "s#sleep 1#true#g" "$ROOT/openwrt/files/etc/openvpn/xrouter-up.sh" > "$OC/up.sh"
sed -e "s#/usr/libexec/xrouter-tunmtu#true#g" -e "s#/usr/libexec/xrouter-vpnstat#true#g" -e "s#/var/run/xrouter#$OC/ctl#g" -e "s#sleep 1#true#g" "$ROOT/openwrt/files/etc/openvpn/xrouter-down.sh" > "$OC/dn.sh"
chmod +x "$OC/up.sh" "$OC/dn.sh"
dev=tun0 trusted_ip=203.0.113.10 XRG_TUN="$OC/tun" sh "$OC/up.sh"
chk '[ "$(cat "$OC/tun/tun0.remote")" = 203.0.113.10 ]'
: > "$OC/ovpn.up"
OC_VS() {
  XRG_CTL="$OC/ctl" XRG_SYSNET="$OC/sys" XRG_TMP="$OC/tmp" XRG_TUN="$OC/tun" \
    XRG_OVPN_DIR="$OC/ovpn" XRG_PROC="$OC/proc" PATH="$OC/bin:$PATH" sh "$LX/xrouter-vpnstat"
}
# 首次同步：3 个来源的服务器 IP（203.0.113.10 / 198.51.100.20 / 203.0.113.30）+ 隧道内公网路由（47.94.238.107）均加入 @localnetwork；
# 域名与私网 IP 过滤掉；服务器 IP 绝不写入 guest/openvpn.routes；仅对 3 个服务器 IP 各清一次 UDP conntrack
OC_VS
for rip in 203.0.113.10 198.51.100.20 203.0.113.30; do
  chk 'grep -qx "nft add element inet fw4 localnetwork { '"$rip"' }" "$OC/calls"'
  chk 'grep -qx "conntrack -D -p udp -d '"$rip"'" "$OC/calls"'
  chk '! grep -qx "'"$rip"'" "$OC/ctl/guest/openvpn.routes"'
done
chk 'grep -qx "nft add element inet fw4 localnetwork { 47.94.238.107 }" "$OC/calls" && ! grep -q "conntrack -D -p udp -d 47.94.238.107" "$OC/calls"'
chk '! grep -q "1.vpn.example.com" "$OC/calls" && ! grep -q "192.168.1.1" "$OC/calls"'
# 稳态再次轮询：零写 nft、零清 conntrack
: > "$OC/calls"; OC_VS
chk '! grep -q "add element\|conntrack" "$OC/calls"'
# 模拟 OpenClash 重启清空 @localnetwork（get element 失败）：自动补回全部 IP 并再清一次外层 UDP conntrack
: > "$OC/calls"; : > "$OC/nft.rebuilt"; OC_VS; rm -f "$OC/nft.rebuilt"
chk 'grep -qx "nft add element inet fw4 localnetwork { 203.0.113.10 }" "$OC/calls" && grep -qx "conntrack -D -p udp -d 203.0.113.10" "$OC/calls"'
# ovpn-dco 对端超时（carrier=0 且 --persist-tun 保留 tun0）：回落 connecting、清空 routes 防 4801 黑洞，但保留服务器 @localnetwork 豁免
echo 0 > "$OC/sys/tun0/carrier"
: > "$OC/calls"; OC_VS
chk '[ "$(cat "$OC/ctl/guest/openvpn.status")" = connecting ] && [ ! -s "$OC/ctl/guest/openvpn.routes" ]'
chk '! grep -q "nft delete element inet fw4 localnetwork { 203.0.113.10 }" "$OC/calls"'
# 重连成功（carrier=1）：恢复 up 与 routes；并发 5 路执行 xrouter-vpnstat 零 stderr 竞态且路由完整
echo 1 > "$OC/sys/tun0/carrier"
: > "$OC/err.log"
OC_VS 2>>"$OC/err.log" & p1=$!
OC_VS 2>>"$OC/err.log" & p2=$!
OC_VS 2>>"$OC/err.log" & p3=$!
OC_VS 2>>"$OC/err.log" & p4=$!
OC_VS 2>>"$OC/err.log" & p5=$!
wait "$p1" "$p2" "$p3" "$p4" "$p5"
chk '[ ! -s "$OC/err.log" ] && [ "$(cat "$OC/ctl/guest/openvpn.status")" = up ] && grep -qx "10.58.88.0/24" "$OC/ctl/guest/openvpn.routes"'
# OpenVPN 全部停止：down 删 .remote，且 @localnetwork 中的服务器 IP 被清掉
dev=tun0 XRG_TUN="$OC/tun" sh "$OC/dn.sh"
chk '[ ! -e "$OC/tun/tun0.remote" ]'
rm -rf "$OC/sys/tun0" "$OC/ovpn.up"
: > "$OC/calls"; OC_VS
chk 'grep -qx "nft delete element inet fw4 localnetwork { 203.0.113.10 }" "$OC/calls" && grep -qx "nft delete element inet fw4 localnetwork { 203.0.113.30 }" "$OC/calls"'
chk 'grep -qx "net.core.rmem_max=2097152" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf" && grep -qx "net.core.wmem_max=2097152" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf"'
chk 'grep -qx "net.ipv4.tcp_rmem=4096 131072 4194304" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf" && grep -qx "net.ipv4.tcp_wmem=4096 65536 4194304" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf" && grep -qx "net.ipv4.tcp_mtu_probing=1" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf"'
chk 'grep -qx "net.netfilter.nf_conntrack_tcp_be_liberal=1" "$ROOT/openwrt/files/etc/sysctl.d/12-xrouter.conf"'
chk 'grep -q "nf_conntrack_tcp_be_liberal" "$ROOT/openwrt/files/etc/init.d/xrouter-tune" && grep -q "nf_conntrack_tcp_be_liberal" "$VPN_INIT"'
chk 'grep -qx "sndbuf 2097152" "$WL/ovpn/xr_home.conf" && grep -qx "rcvbuf 2097152" "$WL/ovpn/xr_home.conf" && grep -qx "txqueuelen 1000" "$WL/ovpn/xr_home.conf" && grep -qx "connect-retry 2 15" "$WL/ovpn/xr_home.conf"'
# 用户 .ovpn 自带 connect-retry 时不得覆盖
printf 'client\nremote 198.51.100.99 1194\nconnect-retry 5 30\n' > "$WL/ctl/host/vpn/home.ovpn"
echo "enable 505" > "$WL/ctl/host/openvpn.cmd"
"$WL/libexec/xrouter-vpnsync" apply
chk '! grep -qx "connect-retry 2 15" "$WL/ovpn/xr_home.conf"'

# 13j. 客侧本地退让网段同步（handle_local_routes）：以 metric 50 指向 eth0 网关压过 OpenVPN metric 200，切换后自动撤销；xrouter-diag 不误脱敏 metric 50 主机路由
LR="$T/lr"; mkdir -p "$LR/bin" "$LR/ctl/host"
printf '#!/bin/sh\necho "ip $*" >> "%s/ip.calls"\n' "$LR" > "$LR/bin/ip"
cat > "$LR/bin/uci" <<'EOL'
#!/bin/sh
[ "$1" = -q ] && shift
case "$2" in
  network.lan.gateway) echo "172.29.233.1" ;;
  network.lan.ip6gw) echo "fd7a:7872:e9::1" ;;
esac
exit 0
EOL
chmod +x "$LR/bin/"*
sed -n '/# local-routes-begin/,/# local-routes-end/p' "$VPN_INIT" > "$LR/localrt.sh"
cat > "$LR/run.sh" <<EOLR
CTL="$LR/ctl"
lastlocalrt=""
. "$LR/localrt.sh"
printf '192.168.50.0/24\n2001:db8:50::/64\n' > "\$CTL/host/local.routes"
handle_local_routes
handle_local_routes
printf '192.168.31.0/24\n' > "\$CTL/host/local.routes"
handle_local_routes
: > "\$CTL/host/local.routes"
handle_local_routes
EOLR
PATH="$LR/bin:$PATH" sh "$LR/run.sh"
chk 'grep -qx "ip -4 route replace 192.168.50.0/24 via 172.29.233.1 dev eth0 metric 50" "$LR/ip.calls"'
chk 'grep -qx "ip -6 route replace 2001:db8:50::/64 via fd7a:7872:e9::1 dev eth0 metric 50" "$LR/ip.calls"'
chk '[ "$(grep -c "replace 192.168.50.0/24" "$LR/ip.calls")" = 1 ]'
chk 'grep -qx "ip -4 route del 192.168.50.0/24 dev eth0 metric 50" "$LR/ip.calls" && grep -qx "ip -6 route del 2001:db8:50::/64 dev eth0 metric 50" "$LR/ip.calls"'
chk 'grep -qx "ip -4 route replace 192.168.31.0/24 via 172.29.233.1 dev eth0 metric 50" "$LR/ip.calls" && grep -qx "ip -4 route del 192.168.31.0/24 dev eth0 metric 50" "$LR/ip.calls"'
# xrouter-diag 不误脱敏 metric 50 的本地主机直连路由，仍脱敏真实 VPN 服务器主机路由
cat > "$T/diagbin/uci" <<'EODU'
#!/bin/sh
[ "$1" = -q ] && shift
[ "$2" = network.lan.gateway ] && echo "172.29.233.1"
exit 0
EODU
cat > "$T/diagbin/ip" <<'EODI'
#!/bin/sh
case "$*" in
  "-4 route"|"-4 route show")
    printf '%s\n' \
      "default via 172.29.233.1 dev eth0 proto static" \
      "192.168.50.21 via 172.29.233.1 dev eth0 metric 50" \
      "203.0.113.88 via 172.29.233.1 dev eth0"
    ;;
esac
exit 0
EODI
chmod +x "$T/diagbin/uci" "$T/diagbin/ip"
PATH="$T/diagbin:$PATH" sh "$LX/xrouter-diag" > "$T/diag3.out" 2>&1
chk 'grep -q "192.168.50.21 via 172.29.233.1 dev eth0 metric 50" "$T/diag3.out" && ! grep -q "203.0.113.88" "$T/diag3.out"'

# 14. xrouter-net 清除 firewall.lan.masq/masq6、生成单臂 NAT 与孤儿 TCP RST + 未路由私网/CGNAT/ULA 快速拒绝规则（xrouter-priv-guard.nft）
XN="$T/xn"; mkdir -p "$XN/bin" "$XN/nft.d"
printf 'console=ttyS0 xr.ip=172.29.233.254/24 xr.gw=172.29.233.1 xr.dns=223.5.5.5 xr.ip6=fd7a:7872:e9::254/64 xr.gw6=fd7a:7872:e9::1\n' > "$XN/cmdline"
printf '#!/bin/sh\necho "uci $*" >> "%s/uci.calls"\nexit 0\n' "$XN" > "$XN/bin/uci"
printf '#!/bin/sh\nexit 0\n' > "$XN/bin/resize2fs"
chmod +x "$XN/bin/uci" "$XN/bin/resize2fs"
sed -e "s#/proc/cmdline#$XN/cmdline#g" "$ROOT/openwrt/files/etc/init.d/xrouter-net" > "$XN/xrouter-net.sh"
(
  PATH="$XN/bin:$PATH"
  XRG_NFT_DIR="$XN/nft.d"
  . "$XN/xrouter-net.sh"
  start
)
chk 'grep -qx "uci -q delete firewall.lan.masq" "$XN/uci.calls" && grep -qx "uci -q delete firewall.lan.masq6" "$XN/uci.calls"'
chk '[ -s "$XN/nft.d/xrouter-onelink.nft" ] && [ -s "$XN/nft.d/xrouter-priv-guard.nft" ]'
chk 'grep -q "chain xrouter_priv_guard {" "$XN/nft.d/xrouter-priv-guard.nft"'
chk 'grep -q "iifname { \"eth0\", \"eth1\" } ct state new meta l4proto tcp tcp flags & (syn | rst) == 0 reject with tcp reset" "$XN/nft.d/xrouter-priv-guard.nft"'
chk 'grep -q "iifname \"eth0\" oifname \"eth0\" ip daddr != 172.29.233.0/24 ip daddr { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16 } meta l4proto tcp reject with tcp reset" "$XN/nft.d/xrouter-priv-guard.nft"'
chk 'grep -q "iifname \"eth0\" oifname \"eth0\" ip6 daddr != fd7a:7872:e9::/64 ip6 daddr fc00::/7 meta l4proto tcp reject with tcp reset" "$XN/nft.d/xrouter-priv-guard.nft"'

if [ "$fail" = 0 ]; then echo "test-guest OK"; else echo "test-guest FAILED"; exit 1; fi
