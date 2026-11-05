//! The VM's OS follows the release: Fedora CoreOS is pinned in VERSIONS, but the pinned disk image
//! is only used when the VM disk is created. An existing VM is moved to the pinned release in
//! place (rpm-ostree rebase to the signed OCI image by digest; /var, i.e. images, volumes and
//! models, stays), then restarted by the caller. Never downgrades (FCOS supports forward
//! migrations only); never blocks `up`: on any failure the VM keeps running its current OS.

use std::cmp::Ordering;

use crate::kit::paths::Kit;
use crate::kit::{pins, ssh, version};
use crate::ui::{log, sanitize, warn};

pub enum Outcome {
    /// already on the pinned release
    Current,
    /// the pinned release is deployed for the next boot: restart the VM
    Staged,
    /// not updated (newer than the pin, or a failure); a warning has been printed
    Kept,
}

/// The release the guest booted, from `rpm-ostree status --json`.
fn booted_version(kit: &Kit) -> Option<String> {
    let (ok, out) = ssh::run_capture(kit, "rpm-ostree status --json --booted");
    if !ok {
        return None;
    }
    let v: serde_json::Value = serde_json::from_str(&out).ok()?;
    v.get("deployments")?
        .as_array()?
        .iter()
        .find(|d| d.get("booted").and_then(serde_json::Value::as_bool) == Some(true))?
        .get("version")?
        .as_str()
        .map(sanitize)
}

fn last_lines(text: &str, n: usize) -> String {
    let lines: Vec<&str> = text.lines().collect();
    sanitize(
        &lines
            .get(lines.len().saturating_sub(n)..)
            .unwrap_or_default()
            .join("\n"),
    )
}

pub fn sync(kit: &Kit) -> Outcome {
    let want = pins::FCOS_RELEASE;
    let Some(have) = booted_version(kit) else {
        warn("could not read the VM's OS version (rpm-ostree status); not updating it");
        return Outcome::Kept;
    };
    match version::compare_fcos(&have, want) {
        Some(Ordering::Equal) => Outcome::Current,
        Some(Ordering::Greater) => {
            warn(format!(
                "the VM's OS (Fedora CoreOS {have}) is newer than this release's ({want}); kept as is (brew upgrade virtgpu-container)"
            ));
            Outcome::Kept
        }
        None => {
            warn(format!(
                "cannot compare the VM's OS version '{have}' with {want}; not updating it"
            ));
            Outcome::Kept
        }
        Some(Ordering::Less) => {
            log(format!(
                "updating the VM's OS: Fedora CoreOS {have} -> {want} (download, then a restart)"
            ));
            let image = format!(
                "ostree-image-signed:docker://{}@{}",
                pins::FCOS_IMAGE,
                pins::FCOS_IMAGE_DIGEST
            );
            let (ok, out) = ssh::run_capture(kit, &format!("sudo rpm-ostree rebase {image}"));
            if ok {
                Outcome::Staged
            } else {
                warn(format!(
                    "VM OS update failed; keeping Fedora CoreOS {have} (retried on the next up, or virtgpu-container update-vm):\n{}",
                    last_lines(&out, 10)
                ));
                Outcome::Kept
            }
        }
    }
}
