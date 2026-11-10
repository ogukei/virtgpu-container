//! `share add DIR[:w]` / `share rm DIR` / `share ls`: Mac directories that the VM may use, at the
//! same path inside the VM. Read-only unless the spec ends in `:w`.
//!
//! Two CLI-owned files of "<ro|rw> <dir>" lines:
//!   machine/shared-dirs         what the user asked for (`share add` / `share rm`)
//!   machine/shared-dirs.active  what the VM was started with: written once by `up`, then read
//!                               by everything that has to agree on it (krunkit's profile, its
//!                               devices, the mounts in the guest), so that an edit of the first
//!                               file while the VM starts or runs cannot make them disagree.

use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;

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
}

/// The virtio-fs tag of the share at `index` of the active list.
pub fn tag(index: usize) -> String {
    format!("share{index}")
}

/// Top-level directories of the guest's own system: a share at such a path would hide part of
/// the VM's system, or could not be mounted on its read-only parts.
const GUEST_ROOTS: [&str; 18] = [
    "bin", "boot", "dev", "home", "lib", "lib64", "media", "mnt", "opt", "ostree", "proc", "root",
    "run", "sbin", "srv", "sys", "sysroot", "usr",
];

/// Absolute and free of characters that would break a krunkit device spec, a Seatbelt string or
/// a line of the files above.
fn valid_chars(dir: &str) -> bool {
    dir.starts_with('/')
        && !dir.contains(['"', ',', ':', '\\'])
        && !dir.chars().any(char::is_control)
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
            valid_chars(dir).then(|| Share {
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

fn file_id(p: &Path) -> Option<(u64, u64)> {
    fs::metadata(p).ok().map(|m| (m.dev(), m.ino()))
}

/// `outer` is `inner` or one of the directories above it. Compared by device and inode, not by
/// name, so that another spelling of the same directory (a different case on a case-insensitive
/// volume, the /System/Volumes/Data form, a symlink) is still the same directory.
fn contains(outer: &Path, inner: &Path) -> Result<bool> {
    let id = file_id(outer).ctx(format!("share: cannot inspect {}", outer.display()))?;
    Ok(inner.ancestors().any(|a| file_id(a) == Some(id)))
}

fn overlap(a: &Path, b: &Path) -> Result<bool> {
    Ok(contains(a, b)? || contains(b, a)?)
}

/// Why `dir` may not be shared, if it may not.
fn refusal(dir: &Path, home: &Path, state: &Path, bundle: &Path) -> Result<Option<&'static str>> {
    if contains(dir, home)? {
        return Ok(Some(
            "the home directory and the directories above it cannot be shared",
        ));
    }
    if overlap(dir, state)? {
        return Ok(Some("it overlaps virtgpu-container's state directory"));
    }
    if overlap(dir, bundle)? {
        return Ok(Some("it overlaps virtgpu-container's installation"));
    }
    let top = dir.components().nth(1).and_then(|c| c.as_os_str().to_str());
    if top.is_some_and(|t| GUEST_ROOTS.contains(&t)) {
        return Ok(Some(
            "a directory of that name belongs to the VM's own system",
        ));
    }
    Ok(None)
}

/// Every reason not to share `dir` next to `others`: the checks of `share add`, made again by
/// `up` because the directories, the home or the state directory may have changed since.
fn check(kit: &Kit, dir: &str, others: &[Share]) -> Result<()> {
    if !valid_chars(dir) {
        bail!("share: the directory path must not contain \" , : \\ or control characters: {dir}");
    }
    if !Path::new(dir).is_dir() {
        bail!("share: not a directory: {dir}");
    }
    let home = std::env::var("HOME").unwrap_or_default();
    if home.is_empty() {
        bail!("share: HOME is not set");
    }
    if let Some(why) = refusal(Path::new(dir), Path::new(&home), &kit.state, &kit.bundle)? {
        bail!("share: {dir}: {why}");
    }
    for other in others {
        if overlap(Path::new(&other.dir), Path::new(dir))? {
            bail!("share: {dir} overlaps {}, which is shared", other.dir);
        }
    }
    Ok(())
}

/// `share add DIR[:w]`: share DIR, or change the mode of a directory that is already shared.
pub fn add(kit: &Kit, spec: &str) -> Result<Share> {
    let (dir, writable) = match spec.strip_suffix(":w") {
        Some(d) => (d, true),
        None => (spec, false),
    };
    if !dir.starts_with('/') {
        bail!("share: give an absolute path: {dir}"); // the CLI runs from /
    }
    let dir = fs::canonicalize(dir)
        .ctx(format!("share: not a directory: {dir}"))?
        .to_str()
        .ctx("share: path is not valid UTF-8")?
        .to_owned();
    let share = Share { dir, writable };
    let all = configured(kit);
    if all.contains(&share) {
        return Ok(share);
    }
    let mut shares: Vec<Share> = all.into_iter().filter(|s| s.dir != share.dir).collect();
    // a configured directory that has disappeared cannot be compared, and `up` skips it anyway
    let present: Vec<Share> = shares
        .iter()
        .filter(|s| Path::new(&s.dir).is_dir())
        .cloned()
        .collect();
    check(kit, &share.dir, &present)?;
    shares.push(share.clone());
    write(&kit.shares_file(), &shares)?;
    Ok(share)
}

/// `share rm DIR`. DIR is matched as given and as its canonical path, so that a directory that
/// no longer exists can still be removed.
pub fn remove(kit: &Kit, dir: &str) -> Result<()> {
    let canonical = fs::canonicalize(dir).ok();
    let is = |s: &Share| s.dir == dir || canonical.as_deref() == Some(Path::new(&s.dir));
    let all = configured(kit);
    if !all.iter().any(is) {
        bail!("share: not shared: {dir}");
    }
    let kept: Vec<Share> = all.into_iter().filter(|s| !is(s)).collect();
    write(&kit.shares_file(), &kept)
}

/// At `up`: the configured shares that still pass every check become the active list. One that
/// does not (the directory is gone, a volume is not mounted, the state directory moved) is
/// skipped with a warning instead of stopping the VM from starting.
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
    use std::path::PathBuf;

    /// A scratch tree: <tmp>/home/{work, Library/state}, <tmp>/bundle, <tmp>/alias -> home.
    struct Tree(PathBuf);
    impl Tree {
        fn new(name: &str) -> Tree {
            let root =
                std::env::temp_dir().join(format!("vg-shares-{}-{name}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            for d in ["home/work", "home/Library/state", "bundle"] {
                fs::create_dir_all(root.join(d)).unwrap_or_default();
            }
            let _ = std::os::unix::fs::symlink(root.join("home"), root.join("alias"));
            Tree(root)
        }
        fn refused(&self, dir: &str) -> bool {
            let p = |d: &str| self.0.join(d);
            refusal(&p(dir), &p("home"), &p("home/Library/state"), &p("bundle"))
                .is_ok_and(|r| r.is_some())
        }
    }
    impl Drop for Tree {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn parse_keeps_valid_lines_only() {
        let shares = parse("ro /a\nrw /b c\nrx /d\nmodels /e\nro relative\nro /f:g\n");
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
        let t = Tree::new("home");
        assert!(t.refused("home"));
        assert!(t.refused("")); // the directory above the home
        assert!(!t.refused("home/work"));
    }

    #[test]
    fn refuses_another_spelling_of_the_home() {
        let t = Tree::new("alias");
        assert!(t.refused("alias"));
    }

    #[test]
    fn refuses_what_overlaps_the_kit() {
        let t = Tree::new("kit");
        assert!(t.refused("home/Library")); // contains the state directory
        assert!(t.refused("home/Library/state"));
        assert!(t.refused("bundle"));
    }

    #[test]
    fn refuses_names_of_the_guest_system() {
        // /usr exists wherever the tests run; the other three only have to be inspectable
        let here = std::env::temp_dir();
        assert_eq!(
            refusal(Path::new("/usr"), &here, &here, &here)
                .ok()
                .flatten(),
            Some("a directory of that name belongs to the VM's own system")
        );
    }
}
