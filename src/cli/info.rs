//! `status` / `logs`: read-only views of the state directory.

use std::fs;

use hyper::Method;

use crate::cli::{machine, notice};
use crate::kit::paths::Kit;
use crate::kit::units::{self, Unit};
use crate::kit::{gpu, http, pins, ports, shares};
use crate::ui::{Context, Result, bail, sanitize};

/// The forwards that gvproxy holds, as it reports them ("127.0.0.1:8080 -> 192.168.127.2:8080 ...").
fn listening(kit: &Kit) -> Option<String> {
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
    for u in [Unit::Krunkit, Unit::Gvproxy, Unit::Forwarder] {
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
        println!("listen : {}", listening(kit).unwrap_or_default());
    }
    match ports::rules(kit) {
        Ok(rules) => {
            for rule in rules {
                println!("ports  : {rule}");
            }
        }
        Err(e) => println!("ports  : {e}"),
    }
    // while the VM runs, what it was started with; otherwise what the next `up` will share
    let running = units::alive(kit, Unit::Krunkit).is_some();
    let shown = if running {
        shares::active(kit)
    } else {
        shares::configured(kit)
    };
    for s in shown {
        println!("share  : {} ({})", s.dir, s.label());
    }
    if machine::shares_pending(kit) {
        println!("share  : `share ls` differs; virtgpu-container down, then up to apply");
    }
    // the same for the GPU: what the running VM was started with, or what the next `up` uses
    let gpu = if running {
        gpu::active(kit)
    } else {
        gpu::configured(kit)
    };
    match gpu {
        Ok(gpu) => println!("gpu    : {}", gpu.describe()),
        Err(e) => println!("gpu    : {e}"),
    }
    if machine::gpu_pending(kit) {
        println!("gpu    : `gpu` differs; virtgpu-container down, then up to apply");
    }
    println!(
        "pins   : llama.cpp {}  virgl {}  libkrun {}  krunkit {}  FCOS {}",
        pins::short(pins::LLAMA_CPP_COMMIT),
        pins::short(pins::VIRGL_COMMIT),
        pins::LIBKRUN_TAG,
        pins::KRUNKIT_TAG,
        pins::FCOS_RELEASE
    );
    println!(
        "image  : {}:server-{} (also light-, full-) runs on the GPU",
        pins::LLAMA_CPP_IMAGE,
        pins::LLAMA_CPP_IMAGE_TAG
    );
    println!("version: {}", pins::VERSION);
    if let Some(message) = notice::message(kit) {
        println!("update : {message}");
    }
    println!(
        "sandbox: kit.sb per process (profiles in {})",
        kit.profiles_out().display()
    );
}

const IMAGE_TAG_USAGE: &str = "usage: virtgpu-container image-tag [server|light|full]";

/// `image-tag [kind]`: the tag of the llama.cpp project's image that this release pairs with,
/// for `ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)`. The project tags three kinds
/// of image per release; `server` is the default.
pub fn image_tag(args: &[String]) -> Result<String> {
    let kind = match args {
        [] => "server",
        [k] if matches!(k.as_str(), "server" | "light" | "full") => k.as_str(),
        _ => bail!("{IMAGE_TAG_USAGE}"),
    };
    Ok(format!("{kind}-{}", pins::LLAMA_CPP_IMAGE_TAG))
}

const LOGS: &[&str] = &[
    "console",
    "apir-virgl",
    "apir-ggml",
    "gvproxy",
    "krunkit",
    "krunkit.stderr",
    "forwarder",
];

/// `logs [name] [lines]`: the last `lines` (default 50) of a log.
pub fn logs(kit: &Kit, args: &[String]) -> Result<()> {
    if args.len() > 2 {
        bail!("usage: virtgpu-container logs [name] [lines]");
    }
    let name = args.first().map_or("console", String::as_str);
    if !LOGS.contains(&name) {
        bail!("logs: one of {}", LOGS.join(" "));
    }
    let lines: usize = match args.get(1) {
        Some(n) => n.parse().ctx(format!("logs: not a line count: {n}"))?,
        None => 50,
    };
    let path = kit.log_file(name);
    if !path.is_file() {
        bail!("no such log yet: {}", path.display());
    }
    let bytes = fs::read(&path).ctx(format!("reading {}", path.display()))?;
    let text = String::from_utf8_lossy(&bytes);
    let all: Vec<&str> = text.lines().collect();
    let start = all.len().saturating_sub(lines);
    for line in all.get(start..).unwrap_or_default() {
        println!("{}", sanitize(line));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn image_tag_names_the_kind_and_the_pinned_release() {
        let tag =
            |args: &[&str]| image_tag(&args.iter().map(|a| (*a).to_owned()).collect::<Vec<_>>());
        assert_eq!(
            tag(&[]).ok(),
            Some(format!("server-{}", pins::LLAMA_CPP_IMAGE_TAG))
        );
        assert_eq!(
            tag(&["full"]).ok(),
            Some(format!("full-{}", pins::LLAMA_CPP_IMAGE_TAG))
        );
        assert!(tag(&["server-cuda"]).is_err());
        assert!(tag(&["server", "light"]).is_err());
    }
}
