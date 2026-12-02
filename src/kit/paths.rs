//! Where everything lives: the bundle (read-only code) and the state directory.
//!
//! The bundle is the `Contents` directory of VirtgpuContainer.app: executables in MacOS/,
//! libraries in Frameworks/, everything else in Resources/. The app's signature seals all of it,
//! so nothing is added to it after the release is signed.
//!
//! Trust boundary inside the state directory (see profiles/kit.sb):
//!   written only by this CLI (unsandboxed)  : machine/ secrets/ models/
//!   writable by the sandboxed kit processes  : run/ log/ disk/ tmp/

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use crate::kit::pins;
use crate::ui::{Context, Result, bail};

pub const VM_MAC: &str = "5a:94:ef:e4:0c:ee"; // gvproxy's static DHCP lease -> 192.168.127.2
pub const VM_IP: &str = "192.168.127.2";

#[derive(Debug, Clone)]
pub struct Kit {
    /// this executable, resolved (Seatbelt matches resolved paths)
    pub exe: PathBuf,
    /// <...>/VirtgpuContainer.app/Contents
    pub bundle: PathBuf,
    pub state: PathBuf,
}

impl Kit {
    /// Resolve the bundle from this executable and the state directory from the environment.
    /// `create` makes the state tree (never inside a sandboxed unit: the parents are not writable there).
    pub fn locate(create: bool) -> Result<Kit> {
        let exe = std::env::current_exe()
            .and_then(fs::canonicalize)
            .ctx("cannot resolve the virtgpu-container executable")?;
        let bundle = exe
            .parent()
            .and_then(Path::parent)
            .ctx("the executable is not inside a bundle (Contents/MacOS/virtgpu-container)")?
            .to_path_buf();
        let state = resolve_state(create)?;
        for p in [&bundle, &state] {
            check_profile_safe(p)?;
        }
        let kit = Kit { exe, bundle, state };
        if create {
            kit.create_tree();
        }
        Ok(kit)
    }

    fn create_tree(&self) {
        for d in [
            self.machine(),
            self.secrets(),
            self.models(),
            self.run(),
            self.logs(),
            self.disk(),
            self.tmp(),
            self.profiles_out(),
        ] {
            let _ = fs::create_dir_all(d);
        }
        for d in [
            self.state.clone(),
            self.machine(),
            self.secrets(),
            self.run(),
        ] {
            let _ = fs::set_permissions(d, fs::Permissions::from_mode(0o700));
        }
    }

    // ---- state directory
    pub fn machine(&self) -> PathBuf {
        self.state.join("machine")
    }
    pub fn secrets(&self) -> PathBuf {
        self.state.join("secrets")
    }
    pub fn models(&self) -> PathBuf {
        self.state.join("models")
    }
    pub fn run(&self) -> PathBuf {
        self.state.join("run")
    }
    pub fn logs(&self) -> PathBuf {
        self.state.join("log")
    }
    pub fn disk(&self) -> PathBuf {
        self.state.join("disk")
    }
    pub fn tmp(&self) -> PathBuf {
        self.state.join("tmp")
    }
    pub fn profiles_out(&self) -> PathBuf {
        self.machine().join("profiles")
    }

    // machine files (CLI-owned)
    pub fn ignition(&self) -> PathBuf {
        self.machine().join("ignition.json")
    }
    pub fn known_hosts(&self) -> PathBuf {
        self.machine().join("known_hosts")
    }
    pub fn shares_file(&self) -> PathBuf {
        self.machine().join("shared-dirs")
    }
    pub fn active_shares_file(&self) -> PathBuf {
        self.machine().join("shared-dirs.active")
    }
    pub fn ports_file(&self) -> PathBuf {
        self.machine().join("ports")
    }
    pub fn gpu_file(&self) -> PathBuf {
        self.machine().join("gpu")
    }
    pub fn active_gpu_file(&self) -> PathBuf {
        self.machine().join("gpu.active")
    }
    pub fn firstboot_mark(&self) -> PathBuf {
        self.machine().join(".ignition-pending")
    }
    pub fn up_lock(&self) -> PathBuf {
        self.machine().join("up.lock")
    }
    pub fn ssh_key(&self) -> PathBuf {
        self.secrets().join("id_ed25519")
    }
    pub fn ssh_pub(&self) -> PathBuf {
        self.secrets().join("id_ed25519.pub")
    }
    pub fn gv_token(&self) -> PathBuf {
        self.secrets().join("gvproxy-token")
    }

    // kit-writable files
    pub fn fcos_raw(&self) -> PathBuf {
        self.disk().join("fcos.raw")
    }
    /// the disk while it is being expanded (renamed to fcos_raw when complete)
    pub fn fcos_raw_part(&self) -> PathBuf {
        self.disk().join("fcos.raw.part")
    }
    pub fn ign_sock(&self) -> PathBuf {
        self.run().join("ignition.sock")
    }
    pub fn ssh_vsock(&self) -> PathBuf {
        self.run().join("ssh-vsock.sock")
    }
    pub fn net_sock(&self) -> PathBuf {
        self.run().join("net.sock")
    }
    pub fn gv_api_sock(&self) -> PathBuf {
        self.run().join("gvproxy.sock")
    }
    pub fn podman_sock(&self) -> PathBuf {
        self.run().join("podman.sock")
    }
    pub fn krun_sock(&self) -> PathBuf {
        self.run().join("krunkit.sock")
    }
    pub fn log_file(&self, name: &str) -> PathBuf {
        self.logs().join(format!("{name}.log"))
    }

    // ---- bundle
    pub fn bin(&self, name: &str) -> PathBuf {
        self.bundle.join("MacOS").join(name)
    }
    pub fn lib(&self, name: &str) -> PathBuf {
        self.bundle.join("Frameworks").join(name)
    }
    pub fn resource(&self, name: &str) -> PathBuf {
        self.bundle.join("Resources").join(name)
    }
    pub fn share(&self) -> PathBuf {
        self.resource("share")
    }
    pub fn profile_src(&self, name: &str) -> PathBuf {
        self.resource("profiles").join(name)
    }

    // ---- Homebrew
    /// <prefix>/Caskroom/<cask>, if this bundle was installed by a cask:
    /// <prefix>/Caskroom/<cask>/<version>/VirtgpuContainer.app/Contents
    fn caskroom_dir(&self) -> Option<&Path> {
        self.bundle.ancestors().find(|p| {
            p.parent()
                .and_then(Path::file_name)
                .is_some_and(|n| n == "Caskroom")
        })
    }
    /// The Homebrew prefix, if this bundle was installed by a cask.
    pub fn brew_prefix(&self) -> Option<&Path> {
        self.caskroom_dir()?.parent()?.parent()
    }
    /// The cask that installed this bundle, if one did. The tap has two (a release is
    /// installed by both: .github/workflows/ci/make-tap-files.sh), and no name is built in: the
    /// cask is the directory the bundle is in.
    pub fn cask(&self) -> Option<&str> {
        self.caskroom_dir()?.file_name()?.to_str()
    }
    /// The command that upgrades this installation, if Homebrew made it.
    pub fn brew_upgrade(&self) -> Option<String> {
        Some(format!("brew upgrade {}", self.cask()?))
    }
    /// The pinned Fedora CoreOS image that `up` expands into the VM disk. Under Homebrew it is
    /// the file of a formula that the cask depends on. The formula's name carries the FCOS
    /// release (.github/workflows/ci/make-tap-files.sh): a cask that pins a newer release then
    /// depends on a formula that is not installed, and Homebrew installs it when it upgrades
    /// the cask. A dependency that is installed in any version Homebrew leaves as it is, so
    /// under one name an upgrade kept the image of the release before. Outside Homebrew the
    /// image is a file next to the app (nothing can be added inside the app).
    pub fn fcos_image(&self) -> PathBuf {
        let name = format!("fcos-{}.raw.gz", pins::FCOS_RELEASE);
        match self.brew_prefix() {
            Some(prefix) => {
                let formula = format!("virtgpu-container-fcos@{}", pins::FCOS_RELEASE);
                prefix
                    .join("Cellar")
                    .join(&formula)
                    .join(pins::FCOS_RELEASE)
                    .join("share")
                    .join(&formula)
                    .join(name)
            }
            None => self
                .bundle
                .ancestors()
                .nth(2)
                .unwrap_or(&self.bundle)
                .join(name),
        }
    }

    pub fn socket_url(&self) -> String {
        format!("unix://{}", self.podman_sock().display())
    }
}

/// normal account: ~/Library/Application Support/virtgpu-container (VIRTGPU_CONTAINER_STATE overrides)
/// development Mac (VIRTGPU_CONTAINER_SANDBOX=dev, HOME=/Users/agent/virtgpu): $HOME/state
fn resolve_state(create: bool) -> Result<PathBuf> {
    let home = std::env::var("HOME").unwrap_or_default();
    let state = match std::env::var("VIRTGPU_CONTAINER_STATE") {
        Ok(s) if !s.is_empty() => s,
        _ if std::env::var("VIRTGPU_CONTAINER_SANDBOX").as_deref() == Ok("dev") => {
            format!("{home}/state")
        }
        _ => format!("{home}/Library/Application Support/virtgpu-container"),
    };
    check_state_path(&state, &home)?;
    if create && !Path::new(&state).is_dir() {
        fs::create_dir_all(&state).ctx(format!("cannot create the state directory {state}"))?;
    }
    fs::canonicalize(&state).ctx(format!("state directory {state}"))
}

fn check_state_path(state: &str, home: &str) -> Result<()> {
    if !state.starts_with('/') {
        bail!("state directory must be an absolute path: {state}");
    }
    let trimmed = state.trim_end_matches('/');
    let parts: Vec<&str> = trimmed.split('/').filter(|p| !p.is_empty()).collect();
    let refused = trimmed.is_empty()
        || trimmed == home.trim_end_matches('/')
        || trimmed == "/Users"
        || (parts.len() == 2 && parts.first() == Some(&"Users"))
        || state.starts_with("/private/")
        || trimmed == "/tmp"
        || state.starts_with("/tmp/");
    if refused {
        bail!("refusing to use {state} as the state directory");
    }
    if state.matches('/').count() < 3 {
        bail!("state directory is too close to the root: {state}");
    }
    Ok(())
}

/// Paths are written into Seatbelt profiles as string literals (no quote or backslash) and into
/// krunkit `--device key=value,key=value` specs (no comma or equals sign).
fn check_profile_safe(p: &Path) -> Result<()> {
    let s = p
        .to_str()
        .ctx(format!("path is not valid UTF-8: {}", p.display()))?;
    if s.contains(['"', '\\']) {
        bail!("path must not contain \" or \\ (Seatbelt profile): {s}");
    }
    if s.contains([',', '=']) {
        bail!("path must not contain , or = (krunkit device spec): {s}");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_paths() {
        let home = "/Users/me";
        assert!(
            check_state_path(
                "/Users/me/Library/Application Support/virtgpu-container",
                home
            )
            .is_ok()
        );
        assert!(check_state_path("/Users/agent/virtgpu/state", home).is_ok());
        for bad in [
            "relative/x",
            "/",
            "/Users",
            "/Users/me",
            "/Users/me/",
            "/Users/other",
            "/tmp",
            "/tmp/a/b/c",
            "/private/var/x/y",
            "/a/b",
        ] {
            assert!(check_state_path(bad, home).is_err(), "{bad}");
        }
    }

    #[test]
    fn fcos_image_is_the_formula_file_under_homebrew() {
        let kit = |bundle: &str| Kit {
            exe: PathBuf::from(bundle).join("MacOS/virtgpu-container"),
            bundle: PathBuf::from(bundle),
            state: PathBuf::from("/Users/me/state"),
        };
        let name = format!("fcos-{}.raw.gz", pins::FCOS_RELEASE);
        let formula = format!("virtgpu-container-fcos@{}", pins::FCOS_RELEASE);
        let image = Path::new("/opt/homebrew/Cellar")
            .join(&formula)
            .join(pins::FCOS_RELEASE)
            .join("share")
            .join(&formula)
            .join(&name);
        let brew = kit(
            "/opt/homebrew/Caskroom/virtgpu-container/0.0.4-dev.1/VirtgpuContainer.app/Contents",
        );
        assert_eq!(brew.brew_prefix(), Some(Path::new("/opt/homebrew")));
        assert_eq!(brew.fcos_image(), image);
        assert_eq!(brew.cask(), Some("virtgpu-container"));
        assert_eq!(
            brew.brew_upgrade().as_deref(),
            Some("brew upgrade virtgpu-container")
        );
        let dev = kit(
            "/opt/homebrew/Caskroom/virtgpu-container@dev/0.0.9-dev.1/VirtgpuContainer.app/Contents",
        );
        assert_eq!(dev.brew_prefix(), Some(Path::new("/opt/homebrew")));
        assert_eq!(dev.cask(), Some("virtgpu-container@dev"));
        assert_eq!(
            dev.brew_upgrade().as_deref(),
            Some("brew upgrade virtgpu-container@dev")
        );
        // the two casks share the formula of a release
        assert_eq!(dev.fcos_image(), image);
        let plain = kit("/Users/me/kit/VirtgpuContainer.app/Contents");
        assert_eq!(plain.brew_prefix(), None);
        assert_eq!(plain.cask(), None);
        assert_eq!(plain.brew_upgrade(), None);
        assert_eq!(plain.fcos_image(), Path::new("/Users/me/kit").join(&name));
    }

    #[test]
    fn profile_and_device_spec_safe_paths() {
        assert!(check_profile_safe(Path::new("/Users/me/Library/Application Support/x")).is_ok());
        for bad in [
            "/Users/me/a\"b",
            "/Users/me/a\\b",
            "/Users/me/a,b",
            "/Users/me/a=b",
        ] {
            assert!(check_profile_safe(Path::new(bad)).is_err(), "{bad}");
        }
    }
}
