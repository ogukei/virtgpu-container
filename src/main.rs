//! virtgpu-container — GGML (llama.cpp) containers with Apple GPU acceleration, isolated in a VM.
#![forbid(unsafe_code)]

mod cli;
mod daemon;
mod kit;
mod ui;

use std::process::ExitCode;

use kit::paths::Kit;
use kit::pins;
use kit::sandbox::{self, CLI_SANDBOXED_ENV};
use kit::units::Unit;
use ui::{Result, bail};

const HELP: &str = "\
virtgpu-container — GGML (llama.cpp) containers with Apple GPU acceleration, isolated in a VM.
Starts a Fedora CoreOS VM under krunkit with the GGML APIR backend on the host side and gives
your own docker / podman CLI a Docker-compatible API socket. Everything the kit writes goes
under one state directory.

  virtgpu-container up                       start the VM
  virtgpu-container down                     stop the VM (clean guest power-off)
  virtgpu-container status                   processes, listening ports, port rules, shares, gpu, pins
  virtgpu-container socket                   print the API URL (plain string), e.g.
                                               export DOCKER_HOST=\"$(virtgpu-container socket)\"
                                               docker context create virtgpu-container --docker \"host=$(virtgpu-container socket)\"
  virtgpu-container image-tag [KIND]         print the tag of the llama.cpp project's image that runs on
                                             the GPU with this version (KIND: server, light or full), e.g.
                                               docker run --rm \"ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)\" --list-devices

  virtgpu-container share add DIR[:w]        let the VM use DIR, under /mnt/share (read-only unless :w)
  virtgpu-container share rm DIR             stop sharing DIR
  virtgpu-container share ls                 list the shared directories

  virtgpu-container ports                    list the rules for published ports (at first '127.0.0.1:*':
                                             every port a container publishes, for this Mac only)
  virtgpu-container ports --publish ADDRESS:PORT
                                             add a rule: 0.0.0.0:8080 lets other machines reach port 8080,
                                             127.0.0.1:8080 this Mac alone
  virtgpu-container ports --unpublish ADDRESS:PORT
                                             remove a rule; a port that no rule covers is not published

  virtgpu-container gpu                      print which containers get the GPU (at first 'all')
  virtgpu-container gpu --on-request         only a container started with --device /dev/dri gets the GPU,
                                             so one that runs what it is told to can be kept off it
  virtgpu-container gpu --all                every container gets the GPU

  virtgpu-container update-vm                update the VM's OS to the version this release ships (up does it too)
  virtgpu-container reset                    wipe the VM disk (Ignition runs again on the next up)
  virtgpu-container ssh [cmd]                ssh into the VM as core
  virtgpu-container logs [name] [lines]      tail a log (console, apir-virgl, apir-ggml, gvproxy, krunkit, forwarder)
  virtgpu-container --version                print the version";

fn run() -> Result<ExitCode> {
    if rustix::process::geteuid().is_root() {
        bail!("refusing to run as root");
    }
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map_or("help", String::as_str);
    let rest = args.get(1..).unwrap_or_default();

    match cmd {
        "help" | "-h" | "--help" => {
            println!("{HELP}");
            return Ok(ExitCode::SUCCESS);
        }
        "--version" | "version" => {
            println!("virtgpu-container {}", pins::VERSION);
            return Ok(ExitCode::SUCCESS);
        }
        "image-tag" => {
            println!("{}", cli::info::image_tag(rest)?);
            return Ok(ExitCode::SUCCESS);
        }
        // internal: inside a unit's sandbox (never re-executed under cli.sb, no state creation)
        "--inner" => {
            let kit = Kit::locate(false)?;
            let unit = rest
                .first()
                .and_then(|n| Unit::from_name(n))
                .ok_or_else(|| ui::Error("--inner: unknown unit".into()))?;
            let first_boot = rest.get(1).is_some_and(|a| a == "first");
            sandbox::run_unit(&kit, unit, first_boot)?;
            return Ok(ExitCode::SUCCESS);
        }
        "--daemon" => {
            daemon::main(rest)?;
            return Ok(ExitCode::SUCCESS);
        }
        _ => {}
    }

    let kit = Kit::locate(true)?;
    if cmd == "socket" {
        println!("{}", kit.socket_url());
        return Ok(ExitCode::SUCCESS);
    }
    if !matches!(
        cmd,
        "up" | "down"
            | "status"
            | "share"
            | "ports"
            | "gpu"
            | "update-vm"
            | "reset"
            | "ssh"
            | "logs"
    ) {
        bail!("unknown command: {cmd} (try: virtgpu-container help)");
    }
    // the CLI runs under its own Seatbelt profile (profiles/cli.sb): re-execute under it
    if std::env::var(CLI_SANDBOXED_ENV).as_deref() != Ok("1") {
        return Err(sandbox::reexec_under_cli_profile(&kit, &args));
    }
    match cmd {
        "up" => cli::machine::up(&kit, rest)?,
        "down" => cli::machine::down(&kit),
        "update-vm" => cli::machine::update_vm(&kit)?,
        "reset" => cli::machine::reset(&kit)?,
        "status" => cli::info::status(&kit),
        "share" => cli::machine::share(&kit, rest)?,
        "ports" => cli::ports::ports(&kit, rest)?,
        "gpu" => cli::gpu::gpu(&kit, rest)?,
        "logs" => cli::info::logs(&kit, rest)?,
        "ssh" => {
            let code = cli::machine::ssh_cmd(&kit, rest)?;
            return Ok(ExitCode::from(u8::try_from(code).unwrap_or(1)));
        }
        _ => bail!("unknown command: {cmd} (try: virtgpu-container help)"),
    }
    Ok(ExitCode::SUCCESS)
}

fn main() -> ExitCode {
    match run() {
        Ok(code) => code,
        Err(e) => {
            ui::print_error(e);
            ExitCode::FAILURE
        }
    }
}
