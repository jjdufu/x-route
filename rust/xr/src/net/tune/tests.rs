//! `net::tune` 单元测试：验证 `BBR`、套接字缓冲区三元组/单值上限、`MTU` 探测的调优、幂等性与恢复。

use std::fs;
use std::path::Path;

use tempfile::TempDir;
use xr_test_support::{Failure, ensure, ensure_eq, ensure_ok};

use super::{restore_host_tcp, tune_host_tcp};
use crate::config::Config;
use crate::env::Env;
use crate::log::tests::env_at;
use crate::net::common::NetCtx;

/// 构造指向临时目录的测试 `Env`（创建 `run`/`log`/`config` 及假 `/proc/sys` 目录）。
///
/// # Errors
///
/// 创建临时目录失败时返回 [`Failure`]。
fn make_test_env() -> Result<(TempDir, Env), Failure> {
    let tmp = ensure_ok(TempDir::new(), "创建临时目录")?;
    let mut env = env_at(&tmp.path().join("data"));
    env.proc_dir = tmp.path().join("proc");
    ensure_ok(env.ensure_dirs(), "初始化数据目录")?;
    ensure_ok(
        fs::create_dir_all(env.proc_dir.join("sys/net/core")),
        "创建 core 目录",
    )?;
    ensure_ok(
        fs::create_dir_all(env.proc_dir.join("sys/net/ipv4")),
        "创建 ipv4 目录",
    )?;
    Ok((tmp, env))
}

/// 写一个假 `sysctl` 文件。
///
/// # Errors
///
/// 写入失败时返回 [`Failure`]。
fn write_sys(proc_dir: &Path, rel: &str, content: &str) -> Result<(), Failure> {
    ensure_ok(fs::write(proc_dir.join(rel), content), "写入假 sysctl")
}

/// 核对假 `sysctl` 文件去掉首尾空白后的内容等于 `want`。
///
/// # Errors
///
/// 内容不相等时返回 [`Failure`]。
fn check_sys(proc_dir: &Path, rel: &str, want: &str, msg: &str) -> Result<(), Failure> {
    let got = fs::read_to_string(proc_dir.join(rel)).unwrap_or_default();
    ensure_eq(got.trim(), want, msg)
}

/// 验证支持 `bbr` 时切换拥塞控制并开启按需 `MTU` 探测，重复调用保持最早备份，恢复后删除 `.orig`。
///
/// # Errors
///
/// 断言不满足时返回 [`Failure`]。
#[test]
fn tunes_bbr_and_mtu_probing_then_restores() -> Result<(), Failure> {
    let (_tmp, env) = make_test_env()?;
    write_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_available_congestion_control",
        "reno cubic bbr\n",
    )?;
    write_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_congestion_control",
        "cubic\n",
    )?;
    write_sys(&env.proc_dir, "sys/net/ipv4/tcp_mtu_probing", "0\n")?;

    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    tune_host_tcp(&ctx);
    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_congestion_control",
        "bbr",
        "切 bbr",
    )?;
    check_sys(&env.proc_dir, "sys/net/ipv4/tcp_mtu_probing", "1", "开探测")?;

    // 重复调用不得把备份覆盖成 bbr
    tune_host_tcp(&ctx);
    let saved_cc = fs::read_to_string(env.run_dir().join("tcp_cc.orig")).unwrap_or_default();
    ensure_eq(saved_cc.trim(), "cubic", "原始拥塞控制备份应保持 cubic")?;

    restore_host_tcp(&ctx);
    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_congestion_control",
        "cubic",
        "恢复 cubic",
    )?;
    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_mtu_probing",
        "0",
        "恢复探测 0",
    )?;
    ensure(
        !env.run_dir().join("tcp_cc.orig").exists(),
        "tcp_cc.orig 已清理",
    )?;
    ensure(
        !env.run_dir().join("tcp_mtu_probing.orig").exists(),
        "probing 备份已清理",
    )
}

/// 验证单值套接字缓冲区上限（`rmem_max`/`wmem_max`）低于 `4 MiB` 时抬升，高于 `4 MiB` 时保持不动。
///
/// # Errors
///
/// 断言不满足时返回 [`Failure`]。
#[test]
fn tunes_core_buffer_ceilings_and_restores() -> Result<(), Failure> {
    let (_tmp, env) = make_test_env()?;
    write_sys(&env.proc_dir, "sys/net/core/rmem_max", "524288\n")?;
    write_sys(&env.proc_dir, "sys/net/core/wmem_max", "8388608\n")?;

    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    tune_host_tcp(&ctx);

    check_sys(
        &env.proc_dir,
        "sys/net/core/rmem_max",
        "4194304",
        "rmem_max 抬升",
    )?;
    check_sys(
        &env.proc_dir,
        "sys/net/core/wmem_max",
        "8388608",
        "wmem_max 不降",
    )?;
    ensure(
        !env.run_dir().join("wmem_max.orig").exists(),
        "高值不写 wmem_max.orig",
    )?;

    restore_host_tcp(&ctx);
    check_sys(
        &env.proc_dir,
        "sys/net/core/rmem_max",
        "524288",
        "rmem_max 恢复",
    )?;
    ensure(
        !env.run_dir().join("rmem_max.orig").exists(),
        "rmem_max.orig 已清理",
    )
}

/// 验证 `tcp_rmem`/`tcp_wmem` 三元组只抬升低于 `4 MiB` 的第三项 `max`，恢复后保持原始分隔格式。
///
/// # Errors
///
/// 断言不满足时返回 [`Failure`]。
#[test]
fn tunes_tcp_triple_ceilings_and_restores() -> Result<(), Failure> {
    let (_tmp, env) = make_test_env()?;
    write_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_rmem",
        "4096\t131072\t2097152\n",
    )?;
    write_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_wmem",
        "4096\t65536\t6291456\n",
    )?;

    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    tune_host_tcp(&ctx);

    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_rmem",
        "4096 131072 4194304",
        "rmem 抬升",
    )?;
    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_wmem",
        "4096\t65536\t6291456",
        "wmem 不降",
    )?;
    ensure(
        !env.run_dir().join("tcp_wmem.orig").exists(),
        "高值不写 tcp_wmem.orig",
    )?;

    restore_host_tcp(&ctx);
    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_rmem",
        "4096\t131072\t2097152",
        "rmem 恢复",
    )?;
    ensure(
        !env.run_dir().join("tcp_rmem.orig").exists(),
        "tcp_rmem.orig 已清理",
    )
}

/// 验证内核不支持 `bbr` 或参数文件不存在时不改写、不凭空建文件。
///
/// # Errors
///
/// 断言不满足时返回 [`Failure`]。
#[test]
fn skips_when_bbr_unavailable_or_files_missing() -> Result<(), Failure> {
    let (_tmp, env) = make_test_env()?;
    write_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_available_congestion_control",
        "reno cubic\n",
    )?;
    write_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_congestion_control",
        "cubic\n",
    )?;

    let cfg = Config::load(&env);
    let ctx = NetCtx::new(&env, &cfg);
    tune_host_tcp(&ctx);

    check_sys(
        &env.proc_dir,
        "sys/net/ipv4/tcp_congestion_control",
        "cubic",
        "保持 cubic",
    )?;
    ensure(
        !env.run_dir().join("tcp_cc.orig").exists(),
        "无改写时不生成备份",
    )?;
    ensure(
        !env.proc_dir.join("sys/net/core/rmem_max").exists(),
        "缺失文件不创建",
    )
}
