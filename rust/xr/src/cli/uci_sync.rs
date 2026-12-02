//! 客机 `OpenWrt` `UCI` `OpenVPN` 配置反向对账：把 `LuCI` 新增、修改、启停或删除的配置同步回手机 `config/vpn/`。

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use crate::cli::vpn_cfg::{valid_profile_id, vpn_migrate_legacy, vpn_mirror_legacy};
use crate::env::Env;
use crate::log;
use crate::sys::fsx;
use crate::sys::{LockWait, PathLock};
use crate::vm;
use crate::vm::vpn_sync_host;

#[cfg(test)]
mod tests;

/// 获取 `VPN` 配置读写的跨进程互斥锁 `run/.vpn.lock`（最多等待约 5 秒）。
#[must_use]
pub(crate) fn acquire_lock(env: &Env) -> PathLock {
    PathLock::acquire(
        env,
        env.run_dir().join(".vpn.lock"),
        LockWait {
            max_iters: 50,
            sleep_ms: 100,
            check_pid: true,
        },
    )
}

/// 虚拟机运行中、手机侧无未确认的下发命令且客机 `openvpn.uci` 版本较新时，返回 `(版本号, 全文)`。
fn pending_guest_uci(env: &Env) -> Option<(String, String)> {
    if !vm::running(env) {
        return None;
    }
    let run = env.run_dir();
    let guest_dir = run.join("guest/guest");
    let host_dir = run.join("guest/host");
    let cmd = fs::read_to_string(host_dir.join("openvpn.cmd")).unwrap_or_default();
    let ack = fs::read_to_string(guest_dir.join("openvpn.ack")).unwrap_or_default();
    if !cmd.trim().is_empty() && cmd.trim() != ack.trim() {
        return None;
    }
    let body = fs::read_to_string(guest_dir.join("openvpn.uci")).ok()?;
    let rev = body.lines().next()?.strip_prefix("rev=")?.trim().to_owned();
    if rev.is_empty() {
        return None;
    }
    let done = fs::read_to_string(run.join("vpn.guest_rev")).unwrap_or_default();
    (done.trim() != rev).then_some((rev, body))
}

/// 解析 `openvpn.uci` 正文（跳过首行 `rev=`），返回合法配置编号到启用状态的有序表。
fn parse_entries(body: &str) -> BTreeMap<String, bool> {
    let mut map = BTreeMap::new();
    for line in body.lines().skip(1) {
        let mut parts = line.split('|');
        let id = parts.next().unwrap_or("").trim();
        let en = parts.next().unwrap_or("0").trim() == "1";
        if valid_profile_id(id) {
            let _prev: Option<bool> = map.insert(id.to_owned(), en);
        }
    }
    map
}

/// 删除 `config/vpn/` 中已不在客机清单 `entries` 内的配置，有改动时返回 true。
fn prune_removed(env: &Env, vpn_dir: &Path, entries: &BTreeMap<String, bool>) -> bool {
    let Ok(rd) = fs::read_dir(vpn_dir) else {
        return false;
    };
    let mut changed = false;
    for ent in rd.flatten() {
        let path = ent.path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("ovpn") {
            continue;
        }
        let Some(stem) = path.file_stem().and_then(|os_str| os_str.to_str()) else {
            continue;
        };
        if valid_profile_id(stem) && !entries.contains_key(stem) {
            fsx::remove_logged(env, &path);
            fsx::remove_logged(env, vpn_dir.join(format!("{stem}.name")));
            fsx::remove_logged(env, vpn_dir.join(format!("{stem}.enabled")));
            changed = true;
        }
    }
    changed
}

/// 把客机导出的单份配置 `id`（启用状态 `enabled`）同步到手机 `config/vpn/`，有实际改动时返回 true。
fn sync_entry(env: &Env, vpn_dir: &Path, guest_vpn: &Path, id: &str, enabled: bool) -> bool {
    let src = guest_vpn.join(format!("{id}.ovpn"));
    let Ok(bytes) = fs::read(&src) else {
        return false;
    };
    if bytes.is_empty() {
        return false;
    }
    let mut changed = false;
    let dst = vpn_dir.join(format!("{id}.ovpn"));
    if fs::read(&dst).ok().as_deref() != Some(bytes.as_slice()) {
        fsx::write_logged(env, &dst, &bytes);
        #[cfg(unix)]
        {
            fsx::chmod_logged(env, &dst, 0o600);
        }
        changed = true;
    }
    let name_file = vpn_dir.join(format!("{id}.name"));
    if !name_file.is_file() {
        fsx::write_logged(env, name_file, format!("{id}\n"));
        changed = true;
    }
    let en_file = vpn_dir.join(format!("{id}.enabled"));
    let want = if enabled { "1\n" } else { "0\n" };
    if fs::read_to_string(&en_file).map_or(true, |cur| cur.trim() != want.trim()) {
        fsx::write_logged(env, en_file, want);
        changed = true;
    }
    changed
}

/// 若客机上报了更新的 `openvpn.uci` 快照且手机侧没有待确认命令，把 `LuCI` 侧的新增/修改/启停/删除同步回手机。
pub(crate) fn pull_guest_vpn(env: &Env) {
    if pending_guest_uci(env).is_none() {
        return;
    }
    let _guard = acquire_lock(env);
    let Some((rev, body)) = pending_guest_uci(env) else {
        return;
    };
    vpn_migrate_legacy(env);
    let entries = parse_entries(&body);
    let vpn_dir = env.vpn_dir();
    if !entries.is_empty() || vpn_dir.is_dir() {
        fsx::mkdirs_logged(env, env.xr_data.join("config"));
        fsx::mkdirs_logged(env, &vpn_dir);
        let mut changed = prune_removed(env, &vpn_dir, &entries);
        let guest_vpn = env.run_dir().join("guest/guest/vpn");
        for (id, &en) in &entries {
            if sync_entry(env, &vpn_dir, &guest_vpn, id, en) {
                changed = true;
            }
        }
        if changed {
            vpn_mirror_legacy(env);
            let _synced: Option<bool> = vpn_sync_host(env);
            log::info(env, "vpn", "已同步 OpenWrt 侧 OpenVPN 配置变更");
        }
    }
    fsx::write_logged(env, env.run_dir().join("vpn.guest_rev"), format!("{rev}\n"));
}
