//! Pins from VERSIONS, embedded at build time (build.rs). VM sizing can be overridden at run time
//! with VIRTGPU_CONTAINER_CPUS / VIRTGPU_CONTAINER_MEMORY_MIB / VIRTGPU_CONTAINER_DISK_GIB.

include!(concat!(env!("OUT_DIR"), "/pins.rs"));

fn env_or(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

pub fn machine_cpus() -> u64 {
    env_or("VIRTGPU_CONTAINER_CPUS", MACHINE_CPUS)
}

pub fn machine_memory_mib() -> u64 {
    env_or("VIRTGPU_CONTAINER_MEMORY_MIB", MACHINE_MEMORY_MIB)
}

pub fn machine_disk_gib() -> u64 {
    env_or("VIRTGPU_CONTAINER_DISK_GIB", MACHINE_DISK_GIB)
}

/// First 8 characters (commit hashes in `status`).
pub fn short(s: &str) -> &str {
    s.get(..8).unwrap_or(s)
}
