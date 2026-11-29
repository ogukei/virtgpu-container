//! `gpu` / `gpu --all` / `gpu --on-request`.

use crate::cli::machine;
use crate::kit::gpu::{self, Gpu};
use crate::kit::paths::Kit;
use crate::ui::{Result, bail, log};

const USAGE: &str = "usage: virtgpu-container gpu [--all | --on-request]";

pub fn gpu(kit: &Kit, args: &[String]) -> Result<()> {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let chosen = match args.as_slice() {
        [] => {
            println!("{}", gpu::configured(kit)?.as_str());
            return Ok(());
        }
        ["--all"] => Gpu::All,
        ["--on-request"] => Gpu::OnRequest,
        _ => bail!("{USAGE}"),
    };
    gpu::set(kit, chosen)?;
    log(format!("gpu: {}", chosen.describe()));
    if machine::gpu_pending(kit) {
        log(format!("the VM is running: {}", machine::RESTART_TO_APPLY));
    }
    Ok(())
}
