//! The sandboxed units and how the CLI knows whether one is alive.
//!
//! A unit counts as alive only if
//!   1. run/<unit>.lock is flock'ed: the unit takes an exclusive lock on it before it starts
//!      (inside its sandbox) and hands the open file to its program, so the lock lives exactly as
//!      long as the process and is released by the kernel when it dies, however it dies, and
//!   2. the pid the CLI recorded in machine/<unit>.pid at launch still exists.
//!
//! The lock replaces comparing boot times (`kern.boottime` moves whenever the wall clock is
//! stepped) and the random nonce the unit used to echo back (pid reuse after a crash releases the
//! lock, so it cannot be mistaken for the unit). No `ps`: it cannot run in a sandbox. machine/ is
//! CLI-owned, so a kit process can at most make the CLI signal the pid the CLI itself recorded.

use std::fs;
use std::path::{Path, PathBuf};

use rustix::fs::{FlockOperation, flock};
use rustix::io::{Errno, FdFlags, fcntl_setfd};
use rustix::process::{Pid, Signal, kill_process, test_kill_process};

use crate::kit::paths::Kit;
use crate::ui::{Context, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unit {
    Gvproxy,
    Helper,
    Krunkit,
    Forwarder,
}

impl Unit {
    pub const ALL: [Unit; 4] = [Unit::Gvproxy, Unit::Helper, Unit::Krunkit, Unit::Forwarder];

    pub fn name(self) -> &'static str {
        match self {
            Unit::Gvproxy => "gvproxy",
            Unit::Helper => "helper",
            Unit::Krunkit => "krunkit",
            Unit::Forwarder => "forwarder",
        }
    }

    pub fn from_name(name: &str) -> Option<Unit> {
        Unit::ALL.into_iter().find(|u| u.name() == name)
    }

    /// The Seatbelt fragment appended to kit.sb for this unit.
    pub fn profile(self) -> &'static str {
        match self {
            Unit::Gvproxy => "gvproxy.sb",
            Unit::Helper => "helper.sb",
            Unit::Krunkit => "krunkit.sb",
            Unit::Forwarder => "forwarder.sb",
        }
    }

    /// The log the unit's stdout/stderr go to.
    pub fn log_name(self) -> &'static str {
        match self {
            Unit::Krunkit => "krunkit.stderr",
            other => other.name(),
        }
    }
}

/// "<pid>\n", written by the CLI at launch.
pub fn machine_pidfile(kit: &Kit, unit: Unit) -> PathBuf {
    kit.machine().join(format!("{}.pid", unit.name()))
}

/// Empty; held flock'ed by the unit for as long as it lives.
pub fn run_lockfile(kit: &Kit, unit: Unit) -> PathBuf {
    kit.run().join(format!("{}.lock", unit.name()))
}

/// Take an exclusive lock on `path`, inheritable by the programs this process execs. Blocks while
/// another process holds it: `up` checks beforehand, and `launch` kills a unit that does not
/// register in time.
pub fn lock_inheritable(path: &Path) -> Result<fs::File> {
    let f = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)
        .ctx(format!("opening {}", path.display()))?;
    flock(&f, FlockOperation::LockExclusive).ctx(format!("locking {}", path.display()))?;
    fcntl_setfd(&f, FdFlags::empty()).ctx("clearing close-on-exec")?;
    Ok(f)
}

/// Is `path` flock'ed by some process? (A lock taken here is released when the file is dropped.)
pub fn is_locked(path: &Path) -> bool {
    fs::File::open(path).is_ok_and(|f| {
        flock(&f, FlockOperation::NonBlockingLockExclusive) == Err(Errno::WOULDBLOCK)
    })
}

/// The pid of `unit` if it is alive (see the module comment).
pub fn alive(kit: &Kit, unit: Unit) -> Option<i32> {
    let pid: i32 = fs::read_to_string(machine_pidfile(kit, unit))
        .ok()?
        .trim()
        .parse()
        .ok()?;
    if !is_locked(&run_lockfile(kit, unit)) {
        return None;
    }
    test_kill_process(Pid::from_raw(pid)?).ok()?;
    Some(pid)
}

/// Signal `unit` if it is alive; forget its record otherwise.
pub fn signal(kit: &Kit, unit: Unit, sig: Signal) {
    match alive(kit, unit).and_then(Pid::from_raw) {
        Some(pid) => {
            let _ = kill_process(pid, sig);
        }
        None => {
            let _ = fs::remove_file(machine_pidfile(kit, unit));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unit_names() {
        for u in Unit::ALL {
            assert_eq!(Unit::from_name(u.name()), Some(u));
        }
        assert_eq!(Unit::from_name("bash"), None);
    }

    /// flock is per open file description, so a second handle in this very process stands in for
    /// another process: alive only while the lock is held.
    #[test]
    fn alive_needs_the_lock() {
        let state = std::env::temp_dir().join(format!("virtgpu-units-{}", std::process::id()));
        let _ = fs::remove_dir_all(&state);
        let kit = Kit {
            exe: PathBuf::from("/x/bin/virtgpu-container"),
            bundle: PathBuf::from("/x"),
            state: state.clone(),
        };
        let _ = fs::create_dir_all(kit.machine());
        let _ = fs::create_dir_all(kit.run());
        let pid = i32::try_from(std::process::id()).unwrap_or(1);
        let _ = fs::write(machine_pidfile(&kit, Unit::Helper), format!("{pid}\n"));
        assert_eq!(alive(&kit, Unit::Helper), None, "no lock file yet");

        let held = lock_inheritable(&run_lockfile(&kit, Unit::Helper));
        assert!(held.is_ok(), "{held:?}");
        assert_eq!(alive(&kit, Unit::Helper), Some(pid));

        drop(held);
        assert_eq!(alive(&kit, Unit::Helper), None, "lock released: dead");
        let _ = fs::remove_dir_all(&state);
    }
}
