//! `up` / `down` / `reset` / `ssh`: orchestration from the CLI (itself under cli.sb). Every kit
//! process is started through `sandbox::launch` under its own profile.

use std::fs;
use std::path::Path;
use std::process::Stdio;
use std::thread::sleep;
use std::time::{Duration, Instant};

use rustix::fs::{FlockOperation, flock};
use rustix::process::Signal;

use crate::cli::{guest, notice, setup, vmos};
use crate::kit::gpu::{self, Gpu};
use crate::kit::paths::Kit;
use crate::kit::sandbox::launch;
use crate::kit::units::{self, Unit};
use crate::kit::{pins, shares, ssh};
use crate::ui::{Context, Result, bail, log, sanitize, warn};

const UP_USAGE: &str = "usage: virtgpu-container up";
const SHARE_USAGE: &str = "usage: virtgpu-container share add DIR[:w] | share rm DIR | share ls";

fn require_bundle(kit: &Kit) -> Result<()> {
    for b in ["krunkit", "gvproxy"] {
        if !kit.bin(b).is_file() {
            bail!("bundle incomplete: {}", kit.bin(b).display());
        }
    }
    let fd = kit.share().join("krunkit/KRUN_EFI.silent.fd");
    if !fd.is_file() {
        bail!("firmware missing: {}", fd.display());
    }
    for l in ["libggml-virtgpu-backend.dylib", "libggml-metal.dylib"] {
        if !kit.lib(l).is_file() {
            bail!("ggml dylib missing: {}", kit.lib(l).display());
        }
    }
    if !kit.profile_src("kit.sb").is_file() {
        bail!(
            "sandbox profile missing: {}",
            kit.profile_src("kit.sb").display()
        );
    }
    Ok(())
}

/// libkrun's unixgram backend derives a second socket name from net.sock; keep well under the
/// 104-byte sun_path limit (libkrun issue #689 used to kill the vCPU thread silently).
fn check_socket_paths(kit: &Kit) -> Result<()> {
    for p in [
        kit.net_sock(),
        kit.gv_api_sock(),
        kit.podman_sock(),
        kit.krun_sock(),
        kit.ign_sock(),
        kit.ssh_vsock(),
        kit.tmp().join("krun-net-99999-0.sock"),
    ] {
        let len = p.as_os_str().len();
        if len >= 100 {
            bail!(
                "socket path too long ({len} >= 100): {} — set VIRTGPU_CONTAINER_STATE to a shorter directory",
                p.display()
            );
        }
    }
    Ok(())
}

fn is_socket(p: &Path) -> bool {
    use std::os::unix::fs::FileTypeExt;
    fs::metadata(p).is_ok_and(|m| m.file_type().is_socket())
}

/// Wait up to `tenths` × 0.1 s for a socket to appear.
fn wait_for_socket(p: &Path, tenths: u32) -> bool {
    for _ in 0..tenths {
        if is_socket(p) {
            return true;
        }
        sleep(Duration::from_millis(100));
    }
    false
}

fn tail(path: &Path, lines: usize) -> String {
    let text = fs::read_to_string(path).unwrap_or_default();
    let all: Vec<&str> = text.lines().collect();
    let start = all.len().saturating_sub(lines);
    sanitize(&all.get(start..).unwrap_or_default().join("\n"))
}

fn remove_run_files(kit: &Kit) {
    if let Ok(entries) = fs::read_dir(kit.run()) {
        for e in entries.flatten() {
            let p = e.path();
            if matches!(
                p.extension().and_then(|x| x.to_str()),
                Some("sock" | "lock")
            ) {
                let _ = fs::remove_file(p);
            }
        }
    }
}

fn rotate_logs(kit: &Kit) {
    for l in [
        "gvproxy",
        "krunkit",
        "krunkit.stderr",
        "forwarder",
        "console",
        "apir-virgl",
        "apir-ggml",
    ] {
        let f = kit.log_file(l);
        if fs::metadata(&f).is_ok_and(|m| m.len() > 0) {
            let _ = fs::rename(&f, kit.logs().join(format!("{l}.log.1")));
        }
    }
}

/// One `up` at a time: an exclusive flock on machine/up.lock, released when the process ends.
fn up_lock(kit: &Kit) -> Result<fs::File> {
    let f = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(kit.up_lock())
        .ctx("opening machine/up.lock")?;
    match flock(&f, FlockOperation::NonBlockingLockExclusive) {
        Ok(()) => Ok(f),
        Err(rustix::io::Errno::WOULDBLOCK) => bail!("another virtgpu-container up is running"),
        Err(e) => bail!(
            "could not take the up lock {}: {e}",
            kit.up_lock().display()
        ),
    }
}

fn wait_for_vm(kit: &Kit) -> Result<()> {
    log(
        "waiting for the guest (ssh over vsock, up to 240 s; console: virtgpu-container logs console)",
    );
    let deadline = Instant::now() + Duration::from_secs(240);
    while Instant::now() < deadline {
        if ssh::run(kit, &[], "true") {
            log("VM is up");
            return Ok(());
        }
        if units::alive(kit, Unit::Krunkit).is_none() {
            for f in ["krunkit.stderr", "krunkit", "console"] {
                let p = kit.log_file(f);
                if p.is_file() {
                    eprintln!("== {f}.log\n{}", tail(&p, 20));
                }
            }
            down(kit);
            bail!("krunkit exited");
        }
        sleep(Duration::from_secs(2));
    }
    down(kit);
    bail!("VM did not answer on ssh")
}

/// Stop everything and fail with `msg`.
fn abort<T>(kit: &Kit, msg: &str) -> Result<T> {
    down(kit);
    bail!("{msg}")
}

/// The VM disk must be free: the krunkit unit holds a lock on it for as long as it lives (see
/// kit::units), so a krunkit this CLI has lost track of (no pid record) is still detected here
/// and never gets a second VM started on the same disk.
fn require_disk_free(kit: &Kit) -> Result<()> {
    if units::is_locked(&kit.fcos_raw()) {
        bail!(
            "a VM is still using {} (a krunkit this CLI has no record of); stop it first (pgrep -fl krunkit)",
            kit.fcos_raw().display()
        );
    }
    Ok(())
}

pub const RESTART_TO_APPLY: &str = "virtgpu-container down, then up to apply";

/// The running VM was started with other shares than the user has configured since. virtio-fs
/// devices and krunkit's profile are fixed at start.
pub fn shares_pending(kit: &Kit) -> bool {
    units::alive(kit, Unit::Krunkit).is_some() && shares::configured(kit) != shares::active(kit)
}

/// The running VM was started with another choice of `gpu` than the user has made since. podman
/// reads its defaults when its API service starts.
pub fn gpu_pending(kit: &Kit) -> bool {
    units::alive(kit, Unit::Krunkit).is_some() && gpu::configured(kit).ok() != gpu::active(kit).ok()
}

/// `share add DIR[:w]` / `share rm DIR` / `share ls`.
pub fn share(kit: &Kit, args: &[String]) -> Result<()> {
    let (sub, arg) = (args.first().map(String::as_str), args.get(1));
    match (sub, arg, args.len()) {
        (Some("add"), Some(spec), 2) => {
            let s = shares::add(kit, spec)?;
            log(format!(
                "share: {} at {} in the VM ({})",
                s.dir,
                s.guest_path(),
                s.label()
            ));
            if shares_pending(kit) {
                log(format!("the VM is running: {RESTART_TO_APPLY}"));
            }
        }
        (Some("rm"), Some(dir), 2) => {
            shares::remove(kit, dir)?;
            log(format!("share: removed {dir}"));
            if shares_pending(kit) {
                log(format!("the VM is running: {RESTART_TO_APPLY}"));
            }
        }
        (Some("ls"), None, 1) => {
            for s in shares::configured(kit) {
                println!("{} ({})", s.dir, s.label());
            }
        }
        _ => bail!("{SHARE_USAGE}"),
    }
    Ok(())
}

pub fn up(kit: &Kit, args: &[String]) -> Result<()> {
    match args.first().map(String::as_str) {
        None => {}
        Some("-h" | "--help") => {
            println!("{UP_USAGE}");
            return Ok(());
        }
        Some(other) => bail!("up: unknown option {other}"),
    }
    require_bundle(kit)?;
    pins::check_overrides()?;
    check_socket_paths(kit)?;
    setup::ensure_identity(kit)?;
    let krunkit = units::alive(kit, Unit::Krunkit).is_some();
    let gvproxy = units::alive(kit, Unit::Gvproxy).is_some();
    if krunkit && gvproxy {
        log("already running");
        if shares_pending(kit) {
            log(format!(
                "the shares changed since it started: {RESTART_TO_APPLY}"
            ));
        }
        if gpu_pending(kit) {
            log(format!(
                "`gpu` changed since it started: {RESTART_TO_APPLY}"
            ));
        }
        return Ok(());
    }
    if krunkit || gvproxy {
        warn("partially running; stopping first");
        down(kit);
    }
    let _lock = up_lock(kit)?;
    let gpu = gpu::activate(kit)?;
    shares::activate(kit)?;
    rotate_logs(kit);
    remove_run_files(kit);
    if !kit.fcos_raw().is_file() {
        setup::write_ignition(kit)?;
        setup::prepare_disk(kit)?;
        let _ = fs::remove_file(kit.known_hosts());
    }
    // disk prepared but never booted: serve Ignition (again)
    let first = kit.firstboot_mark().is_file();
    start_vm(kit, first)?;
    if first {
        let _ = fs::remove_file(kit.firstboot_mark());
    }
    if let vmos::Outcome::Staged = vmos::sync(kit) {
        log("restarting the VM into the updated OS");
        down(kit);
        start_vm(kit, false)?;
    }
    // before anything else in the guest: until this is done, podman has the choice of the last start
    if guest::apply_gpu(kit, gpu) {
        if gpu == Gpu::OnRequest {
            log(format!("gpu: {}", gpu.describe()));
        }
    } else if gpu == Gpu::OnRequest {
        // not a warning: the VM may still hand the device to every container
        down(kit);
        bail!(
            "could not apply `gpu --on-request` in the VM, so the VM was stopped: its containers \
             might have got the GPU. Try `virtgpu-container up` again"
        );
    } else {
        warn("guest: could not give containers the GPU device");
    }
    guest::block_host_ips(kit);
    guest::mount_shares(kit);
    guest::install_backend(kit);
    log(format!("guest: {}", guest::summary(kit)));
    // the user's podman.socket comes up after boot
    if !wait_for_socket(&kit.podman_sock(), 300) {
        warn("podman.sock not forwarded yet (gvproxy log)");
    }
    if launch(kit, Unit::Forwarder, &[]).is_err() {
        warn("port forwarder did not start");
    }
    log(format!("API: {}", kit.socket_url()));
    log(format!(
        "next: export DOCKER_HOST=\"$(virtgpu-container socket)\"; docker run --rm \"{}:$(virtgpu-container image-tag)\" --list-devices",
        pins::LLAMA_CPP_IMAGE
    ));
    if let Some(message) = notice::message(kit) {
        warn(message);
    }
    Ok(())
}

/// gvproxy and krunkit (first boot: with Ignition served by this process), until the guest answers
/// on ssh.
fn start_vm(kit: &Kit, first: bool) -> Result<()> {
    const GV_FAIL: &str = "gvproxy did not start (it must be started from an unsandboxed shell: Seatbelt cannot be nested)";
    require_disk_free(kit)?;
    if launch(kit, Unit::Gvproxy, &[]).is_err() {
        return abort(kit, GV_FAIL);
    }
    if !wait_for_socket(&kit.net_sock(), 50) {
        eprintln!("{}", tail(&kit.log_file("gvproxy"), 5));
        return abort(kit, GV_FAIL);
    }
    if first {
        setup::serve_ignition(kit)?;
    }
    if launch(kit, Unit::Krunkit, if first { &["first"] } else { &[] }).is_err() {
        return abort(kit, "krunkit did not start");
    }
    wait_for_vm(kit)
}

/// `virtgpu-container update-vm`: what `up` does to the VM's OS, on a running VM; restarts it
/// (through `up`, which then finds the OS current) when an update was deployed.
pub fn update_vm(kit: &Kit) -> Result<()> {
    if units::alive(kit, Unit::Krunkit).is_none() {
        bail!("the VM is not running: virtgpu-container up (which updates its OS too)");
    }
    match vmos::sync(kit) {
        vmos::Outcome::Current => {
            log(format!(
                "the VM's OS is current (Fedora CoreOS {})",
                pins::FCOS_RELEASE
            ));
            Ok(())
        }
        vmos::Outcome::Kept => Ok(()),
        vmos::Outcome::Staged => {
            log("restarting the VM into the updated OS");
            down(kit);
            up(kit, &[])
        }
    }
}

/// Ask the guest to power off cleanly before anything is killed: the VM's filesystem (and the
/// rootless podman storage on it) must not see a dirty shutdown on every `down`.
fn guest_poweroff(kit: &Kit) {
    if units::alive(kit, Unit::Krunkit).is_none() {
        return;
    }
    if ssh::run(kit, &["-o", "ConnectTimeout=3"], "sudo systemctl poweroff") {
        for _ in 0..30 {
            if units::alive(kit, Unit::Krunkit).is_none() {
                log("guest powered off");
                return;
            }
            sleep(Duration::from_secs(1));
        }
        warn("guest did not power off within 30 s; stopping krunkit");
    }
}

const STOP_ORDER: [Unit; 3] = [Unit::Forwarder, Unit::Krunkit, Unit::Gvproxy];

pub fn down(kit: &Kit) {
    guest_poweroff(kit);
    for u in STOP_ORDER {
        units::signal(kit, u, Signal::TERM);
    }
    for _ in 0..5 {
        if units::alive(kit, Unit::Krunkit).is_none() && units::alive(kit, Unit::Gvproxy).is_none()
        {
            break;
        }
        sleep(Duration::from_secs(1));
    }
    for u in STOP_ORDER {
        units::signal(kit, u, Signal::KILL);
        let _ = fs::remove_file(units::machine_pidfile(kit, u));
    }
    remove_run_files(kit);
    log("stopped");
}

pub fn reset(kit: &Kit) -> Result<()> {
    down(kit);
    require_disk_free(kit)?;
    for p in [
        kit.fcos_raw(),
        kit.fcos_raw_part(),
        kit.ignition(),
        kit.known_hosts(),
        kit.firstboot_mark(),
    ] {
        let _ = fs::remove_file(p);
    }
    log(
        "machine wiped (FCOS download, ssh key, gvproxy token, shares and port rules kept); next 'virtgpu-container up' re-runs Ignition",
    );
    Ok(())
}

/// `virtgpu-container ssh [cmd]`: interactive or one command; exits with ssh's status.
pub fn ssh_cmd(kit: &Kit, args: &[String]) -> Result<i32> {
    let status = ssh::command(kit, &[])
        .args(args)
        .stdin(Stdio::inherit())
        .status()
        .ctx("/usr/bin/ssh")?;
    Ok(status.code().unwrap_or(1))
}
