//! 系统辅助：进程存活判定与信号、`getprop` 与开关机状态、唤醒锁、cgroup 迁移，以及基于锁文件的进程间互斥（`PathLock`）。

pub mod exec;
pub(crate) mod fsx;
pub(crate) mod spawn;
#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;
use std::time::Duration;

use rustix::process::{Pid, Signal, kill_process, test_kill_process};

use crate::env::Env;
use crate::log;
use crate::log::{FAILURES, note_failure};

/// 进程间互斥锁：以 `create_new`（`O_CREAT|O_EXCL`）原子创建的锁文件表示"已占用"，Drop 时删除。
///
/// 取代原来的 mkdir 目录锁（D11-B）：路径已存在（文件或旧版本留下的目录）即视为被占用，
/// 互斥、stale 判定与超时接管的语义与目录锁相同。
#[derive(Debug)]
pub(crate) struct PathLock {
    /// 锁文件路径。
    path: PathBuf,
}

/// 获取 [`PathLock`] 时的等待参数。
#[derive(Debug, Clone, Copy)]
pub(crate) struct LockWait {
    /// 最多等待的轮数；用完后强制接管。
    pub(crate) max_iters: u32,
    /// 每轮间隔（毫秒）。
    pub(crate) sleep_ms: u64,
    /// 是否按锁内记录的 pid 判断持有者已退出（已退出则立即清理并重试）。
    pub(crate) check_pid: bool,
}

impl PathLock {
    /// 获取锁：路径已被占用时按 `wait` 等待；持有者已退出（`check_pid`）时清理后重试；
    /// 等满 `max_iters` 轮后强制接管。总会返回（与原目录锁一致，不报错）。
    #[must_use]
    pub(crate) fn acquire(env: &Env, path: PathBuf, wait: LockWait) -> Self {
        if let Some(parent) = path.parent() {
            fsx::mkdirs_logged(env, parent);
        }
        let mut rounds = 0_u32;
        let held = loop {
            if let Ok(file) = create_lock_file(&path) {
                break Some(file);
            }
            if let Some(parent) = path.parent()
                && !parent.exists()
                && fs::create_dir_all(parent).is_err()
            {
                break None;
            }
            if wait.check_pid && lock_holder_dead(&path) {
                remove_lock_path(env, &path);
                continue;
            }
            if rounds >= wait.max_iters {
                break force_take_lock(env, &path);
            }
            thread::sleep(Duration::from_millis(wait.sleep_ms));
            rounds = rounds.saturating_add(1);
        };
        if wait.check_pid
            && let Some(mut file) = held
            && let Err(err) = writeln!(file, "{}", std::process::id())
        {
            fsx::record_failure(env, "write", &path, &err);
        }
        Self { path }
    }
}

/// 以 `create_new` 原子创建锁文件；路径已存在（文件或目录）时返回 `AlreadyExists`。
///
/// # Errors
///
/// 路径已存在或无法创建时返回对应的 `io::Error`。
fn create_lock_file(path: &Path) -> std::io::Result<File> {
    OpenOptions::new().write(true).create_new(true).open(path)
}

/// 锁内记录的持有者 pid 是否已不存在：锁文件读其内容，旧版本的目录锁读 `pid` 文件；
/// 读不到或不是合法 pid 时视为仍被持有。
fn lock_holder_dead(path: &Path) -> bool {
    let pid_file = if path.is_dir() {
        path.join("pid")
    } else {
        path.to_path_buf()
    };
    fs::read_to_string(pid_file)
        .ok()
        .and_then(|raw| raw.trim().parse::<i32>().ok())
        .and_then(Pid::from_raw)
        .is_some_and(|pid| test_kill_process(pid).is_err())
}

/// 删除锁路径：旧版本留下的目录锁递归删除，锁文件直接删除。失败时计数并记录。
fn remove_lock_path(env: &Env, path: &Path) {
    if path.is_dir() {
        fsx::remove_tree_logged(env, path);
    } else {
        fsx::remove_logged(env, path);
    }
}

/// 等待超时后强行接管：删掉旧锁再新建一次。新建失败时计数并记录，调用方照常继续（与原行为一致）。
fn force_take_lock(env: &Env, path: &Path) -> Option<File> {
    remove_lock_path(env, path);
    match create_lock_file(path) {
        Ok(file) => Some(file),
        Err(err) => {
            fsx::record_failure(env, "create_new", path, &err);
            None
        }
    }
}

impl Drop for PathLock {
    fn drop(&mut self) {
        if let Err(err) = fs::remove_file(&self.path)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            note_failure(&FAILURES.fs);
        }
    }
}

/// `/proc/<pid>/stat` 内容表明进程是僵尸（`Z`）或已死（`X`/`x`）时返回 true。
#[must_use]
pub(crate) fn is_zombie_stat(stat_content: &str) -> bool {
    stat_content.contains(") Z ") || stat_content.contains(") X ") || stat_content.contains(") x ")
}

/// `pid_str` 对应的进程存在且不是僵尸时返回 true。
///
/// 测试把 `proc_base` 指向假目录时，只要其中存在该 pid 目录（且 `stat` 不是僵尸）即视为在运行。
#[must_use]
pub(crate) fn is_pid_running(env: &Env, pid_str: &str) -> bool {
    let trimmed = pid_str.trim();
    if trimmed.is_empty() || !trimmed.bytes().all(|byte| byte.is_ascii_digit()) {
        return false;
    }
    let Ok(raw_pid) = trimmed.parse::<i32>() else {
        return false;
    };
    if raw_pid <= 0_i32 {
        return false;
    }
    if env.proc_base != Path::new("/proc") {
        let fake_dir = env.proc_base.join(trimmed);
        if fake_dir.is_dir() {
            if let Ok(st) = fs::read_to_string(fake_dir.join("stat"))
                && is_zombie_stat(&st)
            {
                return false;
            }
            return true;
        }
    }
    let Some(pid) = Pid::from_raw(raw_pid) else {
        return false;
    };
    if test_kill_process(pid).is_err() {
        return false;
    }
    let stat_path = PathBuf::from(format!("/proc/{raw_pid}/stat"));
    if let Ok(st) = fs::read_to_string(stat_path)
        && is_zombie_stat(&st)
    {
        return false;
    }
    true
}

/// 向进程发送信号，发送成功返回 true；pid 无法解析或进程已不存在时返回 false。
#[must_use]
pub(crate) fn send_signal(pid_str: &str, sig: Signal) -> bool {
    let Ok(raw_pid) = pid_str.trim().parse::<i32>() else {
        return false;
    };
    let Some(pid) = Pid::from_raw(raw_pid) else {
        return false;
    };
    kill_process(pid, sig).is_ok()
}

/// 发送信号；失败（进程已退出或无权限）时（调试开关打开）写调试日志，调用方照常继续。
pub(crate) fn send_signal_logged(env: &Env, pid_str: &str, sig: Signal) {
    if !send_signal(pid_str, sig) {
        log::dlog_env(
            env,
            "proc",
            &format!(
                "向 {} 发送 {sig:?} 未成功（进程可能已退出）",
                pid_str.trim()
            ),
        );
    }
}

/// 读取进程命令行，参数间的 NUL 换成空格；进程不存在或读取失败时返回 `None`。
#[must_use]
pub(crate) fn proc_cmdline(env: &Env, pid_str: &str) -> Option<String> {
    let trimmed = pid_str.trim();
    if trimmed.is_empty() {
        return None;
    }
    let p1 = env.proc_base.join(trimmed).join("cmdline");
    let bytes = fs::read(&p1)
        .or_else(|_| fs::read(format!("/proc/{trimmed}/cmdline")))
        .ok()?;
    let mapped: Vec<u8> = bytes
        .into_iter()
        .map(|byte| if byte == 0 { b' ' } else { byte })
        .collect();
    Some(String::from_utf8_lossy(&mapped).to_string())
}

/// 读取 Android 系统属性；`getprop` 无法执行时返回空串。
#[must_use]
pub(crate) fn getprop(name: &str) -> String {
    Command::new("getprop")
        .arg(name)
        .output()
        .ok()
        .map_or_default(|result| String::from_utf8_lossy(&result.stdout).trim().to_owned())
}

/// 用户 0 的凭据加密存储已解锁（`sys.user.0.ce_available` 为 `true`）时返回 true。
#[must_use]
pub(crate) fn ce_ready() -> bool {
    getprop("sys.user.0.ce_available") == "true"
}

/// 每 2 秒轮询一次，直到 `sys.boot_completed` 为 1。
pub(crate) fn wait_boot_completed() {
    while getprop("sys.boot_completed") != "1" {
        thread::sleep(Duration::from_secs(2));
    }
}

/// 系统正在关机时返回 true：`run/shutdown` 标记已存在，或 `sys.powerctl`、`sys.shutdown.requested` 非空（此时补写标记）。
#[must_use]
pub(crate) fn shutting_down(env: &Env) -> bool {
    let marker = env.run_dir().join("shutdown");
    if marker.is_file() {
        return true;
    }
    if !getprop("sys.powerctl").is_empty() || !getprop("sys.shutdown.requested").is_empty() {
        fsx::mkdirs_logged(env, env.run_dir());
        fsx::touch_logged(env, &marker);
        return true;
    }
    false
}

/// 每次关机只记一次"系统关机，服务随之停止"（以 `run/shutdown.noted` 去重）。
pub(crate) fn shutdown_note(env: &Env, module: &str) {
    let noted = env.run_dir().join("shutdown.noted");
    if noted.is_file() {
        return;
    }
    fsx::mkdirs_logged(env, env.run_dir());
    fsx::touch_logged(env, &noted);
    let module_name = if module.is_empty() { "daemon" } else { module };
    log::info(env, module_name, "系统关机，服务随之停止");
}

/// 申请内核唤醒锁 `xrouter`，阻止手机在虚拟机运行时深度睡眠。
pub(crate) fn wakelock_on(env: &Env) {
    wakelock_write(env, Path::new("/sys/power/wake_lock"));
}

/// 释放内核唤醒锁 `xrouter`。
pub(crate) fn wakelock_off(env: &Env) {
    wakelock_write(env, Path::new("/sys/power/wake_unlock"));
}

/// 向内核唤醒锁节点写入本模块的锁名。节点打不开（非 Android 或无权限）时静默跳过，与原行为一致；
/// 打开后写入失败则计数并记录。
fn wakelock_write(env: &Env, node: &Path) {
    if let Ok(mut file) = OpenOptions::new().write(true).open(node)
        && let Err(err) = writeln!(file, "xrouter")
    {
        fsx::record_failure(env, "write", node, &err);
    }
}

/// 文件存在时覆盖写入 `text`；文件不存在时返回 `None`（不创建）。
fn write_if_exists(path: &Path, text: &str) -> Option<std::io::Result<()>> {
    if !path.is_file() {
        return None;
    }
    Some(
        OpenOptions::new()
            .write(true)
            .truncate(true)
            .open(path)
            .and_then(|mut file| file.write_all(text.as_bytes())),
    )
}

/// 按优先级依次写入首个存在的控制文件，首次写入成功即停止；若存在但全部失败，记录最后一次错误。
fn write_first_existing(env: &Env, paths: &[PathBuf], text: &str) {
    let mut last_err: Option<(&Path, std::io::Error)> = None;
    for path in paths {
        match write_if_exists(path, text) {
            None => {}
            Some(Ok(())) => return,
            Some(Err(err)) => last_err = Some((path.as_path(), err)),
        }
    }
    if let Some((path, err)) = last_err {
        fsx::record_failure(env, "write", path, &err);
    }
}

/// 尽力写入已存在的控制文件：文件不存在时跳过（不同内核的节点不同，属正常情况）；
/// 存在但写入失败时计数并记录。
fn write_existing_logged(env: &Env, path: &Path, text: &str) {
    if let Some(Err(err)) = write_if_exists(path, text) {
        fsx::record_failure(env, "write", path, &err);
    }
}

/// 读取进程所在 cgroup 路径：优先 cgroup v2 的 `0::` 行，否则取第一行的路径字段。
#[must_use]
pub(crate) fn cgroup_path(env: &Env, pid_str: &str) -> Option<String> {
    let cg_file = env.proc_base.join(pid_str.trim()).join("cgroup");
    let content = fs::read_to_string(cg_file).ok()?;
    for line in content.lines() {
        if let Some(rest) = line.strip_prefix("0::") {
            return Some(rest.to_owned());
        }
        let mut parts = line.splitn(3, ':');
        let (_id, _ctrl, path) = (parts.next(), parts.next(), parts.next());
        if let Some(file_path) = path {
            return Some(file_path.to_owned());
        }
    }
    None
}

/// 进程位于应用 cgroup（`/apps/`、`uid_*/pid_*` 或 `SukiSU` 管理器相关路径）时返回 true。
#[must_use]
pub fn cgroup_in_apps(env: &Env, pid_str: &str) -> bool {
    let Some(cg) = cgroup_path(env, pid_str) else {
        return false;
    };
    cg.starts_with("/apps/")
        || cg.starts_with("apps/")
        || cg.contains("/apps/uid_")
        || cg.contains("suki")
        || is_uid_pid_cgroup(&cg)
}

/// cgroup 路径中存在相邻的 `uid_*`、`pid_*` 两段时返回 true。
fn is_uid_pid_cgroup(path: &str) -> bool {
    let segs: Vec<&str> = path.split('/').collect();
    for (idx, seg) in segs.iter().enumerate() {
        if seg.starts_with("uid_")
            && let Some(next) = segs.get(idx.saturating_add(1))
            && next.starts_with("pid_")
        {
            return true;
        }
    }
    false
}

/// 进程在运行时把它移出应用 cgroup 并调低 OOM 优先级，返回 true；pid 为空或进程不在时返回 false。
#[must_use]
pub fn cgroup_escape(env: &Env, pid_str: &str) -> bool {
    let trimmed = pid_str.trim();
    if trimmed.is_empty() || !is_pid_running(env, trimmed) {
        return false;
    }
    escape_pid(env, trimmed);
    true
}

/// 把已确认在运行的进程移出应用 cgroup，并调低其 OOM 优先级。
fn escape_pid(env: &Env, trimmed: &str) {
    escape_pid_with_dev(env, trimmed, Path::new("/dev"));
}

/// 把已确认在运行的进程移出应用 cgroup（v2 优先根组、其次 `system`，失败再退 `uid_0`；
/// `dev_root` 下各传统控制器按优先级只写首个可用节点，绝不降级到 `background`），并把 OOM 分数设为 -1000。
fn escape_pid_with_dev(env: &Env, trimmed: &str, dev_root: &Path) {
    let line = format!("{trimmed}\n");
    write_first_existing(
        env,
        &[
            env.cgroup_root.join("cgroup.procs"),
            env.cgroup_root.join("system/cgroup.procs"),
            env.cgroup_root.join("uid_0/cgroup.procs"),
        ],
        &line,
    );
    write_first_existing(env, &[dev_root.join("memcg/system/cgroup.procs")], &line);
    write_first_existing(
        env,
        &[
            dev_root.join("cpuset/cgroup.procs"),
            dev_root.join("cpuset/foreground/cgroup.procs"),
            dev_root.join("cpuset/system-background/cgroup.procs"),
        ],
        &line,
    );
    write_first_existing(
        env,
        &[
            dev_root.join("stune/cgroup.procs"),
            dev_root.join("stune/foreground/cgroup.procs"),
        ],
        &line,
    );
    let oom_path = env.proc_base.join(trimmed).join("oom_score_adj");
    write_existing_logged(env, &oom_path, "-1000\n");
}

/// 从 `/proc/<pid>/stat` 内容提取父进程 PID；进程处于僵尸或已死状态时返回 `None`。
fn parse_stat_ppid(stat_content: &str) -> Option<&str> {
    let (_, after_comm) = stat_content.rsplit_once(')')?;
    let mut fields = after_comm.split_ascii_whitespace();
    let state = fields.next()?;
    if matches!(state, "Z" | "X" | "x") {
        return None;
    }
    fields
        .next()
        .filter(|ppid| !ppid.is_empty() && ppid.bytes().all(|byte| byte.is_ascii_digit()))
}

/// 读取 `proc_base/<pid>/task/*/children` 中的直接子进程 PID；内核未提供 `children` 节点时返回 `None`。
fn direct_children_via_task(proc_base: &Path, pid: &str) -> Option<Vec<String>> {
    let entries = fs::read_dir(proc_base.join(pid).join("task")).ok()?;
    let mut found_node = false;
    let mut out = Vec::new();
    for ent in entries.flatten() {
        let Ok(text) = fs::read_to_string(ent.path().join("children")) else {
            continue;
        };
        found_node = true;
        for tok in text.split_ascii_whitespace() {
            if !tok.is_empty() && tok.bytes().all(|byte| byte.is_ascii_digit()) {
                out.push(tok.to_owned());
            }
        }
    }
    found_node.then_some(out)
}

/// 扫描 `proc_base/<pid>/stat` 构建"父进程 PID -> 直接子进程列表"映射（供无 `task/*/children` 的内核兜底）。
fn ppid_children_map(proc_base: &Path) -> BTreeMap<String, Vec<String>> {
    let mut map: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let Ok(entries) = fs::read_dir(proc_base) else {
        return map;
    };
    for ent in entries.flatten() {
        let name = ent.file_name().to_string_lossy().into_owned();
        if name.is_empty() || !name.bytes().all(|byte| byte.is_ascii_digit()) {
            continue;
        }
        if let Ok(stat) = fs::read_to_string(ent.path().join("stat"))
            && let Some(ppid) = parse_stat_ppid(&stat)
        {
            map.entry(ppid.to_owned()).or_default().push(name);
        }
    }
    map
}

/// 把候选后代 PID 登记到集合与队列中，排除根进程、已见项并限制总数不超过 64。
fn enqueue_descendants(
    root: &str,
    candidates: Vec<String>,
    found: &mut BTreeSet<String>,
    queue: &mut VecDeque<String>,
) {
    for pid in candidates {
        if found.len() >= 64 {
            break;
        }
        if pid != root && found.insert(pid.clone()) {
            queue.push_back(pid);
        }
    }
}

/// 收集 `root_pid` 的所有后代进程 PID（不含自身，按字典序去重，最多 64 个）。
///
/// 优先读 `proc_base/<pid>/task/*/children`；若内核未提供该节点则退回扫描 `proc_base/*/stat`。
#[must_use]
pub(crate) fn descendant_pids(env: &Env, root_pid: &str) -> Vec<String> {
    let trimmed = root_pid.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let first_level = direct_children_via_task(&env.proc_base, trimmed);
    let fallback = first_level
        .is_none()
        .then(|| ppid_children_map(&env.proc_base));
    let mut found = BTreeSet::new();
    let mut queue = VecDeque::new();
    let initial = first_level.unwrap_or_else(|| {
        fallback
            .as_ref()
            .and_then(|map| map.get(trimmed))
            .cloned()
            .unwrap_or_default()
    });
    enqueue_descendants(trimmed, initial, &mut found, &mut queue);
    while let Some(cur) = queue.pop_front() {
        let next = fallback.as_ref().map_or_else(
            || direct_children_via_task(&env.proc_base, &cur).unwrap_or_default(),
            |map| map.get(&cur).cloned().unwrap_or_default(),
        );
        enqueue_descendants(trimmed, next, &mut found, &mut queue);
    }
    found.into_iter().collect()
}
