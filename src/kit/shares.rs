//! `share add DIR[:w]` / `share rm DIR` / `share ls`: Mac directories that the VM may use, at
//! /mnt/share followed by the Mac path. Read-only unless the spec ends in `:w`.
//!
//! The CLI never looks at a shared directory: its own sandbox profile lets it see nothing under
//! /Users, not even that a path exists. A share is handled as the text of its path. Whether the
//! directory exists is found out by krunkit's launcher, whose profile is given the directory
//! (kit::sandbox), and symlinks are not resolved: Seatbelt matches real paths, so a share named
//! through a symlink simply stays inaccessible.
//!
//! Two CLI-owned files of "<ro|rw> <dir>" lines:
//!   machine/shared-dirs         what the user asked for (`share add` / `share rm`)
//!   machine/shared-dirs.active  what the VM was started with: written once by `up`, then read
//!                               by everything that has to agree on it (krunkit's profile, its
//!                               devices, the mounts in the guest), so that an edit of the first
//!                               file while the VM starts or runs cannot make them disagree.

use std::fs;
use std::path::{Component, Path};

use crate::kit::paths::Kit;
use crate::ui::{Context, Result, bail, warn};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Share {
    pub dir: String,
    pub writable: bool,
}

impl Share {
    pub fn mode(&self) -> &'static str {
        if self.writable { "rw" } else { "ro" }
    }
    pub fn label(&self) -> &'static str {
        if self.writable {
            "writable"
        } else {
            "read-only"
        }
    }
    /// Where the VM has the directory. Fedora CoreOS's root is read-only, so the Mac path itself
    /// cannot be created there; /mnt is on the VM's writable disk. Making the root writable in
    /// a layer (ostree's `root.transient-ro`) was tried: it changes the SELinux label of /, and
    /// rootless podman's network helper then fails to start for every container.
    /// The shares get a directory of their own, so that no Mac path can meet another mount of
    /// the VM (/mnt/models).
    pub fn guest_path(&self) -> String {
        format!("/mnt/share{}", self.dir)
    }
}

/// The virtio-fs tag of the share at `index` of the active list.
pub fn tag(index: usize) -> String {
    format!("share{index}")
}

/// Free of characters that would break a krunkit device spec, a Seatbelt string or a line of
/// the files above.
fn valid_chars(dir: &str) -> bool {
    dir.starts_with('/')
        && !dir.contains(['"', ',', ':', '\\'])
        && !dir.chars().any(char::is_control)
}

/// `dir` without repeated or trailing slashes and without "." parts. None when it is not
/// absolute or has a ".." part, which could only be resolved by looking at the file system.
fn normalize(dir: &str) -> Option<String> {
    let mut out = String::new();
    for c in Path::new(dir).components() {
        match c {
            Component::RootDir => {}
            Component::Normal(part) => {
                out.push('/');
                out.push_str(part.to_str()?);
            }
            _ => return None,
        }
    }
    if !dir.starts_with('/') {
        return None;
    }
    Some(if out.is_empty() { "/".to_owned() } else { out })
}

fn parse(text: &str) -> Vec<Share> {
    text.lines()
        .filter_map(|line| {
            let (mode, dir) = line.split_once(' ')?;
            let writable = match mode {
                "rw" => true,
                "ro" => false,
                _ => return None,
            };
            (valid_chars(dir) && normalize(dir).as_deref() == Some(dir)).then(|| Share {
                dir: dir.to_owned(),
                writable,
            })
        })
        .collect()
}

fn read(path: &Path) -> Vec<Share> {
    fs::read_to_string(path)
        .map(|t| parse(&t))
        .unwrap_or_default()
}

fn write(path: &Path, shares: &[Share]) -> Result<()> {
    let text: String = shares
        .iter()
        .map(|s| format!("{} {}\n", s.mode(), s.dir))
        .collect();
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, text).ctx(format!("writing {}", path.display()))?;
    fs::rename(&tmp, path).ctx(format!("writing {}", path.display()))
}

/// What the user asked for.
pub fn configured(kit: &Kit) -> Vec<Share> {
    read(&kit.shares_file())
}

/// What the VM was started with.
pub fn active(kit: &Kit) -> Vec<Share> {
    read(&kit.active_shares_file())
}

/// One path is the other, or is inside it (by path text).
fn overlap(a: &Path, b: &Path) -> bool {
    a.starts_with(b) || b.starts_with(a)
}

/// Why `dir` may not be shared, if it may not.
fn refusal(dir: &Path, home: &Path, state: &Path, bundle: &Path) -> Option<&'static str> {
    if home.starts_with(dir) {
        return Some("the home directory and the directories above it cannot be shared");
    }
    if overlap(dir, state) {
        return Some("it overlaps virtgpu-container's state directory");
    }
    if overlap(dir, bundle) {
        return Some("it overlaps virtgpu-container's installation");
    }
    None
}

/// Every reason not to share `dir` next to `others`: the checks of `share add`, made again by
/// `up` because the home or the state directory may have changed since.
fn check(kit: &Kit, dir: &str, others: &[Share]) -> Result<()> {
    if !valid_chars(dir) {
        bail!("share: the directory path must not contain \" , : \\ or control characters: {dir}");
    }
    let home = std::env::var("HOME").unwrap_or_default();
    if home.is_empty() {
        bail!("share: HOME is not set");
    }
    if let Some(why) = refusal(Path::new(dir), Path::new(&home), &kit.state, &kit.bundle) {
        bail!("share: {dir}: {why}");
    }
    if let Some(other) = others
        .iter()
        .find(|o| overlap(Path::new(&o.dir), Path::new(dir)))
    {
        bail!("share: {dir} overlaps {}, which is shared", other.dir);
    }
    Ok(())
}

/// `share add DIR[:w]`: share DIR, or change the mode of a directory that is already shared.
pub fn add(kit: &Kit, spec: &str) -> Result<Share> {
    let (dir, writable) = match spec.strip_suffix(":w") {
        Some(d) => (d, true),
        None => (spec, false),
    };
    let dir = normalize(dir).ctx(format!(
        "share: give an absolute path without \"..\": {dir}" // the CLI runs from /
    ))?;
    let share = Share { dir, writable };
    let all = configured(kit);
    if all.contains(&share) {
        return Ok(share);
    }
    let mut shares: Vec<Share> = all.into_iter().filter(|s| s.dir != share.dir).collect();
    check(kit, &share.dir, &shares)?;
    shares.push(share.clone());
    write(&kit.shares_file(), &shares)?;
    Ok(share)
}

/// `share rm DIR`.
pub fn remove(kit: &Kit, dir: &str) -> Result<()> {
    let dir = normalize(dir).unwrap_or_else(|| dir.to_owned());
    let all = configured(kit);
    if !all.iter().any(|s| s.dir == dir) {
        bail!("share: not shared: {dir}");
    }
    let kept: Vec<Share> = all.into_iter().filter(|s| s.dir != dir).collect();
    write(&kit.shares_file(), &kept)
}

/// At `up`: the configured shares that still pass the checks become the active list. One that
/// does not (the state directory or the home moved) is skipped with a warning instead of
/// stopping the VM from starting.
pub fn activate(kit: &Kit) -> Result<Vec<Share>> {
    let mut shares: Vec<Share> = Vec::new();
    for s in configured(kit) {
        match check(kit, &s.dir, &shares) {
            Ok(()) => shares.push(s),
            Err(e) => warn(format!("not sharing this time: {e}")),
        }
    }
    write(&kit.active_shares_file(), &shares)?;
    Ok(shares)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn refused(dir: &str) -> bool {
        refusal(
            Path::new(dir),
            Path::new("/Users/me"),
            Path::new("/Users/me/Library/Application Support/virtgpu-container"),
            Path::new(
                "/opt/homebrew/Cellar/virtgpu-container/1.0/libexec/VirtgpuContainer.app/Contents",
            ),
        )
        .is_some()
    }

    #[test]
    fn normalize_cleans_a_path_without_looking_at_it() {
        assert_eq!(
            normalize("/Users//me/./work/").as_deref(),
            Some("/Users/me/work")
        );
        assert_eq!(normalize("/").as_deref(), Some("/"));
        assert_eq!(normalize("/Users/me/../you"), None);
        assert_eq!(normalize("work"), None);
    }

    #[test]
    fn parse_keeps_valid_lines_only() {
        let shares = parse("ro /a\nrw /b c\nrx /d\nmodels /e\nro relative\nro /f:g\nro /h/\n");
        assert_eq!(
            shares
                .iter()
                .map(|s| (s.dir.as_str(), s.writable))
                .collect::<Vec<_>>(),
            [("/a", false), ("/b c", true)]
        );
    }

    #[test]
    fn refuses_home_and_what_is_above_it() {
        assert!(refused("/Users/me"));
        assert!(refused("/Users"));
        assert!(refused("/"));
        assert!(!refused("/Users/me/work"));
        assert!(!refused("/Volumes/data/models"));
    }

    #[test]
    fn refuses_what_overlaps_the_kit() {
        assert!(refused("/Users/me/Library"));
        assert!(refused(
            "/Users/me/Library/Application Support/virtgpu-container/models"
        ));
        assert!(!refused("/Users/me/Library/Caches"));
        assert!(refused("/opt/homebrew"));
    }

    #[test]
    fn shares_what_the_user_names_elsewhere() {
        assert!(!refused("/opt/data"));
        assert!(!refused("/usr/local/share/models"));
        assert!(!refused("/private/tmp/work"));
    }
}
