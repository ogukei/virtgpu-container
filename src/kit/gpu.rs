//! `gpu` / `gpu --all` / `gpu --on-request`: which containers in the VM get the GPU device.
//!
//! With `all`, the VM's podman gives `/dev/dri` to every container, so an image of llama.cpp
//! runs on the GPU as it is. With `on-request`, a container gets the device only when it is
//! started with it (`--device /dev/dri`, or `devices:` in a compose file). A container without
//! the device cannot send anything over the GPU path to the Mac: this is for a container that
//! runs what it is told to, such as an agent with a shell, next to the one that runs the model.
//!
//! Two CLI-owned files with one word each:
//!   machine/gpu         what the user chose; no file means `all`
//!   machine/gpu.active  what the VM was started with, written by `up`
//! podman reads its defaults when its API service starts, so a change applies from the next `up`.

use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use crate::kit::paths::Kit;
use crate::ui::{Context, Result, bail};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Gpu {
    All,
    OnRequest,
}

impl Gpu {
    /// The word in the file, and what `gpu` prints.
    pub fn as_str(self) -> &'static str {
        match self {
            Gpu::All => "all",
            Gpu::OnRequest => "on-request",
        }
    }

    pub fn describe(self) -> &'static str {
        match self {
            Gpu::All => "every container gets it",
            Gpu::OnRequest => "only a container started with --device /dev/dri gets it",
        }
    }
}

/// The choice in the file at `path`; `all` when there is no file, which is when nothing was ever
/// chosen. A file that cannot be read or holds another word is an error and not `all`: `all`
/// would hand the GPU to containers that the user took it from.
fn read(path: &Path) -> Result<Gpu> {
    match fs::read_to_string(path) {
        Ok(text) => match text.trim_end() {
            "all" => Ok(Gpu::All),
            "on-request" => Ok(Gpu::OnRequest),
            other => bail!("{}: neither all nor on-request: {other}", path.display()),
        },
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(Gpu::All),
        Err(e) => Err(e).ctx(format!("reading {}", path.display())),
    }
}

fn write(path: &Path, gpu: Gpu) -> Result<()> {
    // not with_extension: it would give the two files, gpu and gpu.active, one temporary name
    let mut tmp = path.as_os_str().to_owned();
    tmp.push(".tmp");
    fs::write(&tmp, format!("{}\n", gpu.as_str())).ctx(format!("writing {}", path.display()))?;
    fs::rename(&tmp, path).ctx(format!("writing {}", path.display()))
}

/// What the user chose.
pub fn configured(kit: &Kit) -> Result<Gpu> {
    read(&kit.gpu_file())
}

/// What the VM was started with.
pub fn active(kit: &Kit) -> Result<Gpu> {
    read(&kit.active_gpu_file())
}

pub fn set(kit: &Kit, gpu: Gpu) -> Result<()> {
    write(&kit.gpu_file(), gpu)
}

/// At `up`: fix what this run of the VM uses.
pub fn activate(kit: &Kit) -> Result<Gpu> {
    let gpu = configured(kit)?;
    write(&kit.active_gpu_file(), gpu)?;
    Ok(gpu)
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    #[test]
    fn the_choice_is_kept_and_the_vm_gets_it_at_up() {
        let state = std::env::temp_dir().join(format!("virtgpu-gpu-{}", std::process::id()));
        let _ = fs::remove_dir_all(&state);
        let kit = Kit {
            exe: PathBuf::from("/x/X.app/Contents/MacOS/virtgpu-container"),
            bundle: PathBuf::from("/x/X.app/Contents"),
            state: state.clone(),
        };
        let _ = fs::create_dir_all(kit.machine());
        assert_eq!(configured(&kit).ok(), Some(Gpu::All), "with nothing chosen");

        assert!(set(&kit, Gpu::OnRequest).is_ok());
        assert_eq!(configured(&kit).ok(), Some(Gpu::OnRequest));
        assert_eq!(
            active(&kit).ok(),
            Some(Gpu::All),
            "a running VM keeps its own"
        );
        assert_eq!(activate(&kit).ok(), Some(Gpu::OnRequest));
        assert_eq!(active(&kit).ok(), Some(Gpu::OnRequest));

        // a file that holds another word is not "nothing chosen"
        let _ = fs::write(kit.gpu_file(), "off\n");
        assert!(configured(&kit).is_err());
        assert!(activate(&kit).is_err());
        let _ = fs::remove_dir_all(&state);
    }
}
