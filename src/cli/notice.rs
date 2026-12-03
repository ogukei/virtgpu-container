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

/// Where brew keeps the tap's copy of `cask`. The tap is ogukei/tap: the tap job of build.yml
/// writes the casks there.
fn tap_cask(prefix: &Path, cask: &str) -> PathBuf {
    prefix
        .join("Library/Taps/ogukei/homebrew-tap/Casks")
        .join(format!("{cask}.rb"))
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

/// The release of the cask in the local tap, if it is newer than this one.
fn newer_release(kit: &Kit) -> Option<String> {
    let text = fs::read_to_string(tap_cask(kit.brew_prefix()?, kit.cask()?)).ok()?;
    let tag = cask_tag(&text)?;
    (version::compare_release(&tag, pins::VERSION) == Some(Ordering::Greater)).then_some(tag)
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

  url "https://github.com/ogukei/virtgpu-container/releases/download/v#{version}/b-v#{version}.tar.gz"
"#;
        assert_eq!(cask_tag(c).as_deref(), Some("v0.0.4-dev.2"));
        assert_eq!(cask_tag("cask \"x\" do\nend\n"), None);
    }
}
