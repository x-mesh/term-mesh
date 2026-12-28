//! The commands a codex process runs in the background, read from `/proc`
//! on Linux and from libproc on macOS.
//!
//! codex starts each command as the leader of a new session; its own helpers
//! and MCP servers stay in its session. The app's local watcher tells them
//! apart the same way (`CodexPaneSessionDiscovery.execs`).

use crate::peer::layout::CodexExecChild;

/// One process in a [`ProcessTable`].
#[derive(Debug, Clone, PartialEq)]
pub struct ProcEntry {
    pub pid: u32,
    pub ppid: u32,
    pub session: u32,
    /// Unix seconds.
    pub started_at: f64,
    pub comm: String,
}

/// Every process, read in one pass, so several questions about the same
/// moment cost one walk of the process table.
#[derive(Debug, Default)]
pub struct ProcessTable {
    entries: Vec<ProcEntry>,
}

impl ProcessTable {
    pub fn scan() -> Self {
        Self {
            entries: platform::entries(),
        }
    }

    #[cfg(test)]
    pub fn from_entries(entries: Vec<ProcEntry>) -> Self {
        Self { entries }
    }

    pub fn entries(&self) -> &[ProcEntry] {
        &self.entries
    }

    pub fn children(&self, parent: u32) -> Vec<u32> {
        self.entries
            .iter()
            .filter(|e| e.ppid == parent)
            .map(|e| e.pid)
            .collect()
    }

    pub fn named(&self, name: &str) -> Vec<u32> {
        self.entries
            .iter()
            .filter(|e| e.comm == name)
            .map(|e| e.pid)
            .collect()
    }

    /// Children of `parent` that lead their own session. Only these have
    /// their argv read.
    pub fn session_leader_children(&self, parent: u32) -> Vec<CodexExecChild> {
        self.session_leaders_of(parent)
            .filter_map(|entry| {
                Some(CodexExecChild {
                    pid: entry.pid,
                    started_at: entry.started_at,
                    argv: platform::argv(entry.pid)?,
                })
            })
            .collect()
    }

    fn session_leaders_of(&self, parent: u32) -> impl Iterator<Item = &ProcEntry> {
        self.entries
            .iter()
            .filter(move |e| e.ppid == parent && e.session == e.pid)
    }
}

#[cfg(target_os = "macos")]
pub(crate) use platform::{bsd_info, started_at};

/// The fields of `/proc/<pid>/stat` this module reads.
#[cfg(any(target_os = "linux", test))]
#[derive(Debug, PartialEq, Eq)]
pub struct StatFields {
    pub comm: String,
    pub ppid: u32,
    pub session: u32,
    /// Clock ticks after boot.
    pub start_ticks: u64,
}

/// Parse `/proc/<pid>/stat`. The command name is in parentheses and may hold
/// spaces or parentheses itself, so the fields are counted from the last `)`.
#[cfg(any(target_os = "linux", test))]
pub fn parse_stat(stat: &str) -> Option<StatFields> {
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let comm = stat.get(open + 1..close)?.to_string();
    let rest = &stat[close + 1..];
    let fields: Vec<&str> = rest.split_whitespace().collect();
    // After the name: state(0) ppid(1) pgrp(2) session(3) ... starttime(19).
    Some(StatFields {
        comm,
        ppid: fields.get(1)?.parse().ok()?,
        session: fields.get(3)?.parse().ok()?,
        start_ticks: fields.get(19)?.parse().ok()?,
    })
}

#[cfg(target_os = "linux")]
mod platform {
    use super::{parse_stat, ProcEntry};

    pub fn entries() -> Vec<ProcEntry> {
        let (Some(boot), Some(ticks)) = (boot_time(), clock_ticks()) else {
            return Vec::new();
        };
        let Ok(dir) = std::fs::read_dir("/proc") else {
            return Vec::new();
        };
        dir.flatten()
            .filter_map(|entry| entry.file_name().to_str()?.parse::<u32>().ok())
            .filter_map(|pid| {
                let fields =
                    parse_stat(&std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)?;
                Some(ProcEntry {
                    pid,
                    ppid: fields.ppid,
                    session: fields.session,
                    started_at: boot as f64 + fields.start_ticks as f64 / ticks,
                    comm: fields.comm,
                })
            })
            .collect()
    }

    pub fn argv(pid: u32) -> Option<Vec<String>> {
        let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
        Some(
            cmdline
                .split(|byte| *byte == 0)
                .filter(|part| !part.is_empty())
                .map(|part| String::from_utf8_lossy(part).into_owned())
                .collect(),
        )
    }

    fn clock_ticks() -> Option<f64> {
        // SAFETY: sysconf has no preconditions.
        let ticks = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        (ticks > 0).then_some(ticks as f64)
    }

    fn boot_time() -> Option<u64> {
        std::fs::read_to_string("/proc/stat")
            .ok()?
            .lines()
            .find_map(|line| line.strip_prefix("btime ")?.trim().parse().ok())
    }
}

#[cfg(target_os = "macos")]
pub(crate) use platform::bsd_info;

#[cfg(target_os = "macos")]
mod platform {
    use super::ProcEntry;

    pub fn entries() -> Vec<ProcEntry> {
        all_pids()
            .into_iter()
            .filter_map(|pid| {
                let info = bsd_info(pid)?;
                // SAFETY: getsid has no preconditions; it fails for a pid
                // that is gone.
                let session = unsafe { libc::getsid(pid as libc::pid_t) };
                Some(ProcEntry {
                    pid,
                    ppid: info.pbi_ppid,
                    session: u32::try_from(session).unwrap_or(0),
                    started_at: started_at(&info),
                    comm: c_name(&info.pbi_comm),
                })
            })
            .collect()
    }

    /// The argument vector of KERN_PROCARGS2: argc, the executable path, then
    /// argc NUL-terminated strings, each run of separators padded with NULs.
    pub fn argv(pid: u32) -> Option<Vec<String>> {
        let data = crate::pane_tracker::macos_process_arguments(pid)?;
        let argc_len = std::mem::size_of::<libc::c_int>();
        let argc = libc::c_int::from_ne_bytes(data.get(..argc_len)?.try_into().ok()?);
        if !(0..=4096).contains(&argc) {
            return None;
        }
        let mut parts = data[argc_len..]
            .split(|byte| *byte == 0)
            .filter(|part| !part.is_empty());
        parts.next()?;
        Some(
            parts
                .take(argc as usize)
                .map(|part| String::from_utf8_lossy(part).into_owned())
                .collect(),
        )
    }

    fn all_pids() -> Vec<u32> {
        // SAFETY: a null buffer asks only for the count.
        let count = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
        if count <= 0 {
            return Vec::new();
        }
        // Headroom for processes started between the two calls.
        let capacity = count as usize + 64;
        let mut pids: Vec<libc::pid_t> = vec![0; capacity];
        // SAFETY: `pids` owns `capacity` writable entries; the call returns
        // how many it filled.
        let filled = unsafe {
            libc::proc_listallpids(
                pids.as_mut_ptr().cast(),
                (capacity * std::mem::size_of::<libc::pid_t>()) as libc::c_int,
            )
        };
        if filled <= 0 {
            return Vec::new();
        }
        pids.truncate((filled as usize).min(capacity));
        pids.into_iter()
            .filter_map(|pid| u32::try_from(pid).ok())
            .filter(|pid| *pid > 0)
            .collect()
    }

    pub(crate) fn started_at(info: &libc::proc_bsdinfo) -> f64 {
        info.pbi_start_tvsec as f64 + info.pbi_start_tvusec as f64 / 1e6
    }

    pub(crate) fn bsd_info(pid: u32) -> Option<libc::proc_bsdinfo> {
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        // SAFETY: an all-zero proc_bsdinfo is a valid value of the C struct.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        // SAFETY: `info` is `size` writable bytes of the struct this flavor fills.
        let written = unsafe {
            libc::proc_pidinfo(
                libc::c_int::try_from(pid).ok()?,
                libc::PROC_PIDTBSDINFO,
                0,
                (&mut info as *mut libc::proc_bsdinfo).cast(),
                size,
            )
        };
        (written == size).then_some(info)
    }

    fn c_name(raw: &[libc::c_char]) -> String {
        let bytes: Vec<u8> = raw
            .iter()
            .take_while(|c| **c != 0)
            .map(|c| *c as u8)
            .collect();
        String::from_utf8_lossy(&bytes).into_owned()
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
mod platform {
    use super::ProcEntry;

    pub fn entries() -> Vec<ProcEntry> {
        Vec::new()
    }

    pub fn argv(_pid: u32) -> Option<Vec<String>> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stat_fields_are_counted_from_the_last_parenthesis() {
        let stat = "4242 (sh -c (x)) S 4100 4242 4242 34817 4242 4194560 120 0 0 0 0 0 0 0 20 0 1 0 987654 2400000 300";
        assert_eq!(
            parse_stat(stat),
            Some(StatFields {
                comm: "sh -c (x)".to_string(),
                ppid: 4100,
                session: 4242,
                start_ticks: 987654
            })
        );
    }

    #[test]
    fn one_table_answers_children_names_and_session_leaders() {
        let entry = |pid, ppid, session, comm: &str| ProcEntry {
            pid,
            ppid,
            session,
            started_at: pid as f64,
            comm: comm.to_string(),
        };
        let table = ProcessTable::from_entries(vec![
            entry(10, 1, 10, "codex"),
            entry(11, 10, 11, "sh"),
            entry(12, 10, 10, "node"),
            entry(13, 11, 11, "sleep"),
        ]);
        assert_eq!(table.children(10), vec![11, 12]);
        assert_eq!(table.named("codex"), vec![10]);
        assert_eq!(
            table
                .session_leaders_of(10)
                .map(|e| e.pid)
                .collect::<Vec<_>>(),
            vec![11]
        );
    }

    #[test]
    fn a_truncated_stat_is_not_read() {
        assert_eq!(parse_stat("4242 (sh) S 4100"), None);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn every_direct_child_is_listed() {
        let mut child = std::process::Command::new("sleep")
            .arg("30")
            .spawn()
            .expect("sleep");
        let found = ProcessTable::scan().children(std::process::id());
        let pid = child.id();
        let _ = child.kill();
        let _ = child.wait();
        assert!(found.contains(&pid), "{found:?}");
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn a_child_in_a_session_of_its_own_is_found_and_one_in_ours_is_not() {
        use std::os::unix::process::CommandExt;
        let mut command = std::process::Command::new("sleep");
        command.arg("31");
        // SAFETY: setsid is async-signal-safe, as pre_exec requires.
        unsafe {
            command.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
        let mut leader = command.spawn().expect("sleep");
        let mut helper = std::process::Command::new("sleep")
            .arg("32")
            .spawn()
            .expect("sleep");
        std::thread::sleep(std::time::Duration::from_millis(200));
        let found = ProcessTable::scan().session_leader_children(std::process::id());
        let (leader_pid, helper_pid) = (leader.id(), helper.id());
        for child in [&mut leader, &mut helper] {
            let _ = child.kill();
            let _ = child.wait();
        }
        let leader_exec = found.iter().find(|exec| exec.pid == leader_pid);
        assert_eq!(
            leader_exec.map(|exec| exec.argv.clone()),
            Some(vec!["sleep".to_string(), "31".to_string()]),
            "{found:?}"
        );
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs_f64();
        assert!(
            (now - leader_exec.unwrap().started_at).abs() < 10.0,
            "{found:?}"
        );
        assert!(
            !found.iter().any(|exec| exec.pid == helper_pid),
            "{found:?}"
        );
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn a_process_is_found_by_its_command_name() {
        let mut child = std::process::Command::new("sleep")
            .arg("33")
            .spawn()
            .expect("sleep");
        let found = ProcessTable::scan().named("sleep");
        let pid = child.id();
        let _ = child.kill();
        let _ = child.wait();
        assert!(found.contains(&pid), "{found:?}");
    }
}
