//! `VPN` 路由检查：分类、去重、本地网段随网络切换、拒绝记录落盘与日志去重。

use std::fs;
use std::io::ErrorKind;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;
use std::process::Command;

use tempfile::TempDir;
use xr_test_support::{Failure, ensure, ensure_eq, ensure_ok};

use super::{
    RejectKind, Rejected, display_dst, guest_routes_file, is_p2p_iface, local_net_fingerprint,
    local_net_ifaces, parse_rejected, rejected_body, route_in_table, routes_check, routes_reassert,
    rule4801_present, sync_rejected, tether_ifaces,
};
use crate::config::Config;
use crate::env::Env;
use crate::log::tests::env_at;
use crate::net::common::NetCtx;

/// 假 `ip`：查询命令读同目录下对应文件，变更命令追加写入 `calls.log`。
const FAKE_IP: &str = "#!/bin/sh\nd=$(dirname \"$0\")\ncase \"$*\" in\n  \"\") ;;\n  \"-4 -o addr show dev \"*) cat \"$d/addr.$6\" 2>/dev/null ;;\n  \"-6 -o addr show dev \"*) cat \"$d/addr6.$6\" 2>/dev/null ;;\n  \"route show table local_network\") cat \"$d/tether\" 2>/dev/null ;;\n  \"-6 route show table local_network\") cat \"$d/tether6\" 2>/dev/null ;;\n  \"route show table 97\") cat \"$d/t97\" 2>/dev/null ;;\n  \"-6 route show table 97\") cat \"$d/t97v6\" 2>/dev/null ;;\n  *) echo \"ip $*\" >> \"$d/calls.log\" ;;\nesac\nexit 0\n";

/// 假 `ndc`：记录调用并返回成功响应。
const FAKE_NDC: &str = "#!/bin/sh\nd=$(dirname \"$0\")\n[ $# -gt 0 ] && echo \"ndc $*\" >> \"$d/calls.log\"\necho \"200 0 ok\"\nexit 0\n";

/// 建临时环境：假 `ip`/`ndc`、`run` 与客机路由目录。
///
/// # Errors
///
/// 准备文件失败时返回 [`Failure`]。
fn setup() -> Result<(TempDir, Env), Failure> {
    let tmp = ensure_ok(TempDir::new(), "临时目录")?;
    let mut env = env_at(&tmp.path().join("data"));
    env.sysbin = tmp.path().join("sysbin");
    for dir in [
        env.sysbin.clone(),
        env.run_dir().join("guest/guest"),
        env.moddir.join("config"),
    ] {
        ensure_ok(fs::create_dir_all(&dir), "建目录")?;
    }
    for (name, body) in [("ip", FAKE_IP), ("ndc", FAKE_NDC)] {
        let bin = env.sysbin.join(name);
        ensure_ok(fs::write(&bin, body), &format!("写假 {name}"))?;
        ensure_ok(
            fs::set_permissions(&bin, fs::Permissions::from_mode(0o755)),
            &format!("chmod 假 {name}"),
        )?;
        wait_exec_ready(&bin)?;
    }
    Ok((tmp, env))
}

/// 等刚写好的脚本可以执行：并行测试里别的线程 `fork` 时可能短暂继承写句柄，此时执行会得到 `ETXTBSY`，稍等重试。
///
/// # Errors
///
/// 重试 100 次仍不可执行，或出现其它错误时返回 [`Failure`]。
fn wait_exec_ready(path: &Path) -> Result<(), Failure> {
    for _ in 0_u32..100 {
        match Command::new(path).output() {
            Ok(_) => return Ok(()),
            Err(err) if err.kind() == ErrorKind::ExecutableFileBusy => {
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            Err(err) => {
                return Err(Failure::new(&format!(
                    "执行 {} 失败：{err}",
                    path.display()
                )));
            }
        }
    }
    Err(Failure::new("假 ip 一直处于 ETXTBSY"))
}

/// 写文件的简写。
///
/// # Errors
///
/// 写入失败时返回 [`Failure`]。
fn put(path: &Path, body: &str) -> Result<(), Failure> {
    ensure_ok(fs::write(path, body), &format!("写 {}", path.display()))
}

/// 一条拒绝记录。
fn rej(route: &str, kind: RejectKind, with: &str) -> Rejected {
    Rejected {
        route: route.to_owned(),
        kind,
        with: with.to_owned(),
    }
}

/// 去重后分类：本地网段、保留网段、格式错误、主机位各一条；切换上游后原本地网段的路由恢复可下发。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn check_classifies_and_follows_network() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    put(
        &guest_routes_file(&ctx),
        "10.58.88.0/24 10.58.88.0/24,192.168.31.0/24 172.29.233.0/24 bad 10.0.0.1/24 0.0.0.0/0\n",
    )?;
    put(
        &env.sysbin.join("addr.wlan0"),
        "3: wlan0    inet 192.168.31.205/24 brd 192.168.31.255 scope global wlan0\n",
    )?;
    put(&env.run_dir().join("net.up_if"), "wlan0\n")?;
    let check = routes_check(&ctx);
    ensure_eq(&check.valid, &vec!["10.58.88.0/24".to_owned()], "可下发")?;
    ensure_eq(
        &check.rejected,
        &vec![
            rej("192.168.31.0/24", RejectKind::Local, "192.168.31.205/24"),
            rej("172.29.233.0/24", RejectKind::Reserved, "172.29.233.0/24"),
            rej("bad", RejectKind::Format, ""),
            rej("10.0.0.1/24", RejectKind::HostBits, ""),
        ],
        "拒绝",
    )?;

    put(
        &env.sysbin.join("addr.rmnet_data4"),
        "5: rmnet_data4    inet 100.70.1.2/30 scope global rmnet_data4\n",
    )?;
    put(&env.run_dir().join("net.up_if"), "rmnet_data4\n")?;
    let moved = routes_check(&ctx);
    ensure_eq(
        &moved.valid,
        &vec!["10.58.88.0/24".to_owned(), "192.168.31.0/24".to_owned()],
        "切到移动网络后恢复",
    )?;
    ensure(
        moved
            .rejected
            .iter()
            .all(|item| item.kind != RejectKind::Local),
        "不再有本地直连",
    )
}

/// 共享接口（`local_network` 表里的设备）的网段同样算本地网段。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn tether_iface_counts_as_local() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    put(&guest_routes_file(&ctx), "192.168.43.0/24\n")?;
    put(
        &env.sysbin.join("tether"),
        "192.168.43.0/24 dev wlan2 proto static scope link\n",
    )?;
    put(
        &env.sysbin.join("addr.wlan2"),
        "9: wlan2    inet 192.168.43.1/24 scope global wlan2\n",
    )?;
    let check = routes_check(&ctx);
    ensure(check.valid.is_empty(), "无可下发")?;
    ensure_eq(
        &check.rejected,
        &vec![rej("192.168.43.0/24", RejectKind::Local, "192.168.43.1/24")],
        "共享接口网段",
    )
}

/// 可下发的超过 64 条：前 64 条下发，其余记为 `Limit`；重复项不占名额。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn limit_after_64_unique() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    let mut lines = vec!["10.1.0.0/24 10.1.0.0/24".to_owned()];
    lines.extend((0_u32..70).map(|idx| format!("10.2.{idx}.0/24")));
    let body = lines.join("\n");
    put(&guest_routes_file(&ctx), &body)?;
    let check = routes_check(&ctx);
    ensure_eq(&check.valid.len(), &64_usize, "64 条")?;
    ensure(
        check.valid.iter().any(|route| route == "10.1.0.0/24"),
        "重复项只算一次",
    )?;
    ensure_eq(&check.rejected.len(), &7_usize, "其余 7 条超限")?;
    ensure(
        check
            .rejected
            .iter()
            .all(|item| item.kind == RejectKind::Limit),
        "均为 Limit",
    )
}

/// 落盘按 route 排序、能原样解析；无法识别的行跳过。
///
/// # Errors
///
/// 任一检查不成立时返回 [`Failure`]。
#[test]
fn rejected_body_roundtrip() -> Result<(), Failure> {
    let items = vec![
        rej("bad", RejectKind::Format, ""),
        rej("192.168.31.0/24", RejectKind::Local, "192.168.31.205/24"),
    ];
    let body = rejected_body(&items);
    ensure_eq(
        body.as_str(),
        "192.168.31.0/24\tlocal\t192.168.31.205/24\nbad\tformat\t\n",
        "排序与格式",
    )?;
    let mut parsed = parse_rejected(&format!("{body}junk\nx\tnope\t\n"));
    parsed.reverse();
    ensure_eq(&parsed, &items, "解析回读")
}

/// 两次同样的拒绝结果只写一次文件、只记一次日志；本地直连消失时记"已恢复经 VPN"。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn sync_rejected_logs_once() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    let items = vec![
        rej("192.168.31.0/24", RejectKind::Local, "192.168.31.205/24"),
        rej("bad", RejectKind::Format, ""),
    ];
    sync_rejected(&ctx, &items);
    let file = env.run_dir().join("routes.rejected");
    let mtime = |path: &Path| fs::metadata(path).and_then(|meta| meta.modified()).ok();
    let first = mtime(&file);
    std::thread::sleep(std::time::Duration::from_millis(20));
    sync_rejected(&ctx, &items);
    ensure(first.is_some() && first == mtime(&file), "内容不变不重写")?;
    let log = fs::read_to_string(env.module_log()).unwrap_or_default();
    ensure_eq(
        &log.matches("本地直连优先").count(),
        &1_usize,
        "本地直连 INFO 只一次",
    )?;
    ensure_eq(
        &log.matches("[ERROR] [vpn] 格式错误 bad").count(),
        &1_usize,
        "格式错误 ERROR 只一次",
    )?;
    ensure(
        log.contains("[INFO] [vpn] VPN 路由 192.168.31.0/24 与当前网络 192.168.31.205/24 同网段"),
        "INFO 文案",
    )?;

    sync_rejected(&ctx, items.get(1..).unwrap_or_default());
    let after = fs::read_to_string(env.module_log()).unwrap_or_default();
    ensure(
        after.contains("VPN 路由 192.168.31.0/24 已恢复经 VPN"),
        "恢复 INFO",
    )?;
    ensure_eq(
        &after.matches("格式错误 bad").count(),
        &1_usize,
        "格式错误不重复",
    )
}

/// `p2p*`/`aware*` 接口保留在 [`local_net_ifaces`]（用于本地网段冲突检测与直连路由），但排除在 [`tether_ifaces`] 之外。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn p2p_kept_local_but_excluded_from_tether() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    put(
        &env.sysbin.join("tether"),
        "192.168.49.0/24 dev p2p0 proto static scope link\n\
         192.168.55.0/24 dev aware_data0 proto static scope link\n\
         192.168.43.0/24 dev wlan2 proto static scope link\n\
         172.29.233.0/24 dev xr0 proto static scope link\n",
    )?;
    ensure_eq(
        &local_net_ifaces(&ctx),
        &vec![
            "aware_data0".to_owned(),
            "p2p0".to_owned(),
            "wlan2".to_owned(),
        ],
        "本地直连接口含 p2p 与 aware",
    )?;
    ensure_eq(
        &tether_ifaces(&ctx),
        &vec!["wlan2".to_owned()],
        "共享接口排除 p2p 与 aware",
    )?;

    put(&guest_routes_file(&ctx), "192.168.49.0/24\n")?;
    put(
        &env.sysbin.join("addr.p2p0"),
        "11: p2p0    inet 192.168.49.1/24 scope global p2p0\n",
    )?;
    let check = routes_check(&ctx);
    ensure(check.valid.is_empty(), "p2p0 同网段路由不经 VPN")?;
    ensure_eq(
        &check.rejected,
        &vec![rej("192.168.49.0/24", RejectKind::Local, "192.168.49.1/24")],
        "p2p0 归类为本地直连",
    )
}

/// 主机路由（`/32`、`/128`）省略掩码展示、精确前缀匹配与 `local_network`/`97` 表名别名。
///
/// # Errors
///
/// 任一检查不成立时返回 [`Failure`]。
#[test]
fn route_and_rule4801_matching_handles_host_routes_and_aliases() -> Result<(), Failure> {
    ensure_eq(display_dst("10.58.88.2/32"), "10.58.88.2", "IPv4 /32")?;
    ensure_eq(display_dst("10.58.88.0/24"), "10.58.88.0/24", "IPv4 /24")?;
    ensure_eq(display_dst("2001:db8::5/128"), "2001:db8::5", "IPv6 /128")?;

    let rt4 = "192.168.50.0/24 via 172.29.233.254 dev xr0 proto static\n\
               10.58.88.2 via 172.29.233.254 dev xr0 proto static\n\
               10.58.88.20 via 172.29.233.254 dev xr0 proto static\n\
               10.9.0.0/24 via 192.168.1.1 dev wlan0 proto static\n";
    ensure(route_in_table(rt4, "192.168.50.0/24"), "子网存在")?;
    ensure(route_in_table(rt4, "10.58.88.2/32"), "/32 省略掩码存在")?;
    ensure(!route_in_table(rt4, "10.58.88.3/32"), "不存在的主机")?;
    ensure(!route_in_table(rt4, "10.9.0.0/24"), "非 xr0 出口不算在位")?;

    let rt6 = "2001:db8::5 via fd7a:7872:e9::254 dev xr0 metric 1024 pref medium\n";
    ensure(route_in_table(rt6, "2001:db8::5/128"), "IPv6 /128 存在")?;

    let rules4 = "4800:\tfrom all to 172.29.233.0/24 lookup local_network\n\
                  4801:\tfrom all to 192.168.50.0/24 lookup local_network\n\
                  4801:\tfrom all to 10.58.88.2 lookup 97\n\
                  4801:\tfrom all to 10.58.88.20 lookup local_network\n";
    ensure(
        rule4801_present(rules4, "192.168.50.0/24", "local_network"),
        "子网 4801 在位",
    )?;
    ensure(
        rule4801_present(rules4, "192.168.50.0/24", "97"),
        "local_network 等价 97",
    )?;
    ensure(
        rule4801_present(rules4, "10.58.88.2/32", "local_network"),
        "/32 裸 IP 且 97 等价 local_network",
    )?;
    ensure(
        !rule4801_present(rules4, "10.58.88.3/32", "local_network"),
        "未命中前缀不会误判",
    )?;
    ensure(
        !rule4801_present(rules4, "172.29.233.0/24", "local_network"),
        "4800 不冒充 4801",
    )
}

/// `ndc` 与 `fallback` 模式下均能精确补回缺失的 `VPN` 路由或缺失的 `4801` 规则，且全部在位（含 `/32`、`/128`）时不发任何写命令。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn routes_reassert_repairs_ndc_and_fallback_accurately() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    let calls_file = env.sysbin.join("calls.log");

    put(&env.run_dir().join("net.mode"), "ndc\n")?;
    put(
        &env.run_dir().join("routes.active"),
        "192.168.50.0/24\n10.58.88.2/32\n2001:db8::5/128\n",
    )?;
    put(
        &env.sysbin.join("tether"),
        "192.168.50.0/24 via 172.29.233.254 dev xr0 proto static\n\
         10.58.88.2 via 172.29.233.254 dev xr0 proto static\n",
    )?;
    put(
        &env.sysbin.join("tether6"),
        "2001:db8::5 via fd7a:7872:e9::254 dev xr0 metric 1024\n",
    )?;
    let full_r4 = "4801:\tfrom all to 192.168.50.0/24 lookup local_network\n\
                   4801:\tfrom all to 10.58.88.2 lookup local_network\n";
    let full_r6 = "4801:\tfrom all to 2001:db8::5 lookup local_network\n";
    routes_reassert(&ctx, full_r4, full_r6);
    ensure(!calls_file.exists(), "路由与 4801 均在位时不触发任何写操作")?;

    // ndc 模式下：192.168.50.0/24 丢路由，10.58.88.2/32 仅丢 4801 规则，2001:db8::5/128 正常
    put(
        &env.sysbin.join("tether"),
        "10.58.88.2 via 172.29.233.254 dev xr0 proto static\n",
    )?;
    let partial_r4 = "4801:\tfrom all to 192.168.50.0/24 lookup local_network\n";
    routes_reassert(&ctx, partial_r4, full_r6);
    let calls_ndc = fs::read_to_string(&calls_file).unwrap_or_default();
    ensure(
        calls_ndc.contains("ndc network route add local xr0 192.168.50.0/24 172.29.233.254"),
        "ndc 模式补回缺失路由",
    )?;
    ensure(
        calls_ndc.contains("ip rule add pref 4801 to 10.58.88.2/32 lookup local_network"),
        "仅丢 4801 时只补规则",
    )?;
    ensure(
        !calls_ndc.contains("ndc network route add local xr0 10.58.88.2/32"),
        "路由在位不重复调 ndc",
    )?;
    ensure(
        !calls_ndc.contains("2001:db8::5"),
        "正常的 IPv6 /128 路由不受影响",
    )?;

    // fallback 模式下：table 97 丢路由 -> 补回 table 97 与 4801
    put(&calls_file, "")?;
    put(&env.run_dir().join("net.mode"), "fallback\n")?;
    put(&env.run_dir().join("routes.active"), "10.8.0.0/24\n")?;
    put(&env.sysbin.join("t97"), "")?;
    routes_reassert(&ctx, "", "");
    let calls_fb = fs::read_to_string(&calls_file).unwrap_or_default();
    ensure(
        calls_fb.contains("ip route replace 10.8.0.0/24 via 172.29.233.254 dev xr0 table 97"),
        "fallback 补回 table 97 路由",
    )?;
    ensure(
        calls_fb.contains("ip rule add pref 4801 to 10.8.0.0/24 lookup 97"),
        "fallback 补回 4801 规则",
    )
}

/// 覆盖各平台 Wi-Fi Direct / Aware / NAN 接口命名，且仅在 `IPv6` `local_network` 表出现的对等网卡同样参与本地冲突退让，同时排除 `lo` 与组播项。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn aware_variants_and_ipv6_local_table_detected_without_lo() -> Result<(), Failure> {
    for p2p in [
        "p2p0",
        "p2p-p2p0-0",
        "aware_data0",
        "wifi-aware0",
        "wifi_aware0",
        "nan0",
    ] {
        ensure(is_p2p_iface(p2p), &format!("{p2p} 应识别为对等直连口"))?;
    }
    for non_p2p in ["wlan0", "wlan1", "wlan2", "ap0", "rndis0", "rmnet_data3"] {
        ensure(!is_p2p_iface(non_p2p), &format!("{non_p2p} 不应误判为 P2P"))?;
    }

    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    put(
        &env.sysbin.join("tether"),
        "172.29.233.0/24 dev xr0 proto static scope link\n\
         192.168.49.0/24 via 172.29.233.254 dev xr0 proto static\n",
    )?;
    put(
        &env.sysbin.join("tether6"),
        "fe80::/64 dev p2p-p2p0-0 proto static metric 1024 pref medium\n\
         unicast fe80::/64 dev wifi-aware0 proto static metric 1024 pref medium\n\
         unreachable default dev lo proto kernel metric 4294967295 error -101 pref medium\n\
         ff00::/8 dev wlan2 metric 256 pref medium\n\
         fd7a:7872:e9::/64 dev xr0 metric 1024 pref medium\n",
    )?;
    ensure_eq(
        &local_net_ifaces(&ctx),
        &vec!["p2p-p2p0-0".to_owned(), "wifi-aware0".to_owned()],
        "仅 IPv6 local_network 存在时仍能识别对等网卡且排除 lo/xr0/组播",
    )?;
    ensure(tether_ifaces(&ctx).is_empty(), "共享接口列表仍为空")?;

    put(&guest_routes_file(&ctx), "192.168.49.0/24\n")?;
    put(
        &env.sysbin.join("addr.p2p-p2p0-0"),
        "12: p2p-p2p0-0    inet 192.168.49.115/24 scope global p2p-p2p0-0\n",
    )?;
    let check = routes_check(&ctx);
    ensure(check.valid.is_empty(), "同网段 VPN 路由自动退让给 P2P")?;
    ensure_eq(
        &check.rejected,
        &vec![rej(
            "192.168.49.0/24",
            RejectKind::Local,
            "192.168.49.115/24",
        )],
        "经 IPv6 local_network 发现的 P2P 仍触发 IPv4 冲突保护",
    )
}

/// [`local_net_fingerprint`] 忽略 `xr0` 路由与 `IPv6` `expires` 倒计时，但在 `p2p0` 启停或地址切换时立即变化。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn local_net_fingerprint_tracks_p2p_and_ignores_expires() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    put(
        &env.sysbin.join("tether"),
        "172.29.233.0/24 dev xr0 proto static scope link\n\
         10.58.88.0/24 via 172.29.233.254 dev xr0 proto static\n",
    )?;
    put(
        &env.sysbin.join("tether6"),
        "fd7a:7872:e9::/64 dev xr0 metric 1024\n\
         unreachable default dev lo metric 4294967295\n",
    )?;
    ensure_eq(
        local_net_fingerprint(&ctx).as_str(),
        "none",
        "仅含 xr0 与 lo 时为空指纹",
    )?;

    put(
        &env.sysbin.join("tether"),
        "172.29.233.0/24 dev xr0 proto static scope link\n\
         192.168.49.0/24 dev p2p0 proto static scope link\n",
    )?;
    put(
        &env.sysbin.join("tether6"),
        "fe80::/64 dev p2p0 proto kernel metric 256 expires 7199sec pref medium\n",
    )?;
    put(
        &env.sysbin.join("addr.p2p0"),
        "11: p2p0    inet 192.168.49.115/24 scope global p2p0\\       valid_lft forever preferred_lft forever\n",
    )?;
    let fp_client = local_net_fingerprint(&ctx);
    ensure(fp_client != "none", "p2p0 拉起后指纹非空")?;

    put(
        &env.sysbin.join("tether6"),
        "fe80::/64 dev p2p0 proto kernel metric 256 expires 3500sec pref medium\n",
    )?;
    ensure_eq(
        &local_net_fingerprint(&ctx),
        &fp_client,
        "IPv6 expires 倒计时刷新不得引起指纹抖动",
    )?;

    put(
        &env.sysbin.join("addr.p2p0"),
        "11: p2p0    inet 192.168.49.1/24 scope global p2p0\n",
    )?;
    let fp_go = local_net_fingerprint(&ctx);
    ensure(fp_go != fp_client, "P2P 角色/IP 变化时指纹随之更新")?;

    put(&env.sysbin.join("tether"), "")?;
    put(&env.sysbin.join("tether6"), "")?;
    ensure_eq(
        local_net_fingerprint(&ctx).as_str(),
        "none",
        "p2p0 断开后恢复空指纹",
    )
}

/// 上游网段与 `OpenVPN` 路由冲突时把更窄的冲突网络写入 `guest/host/local.routes`，涵盖超网、`/32` 主机路由与 `IPv6`，排除 `p2p*` 与链路本地地址，切网后清空。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn routes_sync_writes_and_clears_guest_local_routes() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    let host_dir = env.run_dir().join("guest/host");
    ensure_ok(fs::create_dir_all(&host_dir), "建 guest/host")?;
    let local_file = host_dir.join("local.routes");

    // 办公室 Wi-Fi：192.168.50.189/24 + 2001:db8:50::10/64 + fe80::1/64；同时开 p2p0=192.168.43.71/24
    put(
        &env.sysbin.join("addr.wlan0"),
        "3: wlan0    inet 192.168.50.189/24 scope global wlan0\n",
    )?;
    put(
        &env.sysbin.join("addr6.wlan0"),
        "3: wlan0    inet6 2001:db8:50::10/64 scope global\n\
         3: wlan0    inet6 fe80::1/64 scope link\n",
    )?;
    put(
        &env.sysbin.join("tether"),
        "192.168.43.0/24 dev p2p0 proto static scope link\n",
    )?;
    put(
        &env.sysbin.join("addr.p2p0"),
        "11: p2p0    inet 192.168.43.71/24 scope global p2p0\n",
    )?;
    // OpenVPN 推送：精确同网段 /24、更窄主机路由 /32、超网 /16、IPv6 同网段、与 p2p0 冲突的网段、无冲突网段
    put(
        &guest_routes_file(&ctx),
        "10.58.88.0/24\n192.168.50.0/24\n192.168.50.21/32\n192.168.0.0/16\n2001:db8:50::/64\n192.168.43.0/24\n",
    )?;
    super::routes_sync(&ctx, Some("wlan0"));
    let body = fs::read_to_string(&local_file).unwrap_or_default();
    ensure_eq(
        body.as_str(),
        "192.168.50.0/24\n192.168.50.21/32\n2001:0db8:0050:0000:0000:0000:0000:0000/64\n",
        "仅同步上游重叠的更窄网络，不含 p2p0 或 fe80",
    )?;

    // 切到蜂窝（无重叠）：清空 guest/host/local.routes
    put(
        &env.sysbin.join("addr.rmnet_data3"),
        "5: rmnet_data3    inet 100.70.1.2/30 scope global rmnet_data3\n",
    )?;
    super::routes_sync(&ctx, Some("rmnet_data3"));
    let cleared = fs::read_to_string(&local_file).unwrap_or_default();
    ensure(cleared.is_empty(), "切到无冲突上游后清空 local.routes")
}

/// [`crate::net::guest_state_changed`] 在不依赖 netlink 事件时可立即感知 `openvpn.routes` 与 `guest/ipv6` 变化。
///
/// # Errors
///
/// 准备文件失败或任一检查不成立时返回 [`Failure`]。
#[test]
fn guest_state_changed_detects_routes_and_ipv6_updates() -> Result<(), Failure> {
    let (_tmp, env) = setup()?;
    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    put(&guest_routes_file(&ctx), "10.58.88.0/24\n")?;
    put(
        &env.run_dir().join("vpn.cksum"),
        &format!("{}\n", super::routes_file_cksum(&ctx)),
    )?;
    put(&env.run_dir().join("net.v6"), "")?;
    put(&env.run_dir().join("guest/guest/ipv6"), "0\n")?;
    ensure(
        !crate::net::guest_state_changed(&env),
        "路由与 IPv6 状态均未变化时返回 false",
    )?;

    put(&guest_routes_file(&ctx), "10.58.88.0/24\n192.168.50.0/24\n")?;
    ensure(
        crate::net::guest_state_changed(&env),
        "openvpn.routes 变化立即返回 true",
    )?;

    put(
        &env.run_dir().join("vpn.cksum"),
        &format!("{}\n", super::routes_file_cksum(&ctx)),
    )?;
    ensure(
        !crate::net::guest_state_changed(&env),
        "校验和追平后恢复 false",
    )?;

    put(&env.run_dir().join("guest/guest/ipv6"), "1\n")?;
    ensure(
        crate::net::guest_state_changed(&env),
        "guest/ipv6 切换为 1 时立即返回 true",
    )
}
