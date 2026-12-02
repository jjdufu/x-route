//! 从 VPN 配置中收集服务器地址，并在诊断文本中脱敏。

use std::fs;
use std::os::unix::fs::PermissionsExt as _;

use xr::diag;
use xr::env::Env;
use xr_test_support::{Failure, ensure, ensure_eq, ensure_ok};

/// 覆盖各类脱敏规则的输入。
const REDACT_IN: &str = include_str!("../fixtures/diag_redact_in.txt");
/// 改动前录制的脱敏结果。
const REDACT_OUT: &str = include_str!("../fixtures/diag_redact_out.txt");

/// 收集 `config/vpn` 与 `run/guest/host/vpn` 中所有 `.ovpn` 的 `remote`，排序去重；不可读目录和非 ovpn 文件被跳过。
///
/// # Errors
///
/// 准备文件失败或断言不成立时返回错误。
#[test]
fn collects_remote_hosts() -> Result<(), Failure> {
    let dir = tempfile::TempDir::new().map_err(|err| Failure::new(&err.to_string()))?;
    let mut env = Env::from_process();
    env.xr_data = dir.path().to_path_buf();
    let cfg_vpn = env.xr_data.join("config/vpn");
    let guest_vpn = env.run_dir().join("guest/host/vpn");
    fs::create_dir_all(&cfg_vpn).map_err(|err| Failure::new(&err.to_string()))?;
    fs::create_dir_all(&guest_vpn).map_err(|err| Failure::new(&err.to_string()))?;
    fs::write(
        cfg_vpn.join("a.ovpn"),
        "client\nremote vpn.example.com 1194\nremote 1.2.3.4\n",
    )
    .map_err(|err| Failure::new(&err.to_string()))?;
    fs::write(guest_vpn.join("b.ovpn"), "remote  b.example.org\n")
        .map_err(|err| Failure::new(&err.to_string()))?;
    fs::write(cfg_vpn.join("notes.txt"), "remote ignored.example.net\n")
        .map_err(|err| Failure::new(&err.to_string()))?;
    let locked = cfg_vpn.join("locked");
    fs::create_dir_all(&locked).map_err(|err| Failure::new(&err.to_string()))?;
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o000))
        .map_err(|err| Failure::new(&err.to_string()))?;

    let hosts = diag::vpn_hosts(&env);
    fs::set_permissions(&locked, fs::Permissions::from_mode(0o755))
        .map_err(|err| Failure::new(&err.to_string()))?;
    ensure(
        hosts == ["1.2.3.4", "b.example.org", "vpn.example.com"],
        &format!("hosts 不符：{hosts:?}"),
    )?;

    let redacted = diag::redact(
        &env,
        "连接 vpn.example.com 与 b.example.org、1.2.3.4 正常\n",
    );
    ensure(
        !redacted.contains("vpn.example.com"),
        "vpn.example.com 未脱敏",
    )?;
    ensure(!redacted.contains("b.example.org"), "b.example.org 未脱敏")?;
    ensure(!redacted.contains("1.2.3.4"), "1.2.3.4 未脱敏")?;
    ensure(redacted.contains("<VPN服务器>"), "缺少占位符")
}

/// 证书与密钥块（单行与多行）、`OpenVPN` 内联密钥段（单行与多行、带缩进）、网址、密码类键值、`UCI` 选项、
/// `[AF_INET]`/`[AF_INET6]` 地址和 `VPN` 服务器名的脱敏结果与改动前录制的金样逐字一致；`XR_GOLDEN_RECORD=1` 时录制。
///
/// # Errors
///
/// 准备文件失败、录制失败或输出与金样不一致时返回错误。
#[test]
fn redact_matches_fixture() -> Result<(), Failure> {
    let dir = ensure_ok(tempfile::TempDir::new(), "建临时目录")?;
    let mut env = Env::from_process();
    env.xr_data = dir.path().to_path_buf();
    let cfg_vpn = env.xr_data.join("config/vpn");
    ensure_ok(fs::create_dir_all(&cfg_vpn), "建 config/vpn")?;
    ensure_ok(
        fs::write(
            cfg_vpn.join("a.ovpn"),
            "remote vpn.example.com 1194\nremote b.example.org\n",
        ),
        "写 a.ovpn",
    )?;
    let got = diag::redact(&env, REDACT_IN);
    if std::env::var_os("XR_GOLDEN_RECORD").is_some() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures/diag_redact_out.txt");
        return ensure_ok(fs::write(path, got), "录制金样");
    }
    ensure_eq(got.as_str(), REDACT_OUT, "脱敏结果与金样一致")
}

/// 客机导出的 `guest/guest/vpn/*.ovpn` 与 `OpenVPN` 2.6+ `net_route_v[46]_best_gw query: dst <IP>` 日志均会脱敏，且保留 `0.0.0.0`/`::`。
///
/// # Errors
///
/// 准备文件失败或脱敏断言不成立时返回 [`Failure`]。
#[test]
fn redacts_guest_vpn_and_route_best_gw_query() -> Result<(), Failure> {
    let dir = ensure_ok(tempfile::TempDir::new(), "建临时目录")?;
    let mut env = Env::from_process();
    env.xr_data = dir.path().to_path_buf();
    let guest_uci_vpn = env.run_dir().join("guest/guest/vpn");
    ensure_ok(fs::create_dir_all(&guest_uci_vpn), "建 guest/guest/vpn")?;
    ensure_ok(
        fs::write(
            guest_uci_vpn.join("luci.ovpn"),
            "remote 203.0.113.77 1194\n",
        ),
        "写 luci.ovpn",
    )?;
    let log_sample = concat!(
        "net_route_v4_best_gw query: dst 0.0.0.0\n",
        "net_route_v4_best_gw query: dst 47.101.165.36\n",
        "net_route_v6_best_gw query: dst ::\n",
        "net_route_v6_best_gw query: dst 2001:db8::99\n",
        "peer 203.0.113.77 connected\n",
        "[persist.sys.ocloud.url]: [https://ocloud.example.com]\n",
        "[https://[2001:db8::88]:8443/api]\n",
    );
    let got = diag::redact(&env, log_sample);
    ensure(
        got.contains("dst 0.0.0.0\n") && got.contains("dst ::\n"),
        &format!("默认网关查询不应误脱敏：{got}"),
    )?;
    ensure(
        !got.contains("47.101.165.36")
            && !got.contains("2001:db8::99")
            && !got.contains("203.0.113.77")
            && !got.contains("2001:db8::88"),
        &format!("真实 VPN 服务器地址不得残留：{got}"),
    )?;
    ensure(
        got.contains("[persist.sys.ocloud.url]: [<URL>]\n") && got.contains("[<URL>]\n"),
        &format!("方括号包裹的 URL 应保留右括号：{got}"),
    )?;
    ensure(
        got.contains("net_route_v4_best_gw query: dst <VPN服务器>\n"),
        &format!("缺少路由查询占位符：{got}"),
    )
}
