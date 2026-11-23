//! "A newer virtgpu-container is available": the CLI has no network (cli.sb), so it reads the
//! cask in the local Homebrew tap, which brew itself keeps up to date whenever the user runs
//! brew (by default at most once a day). It reads the cask it was installed by: the one that
//! follows development builds is ahead of the other. Nothing is shown for builds outside
//! Homebrew.

use std::cmp::Ordering;
use std::fs;
use std::path::{Path, PathBuf};

use crate::kit::paths::Kit;
use crate::kit::{pins, version};

fn tap_casks(prefix: &Path, cask: &str) -> Vec<PathBuf> {
    let Ok(owners) = fs::read_dir(prefix.join("Library/Taps")) else {
        return Vec::new();
    };
    owners
        .flatten()
        .map(|o| {
            o.path()
                .join("homebrew-virtgpu-container/Casks")
                .join(format!("{cask}.rb"))
        })
        .filter(|p| p.is_file())
        .collect()
}

/// The release tag of the cask: its `version "<tag without the v>"` line.
fn cask_tag(text: &str) -> Option<String> {
    let version = text
        .lines()
        .find_map(|l| l.trim_start().strip_prefix("version \""))?
        .split('"')
        .next()?;
    Some(format!("v{version}"))
}

/// The newest release the local tap knows of, if it is newer than this one.
fn newer_release(kit: &Kit) -> Option<String> {
    tap_casks(kit.brew_prefix()?, kit.cask()?)
        .iter()
        .filter_map(|p| fs::read_to_string(p).ok())
        .filter_map(|t| cask_tag(&t))
        .filter(|t| version::compare_release(t, pins::VERSION) == Some(Ordering::Greater))
        .max_by(|a, b| version::compare_release(a, b).unwrap_or(Ordering::Equal))
}

/// What to say when the local tap knows of a newer release.
pub fn message(kit: &Kit) -> Option<String> {
    Some(format!(
        "virtgpu-container {} is available (this is {}): {}",
        newer_release(kit)?,
        pins::VERSION,
        kit.brew_upgrade()?
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tag_from_cask() {
        let c = r#"
cask "virtgpu-container" do
  version "0.0.4-dev.2"
  sha256 "00"

  url "https://api.github.com/repos/ogukei/virtgpu-container/releases/assets/1",
"#;
        assert_eq!(cask_tag(c).as_deref(), Some("v0.0.4-dev.2"));
        assert_eq!(cask_tag("cask \"x\" do\nend\n"), None);
    }
}
