//! The sandboxed units and their pid tokens.
//!
//! A unit counts as alive only if
//!   1. run/<unit>.pid is still flock'ed: the unit takes an exclusive lock on it before it starts
//!      (inside its sandbox) and hands the open file to its program, so the lock lives exactly as
//!      long as the process and is released by the kernel when it dies, however it dies,
//!   2. the file's content ("<pid> <nonce>", written by the unit under that lock) matches what the
//!      CLI recorded in machine/<unit>.pid at launch (an unrelated process that reused the pid
//!      cannot know the random nonce), and
//!   3. the pid still exists.
//!
//! The lock replaces comparing boot times: `kern.boottime` moves whenever the wall clock is
//! stepped (time sync, wake from sleep), which made every unit look dead. No `ps`: it cannot run
//! in a sandbox. machine/ is CLI-owned; run/ is kit-writable, so the CLI trusts run/ only as far
//! as it matches what it recorded itself.

use std::fs;
use std::io::{Read, Write};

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

/// Environment variable carrying the nonce from the CLI to the unit.
pub const TOKEN_ENV: &str = "VIRTGPU_CONTAINER_UNIT_TOKEN";

pub fn machine_pidfile(kit: &Kit, unit: Unit) -> std::path::PathBuf {
    kit.machine().join(format!("{}.pid", unit.name()))
}

pub fn run_pidfile(kit: &Kit, unit: Unit) -> std::path::PathBuf {
    kit.run().join(format!("{}.pid", unit.name()))
}

pub fn random_hex(bytes: usize) -> Result<String> {
    let mut buf = vec![0u8; bytes];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .ctx("reading /dev/urandom")?;
    Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
}

/// What the CLI records at launch, and what the unit writes about itself.
#[derive(Debug, PartialEq, Eq)]
pub struct Record {
    pub pid: i32,
    pub nonce: String,
}

impl Record {
    pub fn format(&self) -> String {
        format!("{} {}\n", self.pid, self.nonce)
    }

    pub fn parse(text: &str) -> Option<Record> {
        let mut it = text.split_whitespace();
        let pid = it.next()?.parse().ok()?;
        let nonce = it.next()?.to_owned();
        if it.next().is_some() || nonce.is_empty() {
            return None;
        }
        Some(Record { pid, nonce })
    }
}

/// Take an exclusive lock on `path`, inheritable by the programs this process execs. Blocks while
/// another process holds it: `up` checks beforehand, and `launch` kills a unit that does not
/// register in time.
pub fn lock_inheritable(path: &std::path::Path) -> Result<fs::File> {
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

/// Inside the unit's sandbox: lock run/<unit>.pid and record our pid and nonce in it. The returned
/// file must stay open (and is inherited by the unit's program) for the unit to count as alive.
pub fn register(kit: &Kit, unit: Unit, nonce: &str) -> Result<fs::File> {
    let mut f = lock_inheritable(&run_pidfile(kit, unit))?;
    let rec = Record {
        pid: i32::try_from(std::process::id()).ctx("pid out of range")?,
        nonce: nonce.to_owned(),
    };
    f.set_len(0)
        .and_then(|()| f.write_all(rec.format().as_bytes()))
        .ctx("writing run/ pid file")?;
    Ok(f)
}

/// Is `path` flock'ed by some process? (A lock taken here is released when the file is dropped.)
pub fn is_locked(path: &std::path::Path) -> bool {
    fs::File::open(path).is_ok_and(|f| {
        flock(&f, FlockOperation::NonBlockingLockExclusive) == Err(Errno::WOULDBLOCK)
    })
}

/// The pid of `unit` if it is alive (see the module comment).
pub fn alive(kit: &Kit, unit: Unit) -> Option<i32> {
    let rec = Record::parse(&fs::read_to_string(machine_pidfile(kit, unit)).ok()?)?;
    let run = run_pidfile(kit, unit);
    if !is_locked(&run) || Record::parse(&fs::read_to_string(run).ok()?)? != rec {
        return None;
    }
    test_kill_process(Pid::from_raw(rec.pid)?).ok()?;
    Some(rec.pid)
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
    use std::path::PathBuf;

    #[test]
    fn record_roundtrip() {
        let r = Record {
            pid: 42,
            nonce: "ab12".into(),
        };
        assert_eq!(Record::parse(&r.format()), Some(r));
        assert_eq!(Record::parse("42"), None);
        assert_eq!(Record::parse("42 ab extra"), None);
        assert_eq!(Record::parse("x ab"), None);
    }

    #[test]
    fn unit_names() {
        for u in Unit::ALL {
            assert_eq!(Unit::from_name(u.name()), Some(u));
        }
        assert_eq!(Unit::from_name("bash"), None);
    }

    /// flock is per open file description, so a second handle in this very process stands in for
    /// another process: alive only while the lock is held and the content matches our record.
    #[test]
    fn alive_needs_the_lock_and_a_matching_record() {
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
        let rec = Record {
            pid,
            nonce: "n0nce".into(),
        };
        let _ = fs::write(machine_pidfile(&kit, Unit::Helper), rec.format());
        assert_eq!(alive(&kit, Unit::Helper), None, "no run/ file yet");

        let held = register(&kit, Unit::Helper, "n0nce");
        assert!(held.is_ok(), "{held:?}");
        assert!(is_locked(&run_pidfile(&kit, Unit::Helper)));
        assert_eq!(alive(&kit, Unit::Helper), Some(pid));

        let _ = fs::write(machine_pidfile(&kit, Unit::Helper), "1 other\n");
        assert_eq!(alive(&kit, Unit::Helper), None, "record mismatch");
        let _ = fs::write(machine_pidfile(&kit, Unit::Helper), rec.format());

        drop(held);
        assert!(!is_locked(&run_pidfile(&kit, Unit::Helper)));
        assert_eq!(alive(&kit, Unit::Helper), None, "lock released: dead");
        let _ = fs::remove_dir_all(&state);
    }
}
