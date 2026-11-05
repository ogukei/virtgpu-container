//! "A newer virtgpu-container is available": the CLI has no network (cli.sb), so it reads the
//! formula in the local Homebrew tap, which brew itself keeps up to date whenever the user runs
//! brew (by default at most once a day). Nothing is shown for builds outside Homebrew.

use std::cmp::Ordering;
use std::fs;
use std::path::{Path, PathBuf};

use crate::kit::paths::Kit;
use crate::kit::{pins, version};

/// <prefix>/Cellar/virtgpu-container/<version>/libexec -> <prefix>
fn brew_prefix(bundle: &Path) -> Option<&Path> {
    let cellar = bundle.parent()?.parent()?.parent()?;
    if cellar.file_name()? != "Cellar" {
        return None;
    }
    cellar.parent()
}

fn tap_formulae(prefix: &Path) -> Vec<PathBuf> {
    let Ok(owners) = fs::read_dir(prefix.join("Library/Taps")) else {
        return Vec::new();
    };
    owners
        .flatten()
        .map(|o| {
            o.path()
                .join("homebrew-virtgpu-container/Formula/virtgpu-container.rb")
        })
        .filter(|p| p.is_file())
        .collect()
}

/// The release tag in the formula's url (".../releases/download/<tag>/...").
fn formula_tag(text: &str) -> Option<&str> {
    text.lines()
        .filter(|l| l.trim_start().starts_with("url "))
        .find_map(|l| l.split("/releases/download/").nth(1)?.split('/').next())
}

/// The newest release the local tap knows of, if it is newer than this one.
pub fn newer_release(kit: &Kit) -> Option<String> {
    let prefix = brew_prefix(&kit.bundle)?;
    tap_formulae(prefix)
        .iter()
        .filter_map(|p| fs::read_to_string(p).ok())
        .filter_map(|t| formula_tag(&t).map(str::to_owned))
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
    fn prefix_from_cellar() {
        assert_eq!(
            brew_prefix(Path::new(
                "/opt/homebrew/Cellar/virtgpu-container/0.0.4-dev.1/libexec"
            )),
            Some(Path::new("/opt/homebrew"))
        );
        assert_eq!(brew_prefix(Path::new("/Users/me/kit/libexec")), None);
    }

    #[test]
    fn tag_from_formula() {
        let f = r#"
  homepage "https://github.com/ogukei/virtgpu-container"
  url "https://github.com/ogukei/virtgpu-container/releases/download/v0.0.4-dev.2/virtgpu-container-macos-arm64-v0.0.4-dev.2.tar.gz", using: GhPrivateRelease
  resource "guest-image" do
    url "https://github.com/ogukei/virtgpu-container/releases/download/v0.0.4-dev.2/guest-image-3f8af15a.oci.tar", using: GhPrivateReleaseFile
"#;
        assert_eq!(formula_tag(f), Some("v0.0.4-dev.2"));
        assert_eq!(formula_tag("class X < Formula\nend\n"), None);
    }
}
