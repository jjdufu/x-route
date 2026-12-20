//! 宿主机 `TCP` 传输层调优与恢复：启用 `BBR` 拥塞控制、放宽套接字与 `TCP` 自动调优缓冲区上限（至少 `4 MiB`）及开启黑洞 `MTU` 探测。
//!
//! 仅在宿主 `/proc/sys/...` 中目标参数存在且低于目标规格时改写，首次改写前在 `run/*.orig` 记录原值；
//! `xr net down` 与模块卸载时按 `.orig` 逐项恢复并清理记录。

use std::fs;
use std::path::Path;

use crate::net::common::NetCtx;
use crate::sys::fsx;

#[cfg(test)]
mod tests;

/// 宿主套接字与 `TCP` 自动调优缓冲区的目标最小上限（`4 MiB`，与客机 `rmem_max=2097152` 翻倍后的 `4 MiB` 对齐）。
const HOST_BUF_MIN: u64 = 4_194_304;

/// 宿主调优涉及的（原值备份文件名, 相对 `proc_dir` 的 `sysctl` 路径）对照表。
const HOST_SYSCTLS: [(&str, &str); 6] = [
    ("tcp_cc.orig", "sys/net/ipv4/tcp_congestion_control"),
    ("rmem_max.orig", "sys/net/core/rmem_max"),
    ("wmem_max.orig", "sys/net/core/wmem_max"),
    ("tcp_rmem.orig", "sys/net/ipv4/tcp_rmem"),
    ("tcp_wmem.orig", "sys/net/ipv4/tcp_wmem"),
    ("tcp_mtu_probing.orig", "sys/net/ipv4/tcp_mtu_probing"),
];

/// 保存 `orig_raw` 到 `orig_file`（仅当备份尚不存在时）并向 `sys_path` 写入 `new_val`；首次写入失败时撤回刚建的备份。
fn save_and_write(
    ctx: &NetCtx<'_>,
    sys_path: &Path,
    orig_file: &Path,
    orig_raw: &str,
    new_val: &str,
) {
    let had_orig = orig_file.is_file();
    if !had_orig {
        fsx::write_logged(ctx.env, orig_file, format!("{}\n", orig_raw.trim()));
    }
    if !ctx.sysw(sys_path, new_val) && !had_orig {
        fsx::remove_logged(ctx.env, orig_file);
    }
}

/// 宿主内核支持 `bbr` 且当前拥塞控制不是 `bbr` 时切换为 `bbr`。
fn tune_congestion_control(ctx: &NetCtx<'_>) {
    let proc_dir = &ctx.env.proc_dir;
    let avail_path = proc_dir.join("sys/net/ipv4/tcp_available_congestion_control");
    let Ok(avail) = fs::read_to_string(avail_path) else {
        return;
    };
    if !avail.split_whitespace().any(|alg| alg == "bbr") {
        return;
    }
    let cc_path = proc_dir.join("sys/net/ipv4/tcp_congestion_control");
    let Ok(cur_raw) = fs::read_to_string(&cc_path) else {
        return;
    };
    let cur = cur_raw.trim();
    if cur.is_empty() || cur == "bbr" {
        return;
    }
    let orig_file = ctx.env.run_dir().join("tcp_cc.orig");
    save_and_write(ctx, &cc_path, &orig_file, cur, "bbr");
}

/// 单值整数类缓冲区上限（如 `rmem_max`、`wmem_max`）低于 [`HOST_BUF_MIN`] 时抬升到 [`HOST_BUF_MIN`]。
fn tune_single_limit(ctx: &NetCtx<'_>, rel_sys: &str, orig_name: &str) {
    let sys_path = ctx.env.proc_dir.join(rel_sys);
    let Ok(raw) = fs::read_to_string(&sys_path) else {
        return;
    };
    let trimmed = raw.trim();
    let Ok(cur) = trimmed.parse::<u64>() else {
        return;
    };
    if cur >= HOST_BUF_MIN {
        return;
    }
    let orig_file = ctx.env.run_dir().join(orig_name);
    let target = HOST_BUF_MIN.to_string();
    save_and_write(ctx, &sys_path, &orig_file, trimmed, &target);
}

/// 三元组 `min default max`（如 `tcp_rmem`、`tcp_wmem`）的 `max` 低于 [`HOST_BUF_MIN`] 时只抬升第三项 `max`。
fn tune_triple_limit(ctx: &NetCtx<'_>, rel_sys: &str, orig_name: &str) {
    let sys_path = ctx.env.proc_dir.join(rel_sys);
    let Ok(raw) = fs::read_to_string(&sys_path) else {
        return;
    };
    let mut parts = raw.split_whitespace();
    let (Some(min_s), Some(def_s), Some(max_s), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return;
    };
    let (Ok(min_v), Ok(def_v), Ok(max_v)) = (
        min_s.parse::<u64>(),
        def_s.parse::<u64>(),
        max_s.parse::<u64>(),
    ) else {
        return;
    };
    if max_v >= HOST_BUF_MIN || min_v > HOST_BUF_MIN || def_v > HOST_BUF_MIN {
        return;
    }
    let orig_file = ctx.env.run_dir().join(orig_name);
    let target = format!("{min_v} {def_v} {HOST_BUF_MIN}");
    save_and_write(ctx, &sys_path, &orig_file, raw.trim(), &target);
}

/// `tcp_mtu_probing` 为 `0` 时设为 `1`（仅在检测到黑洞重传时按 `RFC 4821` 探测更小分段，平时零开销）。
fn tune_mtu_probing(ctx: &NetCtx<'_>) {
    let sys_path = ctx.env.proc_dir.join("sys/net/ipv4/tcp_mtu_probing");
    let Ok(raw) = fs::read_to_string(&sys_path) else {
        return;
    };
    let trimmed = raw.trim();
    if trimmed != "0" {
        return;
    }
    let orig_file = ctx.env.run_dir().join("tcp_mtu_probing.orig");
    save_and_write(ctx, &sys_path, &orig_file, trimmed, "1");
}

/// `xr net up` 期间调优宿主机 `TCP` 参数：支持 `bbr` 时启用 `bbr`，放宽收发缓冲区上限至至少 `4 MiB`，并开启按需 `MTU` 黑洞探测。
pub(crate) fn tune_host_tcp(ctx: &NetCtx<'_>) {
    tune_congestion_control(ctx);
    tune_single_limit(ctx, "sys/net/core/rmem_max", "rmem_max.orig");
    tune_single_limit(ctx, "sys/net/core/wmem_max", "wmem_max.orig");
    tune_triple_limit(ctx, "sys/net/ipv4/tcp_rmem", "tcp_rmem.orig");
    tune_triple_limit(ctx, "sys/net/ipv4/tcp_wmem", "tcp_wmem.orig");
    tune_mtu_probing(ctx);
}

/// 恢复此前由 [`tune_host_tcp`] 改写的宿主机内核参数，并删除 `run/*.orig` 备份文件。
pub(crate) fn restore_host_tcp(ctx: &NetCtx<'_>) {
    let run = ctx.env.run_dir();
    for (orig_name, rel_sys) in HOST_SYSCTLS {
        let orig_file = run.join(orig_name);
        let Ok(raw) = fs::read_to_string(&orig_file) else {
            continue;
        };
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            ctx.sysw_run(&ctx.env.proc_dir.join(rel_sys), trimmed);
        }
        fsx::remove_logged(ctx.env, &orig_file);
    }
}
