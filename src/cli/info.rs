//! `status` / `logs`: read-only views of the state directory.

use std::fs;

use hyper::Method;

use crate::cli::notice;
use crate::kit::paths::Kit;
use crate::kit::units::{self, Unit};
use crate::kit::{http, pins, shares};
use crate::ui::{Context, Result, bail, sanitize};

/// Published ports as gvproxy reports them ("127.0.0.1:8080 -> 192.168.127.2:8080 ...").
fn published_ports(kit: &Kit) -> Option<String> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .ok()?;
    let (status, body) = rt
        .block_on(http::call(
            &kit.gv_api_sock(),
            Method::GET,
            "/services/forwarder/all",
            None,
        ))
        .ok()?;
    if !status.is_success() {
        return None;
    }
    let v: serde_json::Value = serde_json::from_slice(&body).ok()?;
    let ports: Vec<String> = v
        .as_array()?
        .iter()
        .filter_map(|e| {
            Some(format!(
                "{} -> {}",
                e.get("local")?.as_str()?,
                e.get("remote")?.as_str()?
            ))
        })
        .collect();
    Some(sanitize(&ports.join(" ")))
}

pub fn status(kit: &Kit) {
    println!("bundle : {}", kit.bundle.display());
    println!("state  : {}", kit.state.display());
    for u in [Unit::Krunkit, Unit::Gvproxy, Unit::Forwarder, Unit::Helper] {
        match units::alive(kit, u) {
            Some(pid) => println!("proc   : {} running (pid {pid})", u.name()),
            None => println!("proc   : {} stopped", u.name()),
        }
    }
    let avail = if kit.podman_sock().exists() {
        ""
    } else {
        "  (not available: virtgpu-container up)"
    };
    println!("api    : {}{avail}", kit.socket_url());
    if kit.gv_api_sock().exists() {
        println!("ports  : {}", published_ports(kit).unwrap_or_default());
    }
    for s in shares::read(kit) {
        println!("share  : /mnt/{} <- {} (ro)", s.name, s.dir);
    }
    println!(
        "pins   : llama.cpp {}  virgl {}  libkrun {}  krunkit {}  FCOS {}",
        pins::short(pins::LLAMA_CPP_COMMIT),
        pins::short(pins::VIRGL_COMMIT),
        pins::LIBKRUN_TAG,
        pins::KRUNKIT_TAG,
        pins::FCOS_RELEASE
    );
    println!("version: {}", pins::VERSION);
    if let Some(tag) = notice::newer_release(kit) {
        println!("update : {}", notice::message(&tag));
    }
    println!(
        "sandbox: kit.sb per process (profiles in {})",
        kit.profiles_out().display()
    );
}

const LOGS: &[&str] = &[
    "console",
    "apir-virgl",
    "apir-ggml",
    "gvproxy",
    "krunkit",
    "krunkit.stderr",
    "helper",
    "forwarder",
];

pub fn logs(kit: &Kit, args: &[String]) -> Result<()> {
    let name = args.first().map_or("console", String::as_str);
    if !LOGS.contains(&name) {
        bail!("logs: one of {}", LOGS.join(" "));
    }
    let path = kit.log_file(name);
    if !path.is_file() {
        bail!("no such log yet: {}", path.display());
    }
    let lines: usize = std::env::var("LINES_")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(50);
    let bytes = fs::read(&path).ctx(format!("reading {}", path.display()))?;
    let text = String::from_utf8_lossy(&bytes);
    let all: Vec<&str> = text.lines().collect();
    let start = all.len().saturating_sub(lines);
    for line in all.get(start..).unwrap_or_default() {
        println!("{}", sanitize(line));
    }
    Ok(())
}
