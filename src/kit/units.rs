//! The sandboxed units and their pid tokens.
//!
//! A unit counts as alive only if
//!   1. machine/<unit>.pid ("<pid> <boot-sec> <nonce>", written by the CLI at launch) names the
//!      current boot (a pid from before a reboot is never mistaken for a live unit),
//!   2. run/<unit>.pid ("<pid> <nonce>", written by the unit itself inside its sandbox) carries the
//!      same pid and the same random nonce (an unrelated process that reused the pid cannot know
//!      it), and
//!   3. the pid still exists.
//!
//! No `ps`: it cannot run in a sandbox. machine/ is CLI-owned; run/ is kit-writable, so the CLI
//! trusts run/ only as far as it matches what it recorded itself.

use std::fs;
use std::io::Read;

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

/// Seconds since the epoch at which this Mac booted.
#[cfg(target_os = "macos")]
pub fn boot_time() -> Option<i64> {
    use sysctl::{CtlValue, Sysctl};
    let value = sysctl::Ctl::new("kern.boottime").ok()?.value().ok()?;
    match value {
        // struct timeval { time_t tv_sec; suseconds_t tv_usec; }: tv_sec is the first 8 bytes
        CtlValue::Struct(bytes) => {
            let sec: [u8; 8] = bytes.get(..8)?.try_into().ok()?;
            Some(i64::from_ne_bytes(sec))
        }
        _ => None,
    }
}

/// Linux (tests and development only): `btime` from /proc/stat.
#[cfg(not(target_os = "macos"))]
pub fn boot_time() -> Option<i64> {
    let stat = fs::read_to_string("/proc/stat").ok()?;
    stat.lines()
        .find_map(|l| l.strip_prefix("btime "))
        .and_then(|v| v.trim().parse().ok())
}

pub fn random_hex(bytes: usize) -> Result<String> {
    let mut buf = vec![0u8; bytes];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .ctx("reading /dev/urandom")?;
    Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
}

/// What the CLI records at launch.
#[derive(Debug, PartialEq, Eq)]
pub struct Record {
    pub pid: i32,
    pub boot: i64,
    pub nonce: String,
}

impl Record {
    pub fn format(&self) -> String {
        format!("{} {} {}\n", self.pid, self.boot, self.nonce)
    }

    pub fn parse(text: &str) -> Option<Record> {
        let mut it = text.split_whitespace();
        let pid = it.next()?.parse().ok()?;
        let boot = it.next()?.parse().ok()?;
        let nonce = it.next()?.to_owned();
        if it.next().is_some() || nonce.is_empty() {
            return None;
        }
        Some(Record { pid, boot, nonce })
    }
}

/// What the unit writes about itself.
pub fn format_inner(pid: u32, nonce: &str) -> String {
    format!("{pid} {nonce}\n")
}

fn inner_matches(text: &str, rec: &Record) -> bool {
    let mut it = text.split_whitespace();
    it.next().and_then(|p| p.parse::<i32>().ok()) == Some(rec.pid)
        && it.next() == Some(rec.nonce.as_str())
        && it.next().is_none()
}

/// The pid of `unit` if it is alive (see the module comment).
pub fn alive(kit: &Kit, unit: Unit) -> Option<i32> {
    let rec = Record::parse(&fs::read_to_string(machine_pidfile(kit, unit)).ok()?)?;
    if Some(rec.boot) != boot_time() {
        return None;
    }
    if !inner_matches(&fs::read_to_string(run_pidfile(kit, unit)).ok()?, &rec) {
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

    #[test]
    fn record_roundtrip() {
        let r = Record {
            pid: 42,
            boot: 1_700_000_000,
            nonce: "ab12".into(),
        };
        assert_eq!(Record::parse(&r.format()), Some(r));
        assert_eq!(Record::parse("42 1700000000"), None);
        assert_eq!(Record::parse("42 1700000000 ab extra"), None);
    }

    #[test]
    fn inner_must_match_pid_and_nonce() {
        let r = Record {
            pid: 42,
            boot: 1,
            nonce: "ab12".into(),
        };
        assert!(inner_matches(&format_inner(42, "ab12"), &r));
        assert!(!inner_matches("42\n", &r));
        assert!(!inner_matches("42 other\n", &r));
        assert!(!inner_matches("43 ab12\n", &r));
    }

    #[test]
    fn unit_names() {
        for u in Unit::ALL {
            assert_eq!(Unit::from_name(u.name()), Some(u));
        }
        assert_eq!(Unit::from_name("bash"), None);
    }
}
