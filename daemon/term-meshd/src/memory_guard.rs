//! Decides which pane to warn about, and which processes to pause, before
//! macOS runs out of swap and suspends the app or ends the login session.

mod runner;

pub(crate) use runner::{guard, start, Action};

use std::collections::{HashMap, HashSet};

/// `kern.memorystatus_vm_pressure_level` values.
const PRESSURE_WARN: u32 = 2;
const PRESSURE_CRITICAL: u32 = 4;

/// A pane below this share of RAM is not what is exhausting the machine.
const PANE_SHARE_OF_RAM: f64 = 0.25;
/// Pressure turns critical long before swap runs out, so a pause also needs
/// this much of RAM's size in swap. A used/total swap ratio cannot serve:
/// macOS grows the total with use, so the ratio is high on a healthy machine.
const PAUSE_SWAP_SHARE_OF_RAM: f64 = 0.5;
/// Processes below this share of their pane's total keep running.
const PROCESS_SHARE_OF_PANE: f64 = 0.1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SystemMemory {
    pub ram_bytes: u64,
    pub swap_used_bytes: u64,
    pub pressure_level: u32,
}

/// One process, with its footprint. Resident size is not used: it leaves out
/// compressed and swapped pages, so it shrinks as the machine runs out.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ProcessMemory {
    pub pid: u32,
    pub ppid: u32,
    pub session: u32,
    pub started_at: f64,
    pub footprint_bytes: u64,
    /// Not to be paused: already stopped, or resumed by the user.
    pub exempt: bool,
}

/// A pid with the start time that tells it from a later process with that pid.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ProcessId {
    pub pid: u32,
    pub started_at: f64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct PaneMemory {
    pub surface_id: String,
    pub footprint_bytes: u64,
    processes: Vec<ProcessMemory>,
    root_pid: u32,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Verdict {
    Ok,
    Warn {
        surface_id: String,
        footprint_bytes: u64,
    },
    Pause {
        surface_id: String,
        footprint_bytes: u64,
        processes: Vec<ProcessId>,
    },
}

/// Sum each pane's processes. `panes` pairs a surface id with the pid of the
/// process the daemon started in it. A process belongs to the pane it descends
/// from, or to the pane whose session it is in once its parent has exited.
pub fn pane_memory(panes: &[(String, u32)], processes: &[ProcessMemory]) -> Vec<PaneMemory> {
    let mut children: HashMap<u32, Vec<&ProcessMemory>> = HashMap::new();
    for process in processes {
        children.entry(process.ppid).or_default().push(process);
    }
    panes
        .iter()
        .map(|(surface_id, root_pid)| {
            let mut seen = HashSet::new();
            let mut members = Vec::new();
            let mut queue: Vec<&ProcessMemory> = processes
                .iter()
                .filter(|p| p.pid == *root_pid || p.session == *root_pid)
                .collect();
            while let Some(process) = queue.pop() {
                if !seen.insert(process.pid) {
                    continue;
                }
                members.push(*process);
                queue.extend(children.get(&process.pid).into_iter().flatten());
            }
            members.sort_by_key(|p| p.pid);
            PaneMemory {
                surface_id: surface_id.clone(),
                footprint_bytes: members.iter().map(|p| p.footprint_bytes).sum(),
                processes: members,
                root_pid: *root_pid,
            }
        })
        .collect()
}

pub fn judge(system: SystemMemory, panes: &[PaneMemory]) -> Verdict {
    let ram = system.ram_bytes as f64;
    if system.pressure_level < PRESSURE_WARN {
        return Verdict::Ok;
    }
    let mut heavy: Vec<&PaneMemory> = panes
        .iter()
        .filter(|pane| pane.footprint_bytes as f64 >= ram * PANE_SHARE_OF_RAM)
        .collect();
    heavy.sort_by_key(|pane| std::cmp::Reverse(pane.footprint_bytes));
    let Some(largest) = heavy.first() else {
        return Verdict::Ok;
    };
    let near_exhaustion = system.pressure_level >= PRESSURE_CRITICAL
        && system.swap_used_bytes as f64 >= ram * PAUSE_SWAP_SHARE_OF_RAM;
    if near_exhaustion {
        // A pane with nothing left to pause gives way to the next one.
        for pane in &heavy {
            let processes = processes_to_pause(pane);
            if !processes.is_empty() {
                return Verdict::Pause {
                    surface_id: pane.surface_id.clone(),
                    footprint_bytes: pane.footprint_bytes,
                    processes,
                };
            }
        }
    }
    Verdict::Warn {
        surface_id: largest.surface_id.clone(),
        footprint_bytes: largest.footprint_bytes,
    }
}

/// The pane's large processes, never its root: a paused shell or agent leaves
/// the pane with nothing that answers.
fn processes_to_pause(pane: &PaneMemory) -> Vec<ProcessId> {
    let floor = pane.footprint_bytes as f64 * PROCESS_SHARE_OF_PANE;
    pane.processes
        .iter()
        .filter(|p| p.pid != pane.root_pid && !p.exempt && p.footprint_bytes as f64 >= floor)
        .map(|p| ProcessId {
            pid: p.pid,
            started_at: p.started_at,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const GB: u64 = 1 << 30;

    fn process(pid: u32, ppid: u32, session: u32, gb: u64) -> ProcessMemory {
        ProcessMemory {
            pid,
            ppid,
            session,
            started_at: pid as f64,
            footprint_bytes: gb * GB,
            exempt: false,
        }
    }

    fn system(swap_gb: u64, pressure_level: u32) -> SystemMemory {
        SystemMemory {
            ram_bytes: 64 * GB,
            swap_used_bytes: swap_gb * GB,
            pressure_level,
        }
    }

    /// A shell running a test runner with four large workers, beside a pane
    /// with one small job.
    fn panes() -> Vec<PaneMemory> {
        pane_memory(
            &[("tests".into(), 10), ("other".into(), 20)],
            &[
                process(10, 1, 10, 0),
                process(11, 10, 10, 1),
                process(12, 11, 10, 14),
                process(13, 11, 10, 11),
                process(14, 11, 10, 10),
                process(15, 11, 10, 9),
                process(20, 1, 20, 0),
                process(21, 20, 20, 2),
            ],
        )
    }

    fn paused(verdict: Verdict) -> Vec<u32> {
        match verdict {
            Verdict::Pause { processes, .. } => processes.iter().map(|p| p.pid).collect(),
            other => panic!("expected a pause, got {other:?}"),
        }
    }

    #[test]
    fn workers_are_summed_into_their_pane() {
        let totals: Vec<u64> = panes().iter().map(|p| p.footprint_bytes / GB).collect();
        assert_eq!(totals, vec![45, 2]);
    }

    #[test]
    fn a_process_in_its_own_session_and_an_orphan_both_count() {
        let panes = pane_memory(
            &[("a".into(), 10)],
            &[
                process(10, 1, 10, 0),
                process(11, 10, 11, 3),
                process(12, 1, 10, 4),
                process(13, 12, 13, 5),
                process(99, 1, 99, 50),
            ],
        );
        assert_eq!(panes[0].footprint_bytes / GB, 12);
    }

    #[test]
    fn only_the_large_workers_of_the_largest_pane_are_paused() {
        assert_eq!(paused(judge(system(40, 4), &panes())), vec![12, 13, 14, 15]);
    }

    #[test]
    fn critical_pressure_with_little_swap_only_warns() {
        assert!(matches!(
            judge(system(6, 4), &panes()),
            Verdict::Warn { surface_id, .. } if surface_id == "tests"
        ));
    }

    #[test]
    fn a_full_swap_without_pressure_is_left_alone() {
        assert_eq!(judge(system(60, 1), &panes()), Verdict::Ok);
    }

    #[test]
    fn small_panes_are_not_blamed_for_memory_used_elsewhere() {
        let small = &panes()[1..];
        assert_eq!(judge(system(60, 4), small), Verdict::Ok);
    }

    #[test]
    fn a_job_the_user_stopped_is_not_paused() {
        let mut stopped = process(11, 10, 10, 30);
        stopped.exempt = true;
        let panes = pane_memory(
            &[("a".into(), 10)],
            &[process(10, 1, 10, 0), stopped, process(12, 10, 10, 8)],
        );
        assert_eq!(paused(judge(system(60, 4), &panes)), vec![12]);
    }

    #[test]
    fn a_pane_whose_memory_is_all_in_its_root_only_warns() {
        let panes = pane_memory(&[("a".into(), 10)], &[process(10, 1, 10, 40)]);
        assert!(matches!(judge(system(60, 4), &panes), Verdict::Warn { .. }));
    }

    #[test]
    fn the_next_pane_is_paused_once_the_largest_has_nothing_left() {
        let mut held = process(11, 10, 10, 30);
        held.exempt = true;
        let panes = pane_memory(
            &[("a".into(), 10), ("b".into(), 20)],
            &[
                process(10, 1, 10, 0),
                held,
                process(20, 1, 20, 0),
                process(21, 20, 20, 17),
            ],
        );
        assert_eq!(paused(judge(system(60, 4), &panes)), vec![21]);
    }
}
