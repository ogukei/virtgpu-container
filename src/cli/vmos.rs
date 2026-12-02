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

/// The booted deployment's version in `rpm-ostree status --json` output.
fn parse_booted_version(json: &str) -> Option<String> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    v.get("deployments")?
        .as_array()?
        .iter()
        .find(|d| d.get("booted").and_then(serde_json::Value::as_bool) == Some(true))?
        .get("version")?
        .as_str()
        .map(sanitize)
}

/// The release the guest booted; on failure, what went wrong (for the warning). Only stdout is
/// parsed: a warning on stderr must not make the JSON unreadable.
fn booted_version(kit: &Kit) -> std::result::Result<String, String> {
    let out = ssh::run_capture(kit, "rpm-ostree status --json --booted");
    if !out.ok {
        return Err(last_lines(&out.combined(), 5));
    }
    parse_booted_version(&out.stdout).ok_or_else(|| "no booted deployment in the JSON".to_owned())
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
    let have = match booted_version(kit) {
        Ok(v) => v,
        Err(why) => {
            warn(format!(
                "could not read the VM's OS version (rpm-ostree status); not updating it: {why}"
            ));
            return Outcome::Kept;
        }
    };
    match version::compare_fcos(&have, want) {
        Some(Ordering::Equal) => Outcome::Current,
        Some(Ordering::Greater) => {
            let upgrade = kit.brew_upgrade().map(|c| format!(" ({c})"));
            warn(format!(
                "the VM's OS (Fedora CoreOS {have}) is newer than this release's ({want}); kept as is{}",
                upgrade.unwrap_or_default()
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
            // The time is the registry's: one request for each layer that the VM does not have,
            // and a new Fedora major shares none (nine minutes for the 300 of 45, on a line that
            // carries their bytes in under one). The output arrives when it is done, so say it.
            log(format!(
                "updating the VM's OS: Fedora CoreOS {have} -> {want} (download, then a restart; this can take 10 minutes or more, with nothing shown until it is done)"
            ));
            let image = format!(
                "ostree-image-signed:docker://{}@{}",
                pins::FCOS_IMAGE,
                pins::FCOS_IMAGE_DIGEST
            );
            let out = ssh::run_capture(kit, &format!("sudo rpm-ostree rebase {image}"));
            if out.ok {
                Outcome::Staged
            } else {
                warn(format!(
                    "VM OS update failed; keeping Fedora CoreOS {have} (retried on the next up, or virtgpu-container update-vm):\n{}",
                    last_lines(&out.combined(), 10)
                ));
                Outcome::Kept
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn booted_version_from_status_json() {
        let json = r#"{"deployments":[
            {"booted":false,"version":"44.20261106.3.0","staged":true},
            {"booted":true,"version":"44.20261023.3.1"}]}"#;
        assert_eq!(
            parse_booted_version(json).as_deref(),
            Some("44.20261023.3.1")
        );
        assert_eq!(parse_booted_version("warning: x\n{}"), None);
        assert_eq!(parse_booted_version(r#"{"deployments":[]}"#), None);
    }
}
