//! The long-running processes started inside a unit's sandbox (`virtgpu-container --daemon ...`).

pub mod forwarder;
pub mod ignition;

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
        ["serve-ignition", sock, file] => {
            rt.block_on(ignition::serve(Path::new(sock), Path::new(file)))
        }
        ["port-forwarder", podman, gvproxy, vm_ip] => {
            rt.block_on(forwarder::run(Path::new(podman), Path::new(gvproxy), vm_ip))
        }
        _ => bail!(
            "--daemon: serve-ignition <sock> <file> | port-forwarder <podman.sock> <gvproxy.sock> <vm-ip>"
        ),
    }
}
