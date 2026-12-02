//! `uci_sync` 双向对账单元测试：`LuCI` 新增、启停、修改、删除，以及未确认命令保护与版本幂等。

use std::fs;
use std::path::Path;

use tempfile::TempDir;
use xr_test_support::{Failure, ensure, ensure_eq, ensure_ok};

use super::pull_guest_vpn;
use crate::env::Env;

/// 写入测试文件并创建父目录。
///
/// # Errors
///
/// 创建目录或写入失败时返回 [`Failure`]。
fn write_file(path: &Path, body: &str) -> Result<(), Failure> {
    if let Some(parent) = path.parent() {
        ensure_ok(fs::create_dir_all(parent), "建父目录")?;
    }
    ensure_ok(fs::write(path, body), "写测试文件")
}

/// 构造假想虚拟机处于运行中（`crosvm.pid` 指向当前测试进程）的测试 `Env`。
///
/// # Errors
///
/// 创建临时目录失败时返回 [`Failure`]。
fn running_env() -> Result<(TempDir, Env), Failure> {
    let tmp = ensure_ok(TempDir::new(), "建临时目录")?;
    let mut env = Env::from_process();
    env.xr_data = tmp.path().join("data");
    env.moddir = tmp.path().join("mod");
    env.proc_base = tmp.path().join("proc");
    let pid = std::process::id().to_string();
    write_file(&env.proc_base.join(&pid).join("cmdline"), "crosvm\0")?;
    write_file(&env.run_dir().join("crosvm.pid"), &format!("{pid}\n"))?;
    Ok((tmp, env))
}

/// 手机侧有未确认的 `openvpn.cmd`（与 `openvpn.ack` 不一致）时，`pull_guest_vpn` 不会误删刚导入的配置。
///
/// # Errors
///
/// 准备文件失败或断言失败时返回 [`Failure`]。
#[test]
fn skips_reconcile_while_outbound_cmd_pending() -> Result<(), Failure> {
    let (_tmp, env) = running_env()?;
    let run = env.run_dir();
    let vpn_dir = env.vpn_dir();
    write_file(&vpn_dir.join("phone_new.ovpn"), "client\nremote 10.0.0.1\n")?;
    write_file(&vpn_dir.join("phone_new.name"), "手机新增\n")?;
    write_file(&vpn_dir.join("phone_new.enabled"), "0\n")?;
    write_file(&run.join("guest/host/openvpn.cmd"), "disable 100\n")?;
    write_file(&run.join("guest/guest/openvpn.ack"), "disable 99\n")?;
    write_file(&run.join("guest/guest/openvpn.uci"), "rev=r1\n")?;

    pull_guest_vpn(&env);
    ensure(
        vpn_dir.join("phone_new.ovpn").is_file(),
        "未确认命令期间保留手机配置",
    )
}

/// `LuCI` 新增、停用与删除配置均可回写 `config/vpn/`，且保留已存在配置的中文显示名。
///
/// # Errors
///
/// 准备文件失败或断言失败时返回 [`Failure`]。
#[test]
fn guest_uci_add_toggle_and_delete_syncs_to_phone() -> Result<(), Failure> {
    let (_tmp, env) = running_env()?;
    let run = env.run_dir();
    let vpn_dir = env.vpn_dir();
    write_file(&vpn_dir.join("phone_new.ovpn"), "client\nremote 10.0.0.1\n")?;
    write_file(&vpn_dir.join("phone_new.name"), "手机新增\n")?;
    write_file(&vpn_dir.join("phone_new.enabled"), "0\n")?;
    write_file(&run.join("guest/host/openvpn.cmd"), "disable 100\n")?;
    write_file(&run.join("guest/guest/openvpn.ack"), "disable 100\n")?;
    write_file(
        &run.join("guest/guest/vpn/phone_new.ovpn"),
        "client\nremote 10.0.0.1\n",
    )?;
    write_file(
        &run.join("guest/guest/vpn/luci_re.ovpn"),
        "client\nremote 10.0.0.2\n",
    )?;
    write_file(
        &run.join("guest/guest/openvpn.uci"),
        "rev=r2\nphone_new|0|xr_phone_new|1:1\nluci_re|1|xr_luci_re|2:2\n",
    )?;
    pull_guest_vpn(&env);
    ensure(vpn_dir.join("luci_re.ovpn").is_file(), "同步 LuCI 新增配置")?;
    ensure_eq(
        ensure_ok(
            fs::read_to_string(vpn_dir.join("luci_re.enabled")),
            "读启用",
        )?
        .trim(),
        "1",
        "LuCI 新增配置启用状态为 1",
    )?;
    ensure_eq(
        ensure_ok(fs::read_to_string(vpn_dir.join("phone_new.name")), "读名称")?.trim(),
        "手机新增",
        "保留手机原有中文显示名",
    )?;

    write_file(
        &run.join("guest/guest/openvpn.uci"),
        "rev=r3\nluci_re|0|xr_luci_re|2:2\n",
    )?;
    pull_guest_vpn(&env);
    ensure(
        !vpn_dir.join("phone_new.ovpn").exists() && !vpn_dir.join("phone_new.name").exists(),
        "LuCI 删除后同步移除手机侧文件",
    )?;
    ensure_eq(
        ensure_ok(
            fs::read_to_string(vpn_dir.join("luci_re.enabled")),
            "读停用",
        )?
        .trim(),
        "0",
        "LuCI 停用同步到手机侧",
    )
}
