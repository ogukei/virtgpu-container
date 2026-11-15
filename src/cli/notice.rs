//! "A newer virtgpu-container is available": the CLI has no network (cli.sb), so it reads the
//! cask in the local Homebrew tap, which brew itself keeps up to date whenever the user runs
//! brew (by default at most once a day). Nothing is shown for builds outside Homebrew.

use std::cmp::Ordering;
use std::fs;
use std::path::{Path, PathBuf};

use crate::kit::paths::Kit;
use crate::kit::{pins, version};

fn tap_casks(prefix: &Path) -> Vec<PathBuf> {
    let Ok(owners) = fs::read_dir(prefix.join("Library/Taps")) else {
        return Vec::new();
    };
    owners
        .flatten()
        .map(|o| {
            o.path()
                .join("homebrew-virtgpu-container/Casks/virtgpu-container.rb")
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
pub fn newer_release(kit: &Kit) -> Option<String> {
    let prefix = kit.brew_prefix()?;
    tap_casks(prefix)
        .iter()
        .filter_map(|p| fs::read_to_string(p).ok())
        .filter_map(|t| cask_tag(&t))
        .filter(|t| version::compare_release(t, pins::VERSION) == Some(Ordering::Greater))
        .max_by(|a, b| version::compare_release(a, b).unwrap_or(Ordering::Equal))
}

pub fn message(tag: &str) -> String {
    format!(
        "virtgpu-container {tag} is available (this is {}): brew upgrade virtgpu-container",
        pins::VERSION
    )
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
