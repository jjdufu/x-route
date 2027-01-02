//! 客机 `OpenVPN` 推送的路由：读取、校验（格式、主机位、与现有网段冲突、最多 64 条）并在手机侧经 `xr0` 安装或撤销。

use std::collections::BTreeSet;
use std::fs;
use std::iter;

use crate::cidr;
use crate::cidr::norm_route;
use crate::env::{XR_IF, XR_NET6};
use crate::log;
use crate::log::dlog;
use crate::net::common::NetCtx;
use crate::sys::fsx;

#[cfg(test)]
mod tests;

/// 客机上报 `OpenVPN` 路由的文件 `run/guest/guest/openvpn.routes`。
#[must_use]
pub fn guest_routes_file(ctx: &NetCtx<'_>) -> std::path::PathBuf {
    ctx.env.run_dir().join("guest/guest/openvpn.routes")
}

/// 路由文件缺失时的退路：从 `vm-ctl.log` 中取最后一次 `XR_VPN_ROUTES` 之后的内容。
#[must_use]
pub(crate) fn scrape_ctl_routes(ctx: &NetCtx<'_>) -> String {
    let Ok(content) = fs::read_to_string(ctx.env.ctl_log()) else {
        return String::new();
    };
    let mut last = String::new();
    for line in content.lines() {
        if let Some((_, rhs)) = line.split_once("XR_VPN_ROUTES") {
            rhs.trim().clone_into(&mut last);
        }
    }
    last
}

/// 客机推送的原始路由列表（按逗号或空白拆分），来源见 [`guest_routes_file`] 与 [`scrape_ctl_routes`]。
pub(crate) fn routes_source(ctx: &NetCtx<'_>) -> Vec<String> {
    let gf = guest_routes_file(ctx);
    let raw = if gf.is_file() {
        fs::read_to_string(&gf).unwrap_or_default()
    } else {
        scrape_ctl_routes(ctx)
    };
    raw.split(|ch: char| ch == ',' || ch.is_whitespace())
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .collect()
}

/// 路由等价于默认路由（含 `0/1`+`128/1` 这类拆分写法）时返回 true；这些路由不在手机侧安装。
#[must_use]
pub fn is_default_route(route: &str) -> bool {
    matches!(
        route,
        "default" | "0.0.0.0/0" | "0.0.0.0/1" | "128.0.0.0/1" | "::/0" | "::/1" | "8000::/1"
    )
}

/// 路由含 `:`（即 `IPv6`）时返回 true。
#[must_use]
pub(crate) fn is_ip6_cidr(route: &str) -> bool {
    route.contains(':')
}

/// 接口属于 Wi-Fi Direct（`p2p*`）或 Wi-Fi Aware / NAN（`aware*`、`wifi-aware*`、`wifi_aware*`、`nan*`）对等直连网卡时返回 true，不作为热点接管或管理开放对象。
#[must_use]
pub(crate) fn is_p2p_iface(name: &str) -> bool {
    name.starts_with("p2p")
        || name.starts_with("aware")
        || name.starts_with("wifi-aware")
        || name.starts_with("wifi_aware")
        || name.starts_with("nan")
}

/// 路由首词属于非单播直连前缀（默认、不可达、组播等）时返回 true。
fn is_non_unicast_route_head(head: &str) -> bool {
    matches!(
        head,
        "default"
            | "unreachable"
            | "prohibit"
            | "blackhole"
            | "throw"
            | "local"
            | "broadcast"
            | "anycast"
            | "multicast"
            | "ff00::/8"
    )
}

/// 从 `local_network` 路由表输出中收集排除 `xr0` 与 `lo` 后的（设备名, 目的前缀）集合。
fn collect_local_table_routes(stdout: &str, routes: &mut BTreeSet<(String, String)>) {
    for line in stdout.lines() {
        let mut tokens = line.split_whitespace();
        let Some(first) = tokens.next() else {
            continue;
        };
        let head = if first == "unicast" {
            let Some(real_dst) = tokens.next() else {
                continue;
            };
            real_dst
        } else {
            first
        };
        if is_non_unicast_route_head(head) {
            continue;
        }
        let mut prev = head;
        for tok in tokens {
            if prev == "dev" && tok != XR_IF && tok != "lo" {
                routes.extend(iter::once((tok.to_owned(), head.to_owned())));
            }
            prev = tok;
        }
    }
}

/// 扫描 `IPv4` 与 `IPv6` 的 `local_network` 表，返回有序去重的（设备名, 目的前缀）集合（排除 `xr0`、`lo` 与非单播项）。
fn local_net_routes(ctx: &NetCtx<'_>) -> BTreeSet<(String, String)> {
    let mut routes = BTreeSet::new();
    let out4 = ctx.ip(&["route", "show", "table", "local_network"]);
    collect_local_table_routes(&out4.stdout, &mut routes);
    let out6 = ctx.ip6(&["route", "show", "table", "local_network"]);
    collect_local_table_routes(&out6.stdout, &mut routes);
    routes
}

/// `local_network` 表（`IPv4` 与 `IPv6`）中出现的本地直连设备列表（含热点、USB 共享与 `p2p*`/`aware*`），排除 `xr0` 与 `lo`。
#[must_use]
pub(crate) fn local_net_ifaces(ctx: &NetCtx<'_>) -> Vec<String> {
    let devs: BTreeSet<String> = local_net_routes(ctx)
        .into_iter()
        .map(|(dev, _)| dev)
        .collect();
    devs.into_iter().collect()
}

/// 本地直连网络（`local_network` 表中非 `xr0`/`lo` 的路由目的前缀与接口地址）的确定性指纹，不含 `IPv6` 生存期倒计时字段。
#[must_use]
pub(crate) fn local_net_fingerprint(ctx: &NetCtx<'_>) -> String {
    let routes = local_net_routes(ctx);
    if routes.is_empty() {
        return "none".to_owned();
    }
    let mut devs = BTreeSet::new();
    let mut items = Vec::with_capacity(routes.len());
    for (dev, dst) in routes {
        devs.extend(iter::once(dev.clone()));
        items.push(format!("rt:{dev}:{dst}"));
    }
    for dev in devs {
        let mut addrs = iface_addrs(ctx, &dev);
        addrs.sort();
        addrs.dedup();
        for addr in addrs {
            items.push(format!("ad:{dev}:{addr}"));
        }
    }
    cksum_crc_like(items.join("\n").as_bytes())
}

/// 共享网络（热点、USB 共享等）接口列表：`local_network` 表中的设备，排除 `xr0`、`lo` 与 `p2p*`/`aware*`。
#[must_use]
pub(crate) fn tether_ifaces(ctx: &NetCtx<'_>) -> Vec<String> {
    local_net_ifaces(ctx)
        .into_iter()
        .filter(|dev| !is_p2p_iface(dev))
        .collect()
}

/// `VPN` 路由被拒绝的原因。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RejectKind {
    /// 与当前上游或共享接口网段重叠：本地直连优先（随网络切换自动恢复）。
    Local,
    /// 与 `XRouter` 保留网段（`xr0` 的 /24、回环、链路本地、`XR_NET6`、热点网关）重叠。
    Reserved,
    /// 无法解析。
    Format,
    /// 主机位不为 0。
    HostBits,
    /// 超出 64 条上限。
    Limit,
}

impl RejectKind {
    /// 落盘与状态输出用的短名。
    #[must_use]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Reserved => "reserved",
            Self::Format => "format",
            Self::HostBits => "hostbits",
            Self::Limit => "limit",
        }
    }

    /// 由短名解析；未知名字返回 `None`。
    #[must_use]
    pub(crate) fn parse(text: &str) -> Option<Self> {
        match text {
            "local" => Some(Self::Local),
            "reserved" => Some(Self::Reserved),
            "format" => Some(Self::Format),
            "hostbits" => Some(Self::HostBits),
            "limit" => Some(Self::Limit),
            _ => None,
        }
    }
}

/// 一条被拒绝的路由。
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Rejected {
    /// 规范化后的路由（无法解析时为原文）。
    pub(crate) route: String,
    /// 原因。
    pub(crate) kind: RejectKind,
    /// 与之重叠的网段（`Local`/`Reserved` 时有值，其余为空串）。
    pub(crate) with: String,
}

/// 路由检查结果。
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub(crate) struct RouteCheck {
    /// 可下发的路由（有序去重）。
    pub(crate) valid: Vec<String>,
    /// 被拒绝的路由（按客机上报顺序，按 route 去重）。
    pub(crate) rejected: Vec<Rejected>,
}

/// 不能下发的网段，分三类。
#[derive(Debug, Default)]
struct BusyNets {
    /// `XRouter` 保留网段：永远不会放行。
    reserved: Vec<String>,
    /// 当前上游接口的网段：同时用于同步给客机做 `eth0` 优先退让。
    upstream: Vec<String>,
    /// 当前上游与共享接口的本地网段：随网络切换变化。
    local: Vec<String>,
}

/// 单条路由的判定结果。
enum Verdict {
    /// 默认路由：静默跳过。
    Skip,
    /// 可以下发（规范写法）。
    Valid(String),
    /// 被拒绝。
    Reject(Rejected),
}

/// 构造一条拒绝记录。
fn reject(route: &str, kind: RejectKind, with: &str) -> Verdict {
    Verdict::Reject(Rejected {
        route: route.to_owned(),
        kind,
        with: with.to_owned(),
    })
}

/// 在网段列表中找第一个与 `route` 重叠的项。
fn first_overlap<'list>(route: &str, nets: &'list [String]) -> Option<&'list String> {
    nets.iter()
        .find(|used| !used.is_empty() && cidr::overlap(route, used))
}

/// 单条路由判定：默认路由跳过；依次检查格式、主机位、保留网段、本地网段。
fn classify(raw: &str, busy: &BusyNets) -> Verdict {
    if is_default_route(raw) {
        return Verdict::Skip;
    }
    let Some(nc) = norm_route(raw) else {
        return reject(raw, RejectKind::Format, "");
    };
    if is_default_route(&nc) {
        return Verdict::Skip;
    }
    if !cidr::is_aligned(&nc) {
        return reject(&nc, RejectKind::HostBits, "");
    }
    if let Some(conflict) = first_overlap(&nc, &busy.reserved) {
        return reject(&nc, RejectKind::Reserved, conflict);
    }
    if let Some(conflict) = first_overlap(&nc, &busy.local) {
        return reject(&nc, RejectKind::Local, conflict);
    }
    Verdict::Valid(nc)
}

/// 接口上的 `IPv4` 与 `IPv6` 地址（`ip -o addr show` 第 4 列）。
fn iface_addrs(ctx: &NetCtx<'_>, iface: &str) -> Vec<String> {
    let mut addrs = Vec::new();
    for family in ["-4", "-6"] {
        let out = ctx.ip(&[family, "-o", "addr", "show", "dev", iface]);
        addrs.extend(
            out.stdout
                .lines()
                .filter_map(|line| line.split_whitespace().nth(3))
                .map(str::to_owned),
        );
    }
    addrs
}

/// 收集保留网段与本地网段；`up_override` 指定时直接用作当前上游，否则从 `run/net.up_if` 读取。
fn busy_nets(ctx: &NetCtx<'_>, up_override: Option<&str>) -> BusyNets {
    let mut busy = BusyNets {
        reserved: vec![
            format!("{}.0/24", ctx.cfg.net_prefix()),
            "127.0.0.0/8".to_owned(),
            "169.254.0.0/16".to_owned(),
            format!("{XR_NET6}::/64"),
        ],
        upstream: Vec::new(),
        local: Vec::new(),
    };
    if let Ok(hs_gw) = fs::read_to_string(ctx.env.run_dir().join("net.hs_gw")) {
        busy.reserved
            .extend(hs_gw.split_whitespace().map(str::to_owned));
    }
    let up_file = fs::read_to_string(ctx.env.run_dir().join("net.up_if")).unwrap_or_default();
    let up = up_override.unwrap_or_else(|| up_file.trim()).trim();
    let locals = local_net_ifaces(ctx);
    if !up.is_empty() {
        let up_addrs = iface_addrs(ctx, up);
        busy.local.extend(up_addrs.iter().cloned());
        busy.upstream = up_addrs;
    }
    for iface in locals {
        if iface != up {
            busy.local.extend(iface_addrs(ctx, &iface));
        }
    }
    busy
}

/// 按规范写法去重（无法解析的按原文），保留首次出现的顺序。
fn dedup_routes(raw_list: Vec<String>) -> Vec<String> {
    let mut seen = BTreeSet::new();
    raw_list
        .into_iter()
        .filter(|raw| seen.insert(norm_route(raw).unwrap_or_else(|| raw.clone())))
        .collect()
}

/// 可下发路由的上限。
const ROUTE_LIMIT: usize = 64;

/// 把 `IPv4`/`IPv6` 地址前缀清零主机位，返回规范网络号 `网络/前缀`；链路本地 `IPv6` 或无法解析时返回 `None`。
fn aligned_network(raw: &str) -> Option<String> {
    let norm = norm_route(raw)?;
    if is_ip6_cidr(&norm) {
        if cidr::v6_is_ll(&norm) {
            return None;
        }
        let (addr, plen_s) = norm.split_once('/')?;
        let plen = plen_s.parse::<u8>().ok()?;
        let expanded = cidr::ip6_expand(addr)?;
        let masked = cidr::ip6_mask(&expanded, plen)?;
        let formatted = cidr::ip6_format(&masked)?;
        Some(format!("{formatted}/{plen}"))
    } else {
        cidr::network(&norm)
    }
}

/// 返回已重叠的两条路由中前缀更长（范围更窄）者的网络号。
fn narrower_network(route: &str, with: &str) -> Option<String> {
    let route_net = aligned_network(route)?;
    let with_net = aligned_network(with)?;
    let route_plen = route_net.split_once('/')?.1.parse::<u8>().ok()?;
    let with_plen = with_net.split_once('/')?.1.parse::<u8>().ok()?;
    if route_plen >= with_plen {
        Some(route_net)
    } else {
        Some(with_net)
    }
}

/// 从被本地退让的 `VPN` 路由中筛出与当前上游接口重叠的网段（有序去重），供客机优先直出 `eth0`。
fn upstream_bypass_routes(rejected: &[Rejected], up_addrs: &[String]) -> Vec<String> {
    let mut nets = BTreeSet::new();
    for item in rejected {
        if item.kind != RejectKind::Local {
            continue;
        }
        if let Some(up_addr) = first_overlap(&item.route, up_addrs)
            && let Some(net) = narrower_network(&item.route, up_addr)
        {
            nets.extend(iter::once(net));
        }
    }
    nets.into_iter().collect()
}

/// 把客机需优先直出 `eth0` 的上游本地退让网段写入 `run/guest/host/local.routes`（仅在目录存在且内容变化时写入）。
fn sync_guest_local_routes(ctx: &NetCtx<'_>, routes: &[String]) {
    let host_dir = ctx.env.run_dir().join("guest/host");
    if !host_dir.is_dir() {
        return;
    }
    let body = if routes.is_empty() {
        String::new()
    } else {
        format!("{}\n", routes.join("\n"))
    };
    let path = host_dir.join("local.routes");
    if fsx::write_if_changed_logged(ctx.env, &path, &body) {
        dlog(
            ctx.env,
            ctx.cfg,
            "vpn",
            &format!("已同步客机本地退让网段：[{}]", routes.join(" ")),
        );
    }
}

/// 按指定上游（`None` 时读 `run/net.up_if`）检查客机推送的路由，并返回与上游重叠的本地退让网段。
fn routes_check_with_up(ctx: &NetCtx<'_>, up_override: Option<&str>) -> (RouteCheck, Vec<String>) {
    let busy = busy_nets(ctx, up_override);
    let mut check = RouteCheck::default();
    let mut valid_set = BTreeSet::new();
    let mut pending = dedup_routes(routes_source(ctx)).into_iter();
    for raw in pending.by_ref() {
        match classify(&raw, &busy) {
            Verdict::Skip => {}
            Verdict::Reject(rejected) => check.rejected.push(rejected),
            Verdict::Valid(nc) if valid_set.len() >= ROUTE_LIMIT => {
                check.rejected.push(Rejected {
                    route: nc,
                    kind: RejectKind::Limit,
                    with: String::new(),
                });
                break;
            }
            Verdict::Valid(nc) => valid_set.extend(iter::once(nc)),
        }
    }
    check.rejected.extend(
        pending
            .filter(|raw| !is_default_route(raw))
            .map(|raw| Rejected {
                route: norm_route(&raw).unwrap_or(raw),
                kind: RejectKind::Limit,
                with: String::new(),
            }),
    );
    check.valid = valid_set.into_iter().collect();
    let bypass = upstream_bypass_routes(&check.rejected, &busy.upstream);
    (check, bypass)
}

/// 检查客机推送的路由：先按规范写法去重，再逐条判定；可下发的超过 64 条时，第 65 条起都记为 `Limit`。
#[must_use]
pub(crate) fn routes_check(ctx: &NetCtx<'_>) -> RouteCheck {
    routes_check_with_up(ctx, None).0
}

/// 筛出可以安装的 `VPN` 路由（即 `routes_check` 的 `valid`）：规范化、去重、跳过默认路由，拒绝格式错误、主机位非 0、与现有网段重叠的项，最多 64 条。
#[must_use]
pub fn routes_valid(ctx: &NetCtx<'_>) -> Vec<String> {
    routes_check(ctx).valid
}

/// 拒绝原因文件 `run/routes.rejected`。
fn rejected_file(ctx: &NetCtx<'_>) -> std::path::PathBuf {
    ctx.env.run_dir().join("routes.rejected")
}

/// 拒绝记录落盘内容：每行 `route\tkind\twith`，按 route 排序；没有记录时为空串。
fn rejected_body(rejected: &[Rejected]) -> String {
    let mut lines: Vec<String> = rejected
        .iter()
        .map(|item| format!("{}\t{}\t{}\n", item.route, item.kind.as_str(), item.with))
        .collect();
    lines.sort();
    lines.concat()
}

/// 解析 `run/routes.rejected` 的内容；无法识别的行跳过。
#[must_use]
pub(crate) fn parse_rejected(text: &str) -> Vec<Rejected> {
    text.lines()
        .filter_map(|line| {
            let mut fields = line.split('\t');
            let route = fields.next().filter(|route| !route.is_empty())?;
            let kind = RejectKind::parse(fields.next()?)?;
            Some(Rejected {
                route: route.to_owned(),
                kind,
                with: fields.next().unwrap_or_default().to_owned(),
            })
        })
        .collect()
}

/// 新出现的一条拒绝记录写一行日志：本地直连写 INFO，其余写 ERROR（超限只由调用方写一次）。
fn log_new_reject(ctx: &NetCtx<'_>, item: &Rejected) {
    let route = &item.route;
    let with = &item.with;
    match item.kind {
        RejectKind::Local => log::info(
            ctx.env,
            "vpn",
            &format!(
                "VPN 路由 {route} 与当前网络 {with} 同网段，本地直连优先，暂不经 VPN（切换网络后自动恢复）"
            ),
        ),
        RejectKind::Reserved => log::err(ctx.env, "vpn", &format!("{route} 与 {with} 重叠")),
        RejectKind::Format => log::err(ctx.env, "vpn", &format!("格式错误 {route}")),
        RejectKind::HostBits => log::err(ctx.env, "vpn", &format!("主机位不为 0：{route}")),
        RejectKind::Limit => {}
    }
}

/// 写 `run/routes.rejected`（内容不变不写）；内容变化时只为新出现的条目写日志，本地直连条目消失时写"已恢复经 VPN"。
fn sync_rejected(ctx: &NetCtx<'_>, rejected: &[Rejected]) {
    let path = rejected_file(ctx);
    let old = parse_rejected(&fs::read_to_string(&path).unwrap_or_default());
    if !fsx::write_if_changed_logged(ctx.env, &path, &rejected_body(rejected)) {
        return;
    }
    let is_new = |item: &&Rejected| {
        !old.iter()
            .any(|prev| prev.route == item.route && prev.kind == item.kind)
    };
    let fresh: Vec<&Rejected> = rejected.iter().filter(is_new).collect();
    for item in &fresh {
        log_new_reject(ctx, item);
    }
    if fresh.iter().any(|item| item.kind == RejectKind::Limit) {
        log::err(ctx.env, "vpn", "超过 64 条，其余忽略");
    }
    for prev in old.iter().filter(|prev| prev.kind == RejectKind::Local) {
        if !rejected
            .iter()
            .any(|item| item.route == prev.route && item.kind == RejectKind::Local)
        {
            log::info(
                ctx.env,
                "vpn",
                &format!("VPN 路由 {} 已恢复经 VPN", prev.route),
            );
        }
    }
}

/// 路由下一跳：`IPv6` 为客机的 `<ULA 前缀>::254`，`IPv4` 为 `<内网前缀>.254`。
fn route_via(ctx: &NetCtx<'_>, cidr: &str) -> String {
    if is_ip6_cidr(cidr) {
        format!("{XR_NET6}::254")
    } else {
        format!("{}.254", ctx.cfg.net_prefix())
    }
}

/// 按 `cidr` 的地址族执行 `ip` 或 `ip -6`。
fn ipx(ctx: &NetCtx<'_>, cidr: &str, args: &[&str]) -> crate::sys::exec::Output {
    if is_ip6_cidr(cidr) {
        ctx.ip6(args)
    } else {
        ctx.ip(args)
    }
}

/// 与 [`ipx`] 相同（按 `cidr` 的地址族执行 `ip` 或 `ip -6`），只关心成败：失败时计数，不返回结果。
fn ipx_run(ctx: &NetCtx<'_>, cidr: &str, args: &[&str]) {
    crate::sys::exec::note_exec_result(&ipx(ctx, cidr, args));
}

/// 安装一条 `VPN` 路由：`ndc` 模式下经 `ndc network route add`，否则写入 97 号表；再加一条优先级 4801 的"去往该网段查本地网络表"规则。
pub(crate) fn route_add(ctx: &NetCtx<'_>, cidr: &str) {
    let via = route_via(ctx, cidr);
    let mode = fs::read_to_string(ctx.env.run_dir().join("net.mode")).unwrap_or_default();
    if mode.trim() == "ndc" {
        ctx.ndc_run(&["network", "route", "add", "local", XR_IF, cidr, &via]);
    } else {
        ipx_run(
            ctx,
            cidr,
            &[
                "route", "replace", cidr, "via", &via, "dev", XR_IF, "table", "97",
            ],
        );
    }
    ipx_run(ctx, cidr, &["rule", "del", "pref", "4801", "to", cidr]);
    let tbl = ctx.lnt();
    ipx_run(
        ctx,
        cidr,
        &["rule", "add", "pref", "4801", "to", cidr, "lookup", tbl],
    );
}

/// 撤销一条 `VPN` 路由（`ndc` 与 97 号表两处都删）及其 4801 规则。
pub(crate) fn route_del(ctx: &NetCtx<'_>, cidr: &str) {
    let via = route_via(ctx, cidr);
    ctx.ndc_run(&["network", "route", "remove", "local", XR_IF, cidr, &via]);
    ipx_run(ctx, cidr, &["route", "del", cidr, "table", "97"]);
    ipx_run(ctx, cidr, &["rule", "del", "pref", "4801", "to", cidr]);
}

/// 字节序列的简单指纹（31 进制累乘 + 长度），用于判断路由文件是否变化。
#[must_use]
pub(crate) fn cksum_crc_like(bytes: &[u8]) -> String {
    // Simple deterministic fingerprint matching cksum presence/absence semantics for net_watch
    let mut crc: u32 = 0;
    for &byte in bytes {
        crc = crc.wrapping_mul(31).wrapping_add(u32::from(byte));
    }
    format!("{crc} {}", bytes.len())
}

/// 路由文件的指纹；文件不存在时为 `none`。
#[must_use]
pub(crate) fn routes_file_cksum(ctx: &NetCtx<'_>) -> String {
    fs::read(guest_routes_file(ctx))
        .map_or_else(|_| "none".to_owned(), |bytes| cksum_crc_like(&bytes))
}

/// 让已安装路由与 [`routes_check`] 的结果一致：删多余、补缺失，同步客机上游本地退让网段，写 `run/routes.active`、`run/routes.rejected` 与 `run/vpn.cksum`；变化时写日志。
pub(crate) fn routes_sync(ctx: &NetCtx<'_>, up_override: Option<&str>) {
    let (check, bypass) = routes_check_with_up(ctx, up_override);
    sync_rejected(ctx, &check.rejected);
    sync_guest_local_routes(ctx, &bypass);
    let want = check.valid;
    let active_path = ctx.env.run_dir().join("routes.active");
    let have: Vec<String> = fs::read_to_string(&active_path)
        .unwrap_or_default()
        .lines()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .collect();

    if want != have {
        dlog(
            ctx.env,
            ctx.cfg,
            "vpn",
            &format!(
                "OpenVPN 路由变化：[{}] -> [{}]",
                have.join(" "),
                want.join(" ")
            ),
        );
    }
    for route in &have {
        if !want.contains(route) {
            route_del(ctx, route);
        }
    }
    for w in &want {
        if !have.contains(w) {
            route_add(ctx, w);
        }
    }
    let body = if want.is_empty() {
        String::new()
    } else {
        format!("{}\n", want.join("\n"))
    };
    let wrote_active = fsx::write_if_changed_logged(ctx.env, &active_path, &body);
    let cksum_path = ctx.env.run_dir().join("vpn.cksum");
    let wrote_cksum = fsx::write_if_changed_logged(
        ctx.env,
        &cksum_path,
        &format!("{}\n", routes_file_cksum(ctx)),
    );
    if wrote_active || wrote_cksum {
        dlog(ctx.env, ctx.cfg, "vpn", "已更新 routes.active / vpn.cksum");
    }
}

/// `iproute2` 输出中主机路由（`IPv4` 的 `/32`、`IPv6` 的 `/128`）会省略掩码，返回对应的展示形式。
fn display_dst(cidr: &str) -> &str {
    if is_ip6_cidr(cidr) {
        cidr.strip_suffix("/128").unwrap_or(cidr)
    } else {
        cidr.strip_suffix("/32").unwrap_or(cidr)
    }
}

/// 路由表输出中是否存在经 `xr0` 下一跳指向 `cidr` 的条目（兼容主机路由省略 `/32` 或 `/128`）。
fn route_in_table(table_out: &str, cidr: &str) -> bool {
    let disp = display_dst(cidr);
    table_out.lines().any(|line| {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        let has_dst = tokens
            .first()
            .copied()
            .is_some_and(|dst| dst == cidr || dst == disp);
        let has_via = tokens.get(1).copied() == Some("via");
        let has_dev = tokens
            .windows(2)
            .any(|pair| matches!(*pair, ["dev", dev] if dev == XR_IF));
        has_dst && has_via && has_dev
    })
}

/// 路由表名等价判断：`ip rule` 可能以 `local_network` 或数字 `97` 展示本地网络表。
fn table_matches(seen: &str, want: &str) -> bool {
    seen == want
        || (seen == "local_network" && want == "97")
        || (seen == "97" && want == "local_network")
}

/// `ip rule` 输出中是否存在优先级 `4801`、目的为 `cidr` 且查询 `tbl` 的策略规则（兼容主机路由与 `local_network`/`97` 别名）。
fn rule4801_present(rules_out: &str, cidr: &str, tbl: &str) -> bool {
    let disp = display_dst(cidr);
    rules_out.lines().any(|line| {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        if tokens.first().copied() != Some("4801:") {
            return false;
        }
        let has_to = tokens
            .windows(2)
            .any(|pair| matches!(*pair, ["to", dst] if dst == cidr || dst == disp));
        let has_tbl = tokens
            .windows(2)
            .any(|pair| matches!(*pair, ["lookup", seen] if table_matches(seen, tbl)));
        has_to && has_tbl
    })
}

/// 读取 `run/routes.active` 中的非空路由行。
fn read_active_routes(ctx: &NetCtx<'_>) -> Vec<String> {
    fs::read_to_string(ctx.env.run_dir().join("routes.active"))
        .unwrap_or_default()
        .lines()
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
        .collect()
}

/// 持网络锁补回仍处于 `run/routes.active` 中的缺失路由与 `4801` 规则。
fn repair_missing_routes(
    ctx: &NetCtx<'_>,
    tbl: &str,
    missing_route: &[String],
    missing_rule: &[String],
) {
    let _lock = crate::net::net_lock(ctx.env);
    let still_active: BTreeSet<String> = read_active_routes(ctx).into_iter().collect();
    let mut fixed_routes = Vec::new();
    let mut fixed_rules = Vec::new();
    for cidr in missing_route {
        if still_active.contains(cidr) {
            route_add(ctx, cidr);
            fixed_routes.push(cidr.as_str());
        }
    }
    for cidr in missing_rule {
        if still_active.contains(cidr) {
            ipx_run(
                ctx,
                cidr,
                &["rule", "add", "pref", "4801", "to", cidr, "lookup", tbl],
            );
            fixed_rules.push(cidr.as_str());
        }
    }
    if !fixed_routes.is_empty() || !fixed_rules.is_empty() {
        dlog(
            ctx.env,
            ctx.cfg,
            "vpn",
            &format!(
                "补回丢失的 VPN 路由/4801 规则：路由 [{}] 规则 [{}]",
                fixed_routes.join(" "),
                fixed_rules.join(" ")
            ),
        );
    }
}

/// 核对 `run/routes.active` 的路由与 `4801` 规则；`ndc` 与 `fallback` 模式下均可补回被外部删除的项。
pub(crate) fn routes_reassert(ctx: &NetCtx<'_>, rules4: &str, rules6: &str) {
    let active = read_active_routes(ctx);
    if active.is_empty() {
        return;
    }
    let tbl = ctx.lnt();
    let rt4 = if active.iter().any(|cidr| !is_ip6_cidr(cidr)) {
        ctx.ip(&["route", "show", "table", tbl]).stdout
    } else {
        String::new()
    };
    let rt6 = if active.iter().any(|cidr| is_ip6_cidr(cidr)) {
        ctx.ip6(&["route", "show", "table", tbl]).stdout
    } else {
        String::new()
    };
    let mut missing_route = Vec::new();
    let mut missing_rule = Vec::new();
    for cidr in &active {
        let (tbl_out, rule_out) = if is_ip6_cidr(cidr) {
            (rt6.as_str(), rules6)
        } else {
            (rt4.as_str(), rules4)
        };
        if !route_in_table(tbl_out, cidr) {
            missing_route.push(cidr.clone());
        } else if !rule4801_present(rule_out, cidr, tbl) {
            missing_rule.push(cidr.clone());
        } else {
            // 路由与 4801 规则均已在位，无需补齐
        }
    }
    if !missing_route.is_empty() || !missing_rule.is_empty() {
        repair_missing_routes(ctx, tbl, &missing_route, &missing_rule);
    }
}

/// 撤销 `run/routes.active` 中的全部路由并删除该文件。
pub(crate) fn routes_clear(ctx: &NetCtx<'_>) {
    let active_path = ctx.env.run_dir().join("routes.active");
    if let Ok(active) = fs::read_to_string(&active_path) {
        for route in active
            .lines()
            .map(str::trim)
            .filter(|text| !text.is_empty())
        {
            route_del(ctx, route);
        }
    }
    fsx::remove_logged(ctx.env, &active_path);
    fsx::remove_logged(ctx.env, rejected_file(ctx));
}
