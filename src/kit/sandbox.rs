//! How every process ends up under Seatbelt.
//!
//!   virtgpu-container <cmd>                                   unsandboxed: creates the state tree
//!     └─ exec /usr/bin/sandbox-exec -f machine/profiles/cli.sb  virtgpu-container <cmd>  (the CLI)
//!          └─ launch(unit): spawn /usr/bin/sandbox-exec -f machine/profiles/<unit>.sb
//!                                  virtgpu-container --inner <unit>                      (a unit)
//!               └─ locks run/<unit>.lock, points stdout/stderr at its log, execs the kit
//!                  binary (gvproxy, krunkit) or `virtgpu-container --daemon ...`
//!
//! cli.sb lets /usr/bin/sandbox-exec start without the CLI's own sandbox (`with no-sandbox`), so
//! the kit profiles can still be applied. There is no way to run a unit without its profile:
//! `--inner` and `--daemon` refuse unless they are actually inside a sandbox.

use std::fs;
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::thread;
use std::time::Duration;

use rustix::process::{Pid, Signal, kill_process, test_kill_process};

use crate::kit::paths::Kit;
use crate::kit::profile;
use crate::kit::units::{self, Unit};
use crate::ui::{Context, Error, Result, bail};

const SANDBOX_EXEC: &str = "/usr/bin/sandbox-exec";
pub const CLI_SANDBOXED_ENV: &str = "VIRTGPU_CONTAINER_CLI_SANDBOXED";
pub const INNER_ENV: &str = "VIRTGPU_CONTAINER_INNER";

/// Is this process inside a Seatbelt sandbox? Nesting is impossible, so applying a trivial
/// profile fails with exactly "sandbox_apply: Operation not permitted" when we are.
pub fn in_sandbox() -> bool {
    match Command::new(SANDBOX_EXEC)
        .args(["-p", "(version 1)(allow default)", "/usr/bin/true"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .output()
    {
        Ok(out) if out.status.success() => false,
        Ok(out) => {
            String::from_utf8_lossy(&out.stderr).contains("sandbox_apply: Operation not permitted")
        }
        Err(_) => false,
    }
}

/// Re-execute this CLI under profiles/cli.sb (returns only on failure).
pub fn reexec_under_cli_profile(kit: &Kit, args: &[String]) -> Error {
    let profile = match profile::for_cli(kit) {
        Ok(p) => p,
        Err(e) => return e,
    };
    // the caller's working directory is usually unreadable under cli.sb (getcwd errors); PWD
    // must follow, or the shells ssh starts for ProxyCommand stat the old one (denied, logged)
    if let Err(e) = std::env::set_current_dir("/") {
        return Error(format!("cd /: {e}"));
    }
    let err = Command::new(SANDBOX_EXEC)
        .arg("-f")
        .arg(&profile)
        .arg("-D")
        .arg(format!("BUNDLE={}", kit.bundle.display()))
        .arg("-D")
        .arg(format!("STATE={}", kit.state.display()))
        .arg(&kit.exe)
        .args(args)
        .env(CLI_SANDBOXED_ENV, "1")
        .env("PWD", "/")
        .env("VIRTGPU_CONTAINER_STATE", &kit.state)
        .exec();
    Error(format!("{SANDBOX_EXEC}: {err}"))
}

/// Start `unit` in the background under its profile and record its pid. Returns once the unit
/// counts as alive (it holds run/<unit>.lock from inside its sandbox), or when it has failed.
pub fn launch(kit: &Kit, unit: Unit, args: &[&str]) -> Result<()> {
    let profile = profile::for_unit(kit, unit)?;
    let mut child = Command::new(SANDBOX_EXEC)
        .arg("-f")
        .arg(&profile)
        .arg("-D")
        .arg(format!("BUNDLE={}", kit.bundle.display()))
        .arg("-D")
        .arg(format!("STATE={}", kit.state.display()))
        .arg("-D")
        .arg(format!("MODELS={}", kit.models().display()))
        .arg(&kit.exe)
        .arg("--inner")
        .arg(unit.name())
        .args(args)
        .env(INNER_ENV, "1")
        .stdin(Stdio::null())
        .process_group(0) // not in the terminal's process group: ^C on `up` does not stop the VM
        .spawn()
        .ctx(format!("starting {}", unit.name()))?;
    let pid = i32::try_from(child.id()).ctx("pid out of range")?;
    fs::write(units::machine_pidfile(kit, unit), format!("{pid}\n")).ctx("writing the pid file")?;
    // reap the child when it exits, so a dead unit is never mistaken for a live one (zombie)
    thread::spawn(move || {
        let _ = child.wait();
    });
    for _ in 0..50 {
        if units::alive(kit, unit) == Some(pid) {
            return Ok(());
        }
        if Pid::from_raw(pid).is_none_or(|p| test_kill_process(p).is_err()) {
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
    // still there but never registered (e.g. blocked on a lock): do not leave it behind
    if let Some(p) = Pid::from_raw(pid) {
        let _ = kill_process(p, Signal::KILL);
    }
    bail!("{} did not start", unit.name())
}

/// `--inner` and `--daemon`: refuse anything that did not come through `launch` or is not
/// actually inside a sandbox.
pub fn inner_guard() -> Result<()> {
    if std::env::var(INNER_ENV).as_deref() != Ok("1") {
        bail!("internal command: started by virtgpu-container only");
    }
    if !in_sandbox() {
        bail!("internal command: not inside a sandbox; refusing to run");
    }
    Ok(())
}

/// Inside the unit's sandbox: take run/<unit>.lock (holding it is what makes the unit "alive"
/// for the CLI, see kit::units), then become the unit's program. krunkit additionally holds a
/// lock on the VM disk, so no second VM can ever be started on it.
pub fn run_unit(kit: &Kit, unit: Unit, first_boot: bool) -> Result<()> {
    inner_guard()?;
    let _lock = units::lock_inheritable(&units::run_lockfile(kit, unit))?;
    let _disk = if unit == Unit::Krunkit {
        Some(units::lock_inheritable(&kit.fcos_raw())?)
    } else {
        None
    };
    let log = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(kit.log_file(unit.log_name()))
        .ctx("opening the unit log")?;
    let err_log = log.try_clone().ctx("opening the unit log")?;
    let mut cmd = unit_command(kit, unit, first_boot)?;
    cmd.stdin(Stdio::null()).stdout(log).stderr(err_log);
    let err = cmd.exec();
    bail!("{}: {err}", unit.name())
}

fn unit_command(kit: &Kit, unit: Unit, first_boot: bool) -> Result<Command> {
    Ok(match unit {
        Unit::Gvproxy => {
            let mut c = Command::new(kit.bin("gvproxy"));
            c.arg("--listen")
                .arg(format!("unix://{}", kit.gv_api_sock().display()))
                .arg("--listen-vfkit")
                .arg(format!("unixgram://{}", kit.net_sock().display()))
                .arg("--api-token-file")
                .arg(kit.gv_token())
                .args(["--ssh-port", "-1"])
                .arg("--forward-sock")
                .arg(kit.podman_sock())
                .args(["--forward-dest", "/run/user/1000/podman/podman.sock"])
                .args(["--forward-user", "core"])
                .arg("--forward-identity")
                .arg(kit.ssh_key());
            c
        }
        Unit::Forwarder => {
            let mut c = Command::new(&kit.exe);
            c.args(["--daemon", "port-forwarder"])
                .arg(kit.podman_sock())
                .arg(kit.gv_api_sock())
                .arg(crate::kit::paths::VM_IP)
                .arg(kit.network_ports_file());
            c
        }
        Unit::Krunkit => krunkit_command(kit, first_boot)?,
    })
}

fn krunkit_command(kit: &Kit, first_boot: bool) -> Result<Command> {
    use crate::kit::pins;
    let mut c = Command::new(kit.bin("krunkit"));
    // APIR environment read by virglrenderer and libggml-virtgpu-backend inside krunkit
    // (llama.cpp docs/backend/VirtGPU/configuration.md). Transition mode: Venus capset -> APIR.
    c.env(
        "VIRGL_APIR_BACKEND_LIBRARY",
        kit.lib("libggml-virtgpu-backend.dylib"),
    )
    .env("VIRGL_ROUTE_VENUS_TO_APIR", "1")
    .env(
        "APIR_LLAMA_CPP_GGML_LIBRARY_PATH",
        kit.lib("libggml-metal.dylib"),
    )
    .env("APIR_LLAMA_CPP_GGML_LIBRARY_REG", "ggml_backend_metal_reg")
    .env("VIRGL_APIR_LOG_TO_FILE", kit.log_file("apir-virgl"))
    .env("APIR_LLAMA_CPP_LOG_TO_FILE", kit.log_file("apir-ggml"))
    .env("TMPDIR", kit.tmp());
    c.arg("--cpus")
        .arg(pins::machine_cpus()?.to_string())
        .arg("--memory")
        .arg(pins::machine_memory_mib()?.to_string())
        .arg("--firmware-path")
        .arg(kit.share().join("krunkit/KRUN_EFI.silent.fd"))
        .arg("--device")
        .arg(format!(
            "virtio-blk,path={},format=raw",
            kit.fcos_raw().display()
        ))
        .arg("--device")
        .arg(format!(
            "virtio-net,type=unixgram,path={},mac={},offloading=on,vfkitMagic=on",
            kit.net_sock().display(),
            crate::kit::paths::VM_MAC
        ))
        .arg("--device")
        .arg(format!(
            "virtio-fs,sharedDir={},mountTag=models",
            kit.models().display()
        ))
        .arg("--device")
        .arg(format!(
            "virtio-serial,logFilePath={}",
            kit.log_file("console").display()
        ));
    if first_boot {
        c.arg("--device").arg(format!(
            "virtio-vsock,port=1024,socketURL={}",
            kit.ign_sock().display()
        ));
    }
    // management ssh, see kit::ssh
    c.arg("--device").arg(format!(
        "virtio-vsock,port=22,socketURL={},connect",
        kit.ssh_vsock().display()
    ));
    for (i, s) in crate::kit::shares::active(kit).iter().enumerate() {
        // This process runs under krunkit's profile, which was given the shares, so it is the
        // first that can look at them: the CLI's profile sees nothing under /Users.
        if !std::path::Path::new(&s.dir).is_dir() {
            eprintln!("share: {} is not a directory here; not attached", s.dir);
            continue;
        }
        c.arg("--device").arg(format!(
            "virtio-fs,sharedDir={},mountTag={}",
            s.dir,
            crate::kit::shares::tag(i)
        ));
    }
    c.arg("--restful-uri")
        .arg(format!("unix://{}", kit.krun_sock().display()))
        .arg("--log-file")
        .arg(kit.log_file("krunkit"));
    Ok(c)
}
