//! The long-running process started inside a unit's sandbox (`virtgpu-container --daemon ...`).

pub mod forwarder;

use std::path::Path;

use crate::kit::sandbox::inner_guard;
use crate::ui::{Context, Result, bail};

pub fn main(args: &[String]) -> Result<()> {
    inner_guard()?;
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .ctx("starting the runtime")?;
    let strs: Vec<&str> = args.iter().map(String::as_str).collect();
    match strs.as_slice() {
        ["port-forwarder", podman, gvproxy, vm_ip, allowed] => rt.block_on(forwarder::run(
            Path::new(podman),
            Path::new(gvproxy),
            vm_ip,
            Path::new(allowed),
        )),
        _ => bail!(
            "--daemon: port-forwarder <podman.sock> <gvproxy.sock> <vm-ip> <allowed-ports file>"
        ),
    }
}
