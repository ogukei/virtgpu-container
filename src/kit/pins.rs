//! Pins from VERSIONS, embedded at build time (build.rs), and the VM's default size, which can be
//! overridden at run time with VIRTGPU_CONTAINER_CPUS / VIRTGPU_CONTAINER_MEMORY_MIB /
//! VIRTGPU_CONTAINER_DISK_GIB.

use crate::ui::{Context, Result};

include!(concat!(env!("OUT_DIR"), "/pins.rs"));

/// The llama.cpp project's images, which run on the GPU at the tag `image-tag` prints.
pub const LLAMA_CPP_IMAGE: &str = "ghcr.io/ggml-org/llama.cpp";

// docs/usage.md lists the same defaults
const MACHINE_CPUS: u64 = 4;
const MACHINE_MEMORY_MIB: u64 = 4096;
const MACHINE_DISK_GIB: u64 = 60;

/// The override if set (an error when it is not a number), else the pinned default.
fn env_or(name: &str, default: u64) -> Result<u64> {
    match std::env::var(name) {
        Ok(v) => v.parse().ctx(format!("{name}={v}: not a whole number")),
        Err(_) => Ok(default),
    }
}

pub fn machine_cpus() -> Result<u64> {
    env_or("VIRTGPU_CONTAINER_CPUS", MACHINE_CPUS)
}

pub fn machine_memory_mib() -> Result<u64> {
    env_or("VIRTGPU_CONTAINER_MEMORY_MIB", MACHINE_MEMORY_MIB)
}

pub fn machine_disk_gib() -> Result<u64> {
    env_or("VIRTGPU_CONTAINER_DISK_GIB", MACHINE_DISK_GIB)
}

/// Fail early (in `up`) on a bad override instead of inside the sandboxed krunkit unit.
pub fn check_overrides() -> Result<()> {
    machine_cpus()?;
    machine_memory_mib()?;
    machine_disk_gib()?;
    Ok(())
}

/// First 8 characters (commit hashes in `status`).
pub fn short(s: &str) -> &str {
    s.get(..8).unwrap_or(s)
}
