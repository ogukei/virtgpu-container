// Embed the pins from VERSIONS (bash syntax) as constants. VERSIONS is evaluated by bash itself
// with an empty environment, so `${X:-default}` / `${X:0:8}` keep their shell meaning and nothing
// from the build machine's environment leaks into the pins. Runtime never reads VERSIONS.
use std::error::Error;
use std::fmt::Write as _;
use std::path::PathBuf;
use std::process::Command;

const STRINGS: &[&str] = &[
    "LLAMA_CPP_COMMIT",
    "VIRGL_COMMIT",
    "LIBKRUN_TAG",
    "KRUNKIT_TAG",
    "FCOS_RELEASE",
    "FCOS_RAW_GZ_SHA256",
    "FCOS_IMAGE",
    "FCOS_IMAGE_DIGEST",
    "GUEST_IMAGE_NAME",
    "GUEST_IMAGE_TAG",
];
const NUMBERS: &[&str] = &["MACHINE_CPUS", "MACHINE_MEMORY_MIB", "MACHINE_DISK_GIB"];

fn main() -> Result<(), Box<dyn Error>> {
    println!("cargo:rerun-if-changed=VERSIONS");
    println!("cargo:rerun-if-env-changed=VIRTGPU_CONTAINER_VERSION");

    let names: Vec<&str> = STRINGS.iter().chain(NUMBERS.iter()).copied().collect();
    let script = format!(
        "set -eu; source \"$1\"; printf '%s\\0' {}",
        names
            .iter()
            .map(|n| format!("\"${n}\""))
            .collect::<Vec<_>>()
            .join(" ")
    );
    let out = Command::new("/bin/bash")
        .env_clear()
        .arg("-c")
        .arg(&script)
        .arg("bash")
        .arg("VERSIONS")
        .output()?;
    if !out.status.success() {
        return Err(format!(
            "evaluating VERSIONS failed: {}",
            String::from_utf8_lossy(&out.stderr)
        )
        .into());
    }
    let text = String::from_utf8(out.stdout)?;
    let values: Vec<&str> = text.split('\0').collect();

    let mut code = String::new();
    for (i, name) in names.iter().enumerate() {
        let value = values.get(i).copied().unwrap_or_default();
        if value.is_empty() {
            return Err(format!("VERSIONS: {name} is empty").into());
        }
        if NUMBERS.contains(name) {
            let n: u64 = value
                .parse()
                .map_err(|_| format!("VERSIONS: {name} is not a number: {value}"))?;
            writeln!(code, "pub const {name}: u64 = {n};")?;
        } else {
            writeln!(code, "pub const {name}: &str = {value:?};")?;
        }
    }
    let version = std::env::var("VIRTGPU_CONTAINER_VERSION").unwrap_or_else(|_| "dev".to_owned());
    writeln!(code, "pub const VERSION: &str = {version:?};")?;

    let dest = PathBuf::from(std::env::var("OUT_DIR")?).join("pins.rs");
    std::fs::write(dest, code)?;
    Ok(())
}
