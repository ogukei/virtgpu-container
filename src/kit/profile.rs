//! Seatbelt profiles: profiles/<base>.sb + the per-unit fragment + lines computed per run (the
//! directory entries on the way to the state and bundle directories, the shares for krunkit),
//! written to machine/profiles — a directory the sandboxed processes cannot write.

use std::fs;
use std::path::PathBuf;

use crate::kit::paths::Kit;
use crate::kit::shares;
use crate::kit::units::Unit;
use crate::ui::{Context, Result};

/// The ancestor directories of `path` below "/" (e.g. /Users, /Users/me), never "/" itself.
fn ancestors(path: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut p = path;
    while let Some((parent, _)) = p.rsplit_once('/') {
        if parent.is_empty() {
            break;
        }
        out.push(parent.to_owned());
        p = parent;
    }
    out
}

fn ancestor_lines(kit: &Kit) -> String {
    let state = kit.state.to_string_lossy();
    let bundle = kit.bundle.to_string_lossy();
    let mut seen = Vec::new();
    let mut out = String::new();
    for d in ancestors(&state).into_iter().chain(ancestors(&bundle)) {
        if seen.contains(&d) {
            continue;
        }
        out.push_str(&format!(
            "(allow file-read* file-read-metadata (literal \"{d}\"))\n"
        ));
        seen.push(d);
    }
    out
}

const ANCESTORS_HEADER: &str =
    ";; ---- directory entries on the way to the state and bundle directories (names only)\n";

fn read_src(kit: &Kit, name: &str) -> Result<String> {
    let path = kit.profile_src(name);
    fs::read_to_string(&path).ctx(format!("sandbox profile missing: {}", path.display()))
}

fn write_out(kit: &Kit, name: &str, text: &str) -> Result<PathBuf> {
    let out = kit.profiles_out().join(name);
    fs::write(&out, text).ctx(format!("writing {}", out.display()))?;
    Ok(out)
}

/// The profile for a kit unit.
pub fn for_unit(kit: &Kit, unit: Unit) -> Result<PathBuf> {
    let text = unit_text(kit, unit)?;
    write_out(kit, unit.profile(), &text)
}

fn unit_text(kit: &Kit, unit: Unit) -> Result<String> {
    let mut text = read_src(kit, "kit.sb")?;
    text.push('\n');
    text.push_str(ANCESTORS_HEADER);
    text.push_str(&ancestor_lines(kit));
    if let Ok(fragment) = fs::read_to_string(kit.profile_src(unit.profile())) {
        text.push_str(&format!("\n;; ---- fragment: {}\n", unit.profile()));
        for line in fragment
            .lines()
            .filter(|l| !l.starts_with("(version") && !l.starts_with("(import"))
        {
            text.push_str(line);
            text.push('\n');
        }
    }
    if unit == Unit::Krunkit {
        // The last matching rule wins. A read-only share gets an explicit deny, so that it stays
        // read-only even inside a directory that the rules above let the process write
        // (/private/var/folders): the `ro` mount in the guest is not an enforcement.
        text.push_str("\n;; ---- shares (read-only unless the user asked for :w)\n");
        for s in shares::active(kit) {
            let write = if s.writable { "allow" } else { "deny" };
            text.push_str(&format!(
                "(allow file-read* file-read-metadata (subpath \"{0}\"))\n({write} file-write* (subpath \"{0}\"))\n",
                s.dir
            ));
        }
    }
    Ok(text)
}

const FCOS_HEADER: &str =
    ";; ---- the Fedora CoreOS image, which `up` expands into the VM disk (this one file)\n";

/// The CLI's own profile (profiles/cli.sb + the directory entries + the FCOS image).
pub fn for_cli(kit: &Kit) -> Result<PathBuf> {
    let mut text = read_src(kit, "cli.sb")?;
    text.push('\n');
    text.push_str(ANCESTORS_HEADER);
    text.push_str(&ancestor_lines(kit));
    text.push_str(FCOS_HEADER);
    text.push_str(&format!(
        "(allow file-read* (literal \"{}\"))\n",
        kit.fcos_image().display()
    ));
    write_out(kit, "cli.sb", &text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ancestors_exclude_root_and_self() {
        assert_eq!(
            ancestors("/Users/me/Library/Application Support/virtgpu-container"),
            vec![
                "/Users/me/Library/Application Support",
                "/Users/me/Library",
                "/Users/me",
                "/Users"
            ]
        );
        assert!(ancestors("/x").is_empty());
    }

    #[test]
    fn ancestor_lines_are_deduplicated_and_keep_spaces() {
        let kit = Kit {
            exe: PathBuf::from(
                "/Users/me/kit/VirtgpuContainer.app/Contents/MacOS/virtgpu-container",
            ),
            bundle: PathBuf::from("/Users/me/kit/VirtgpuContainer.app/Contents"),
            state: PathBuf::from("/Users/me/Library/Application Support/virtgpu-container"),
        };
        let lines = ancestor_lines(&kit);
        assert_eq!(lines.matches("(literal \"/Users/me\")").count(), 1);
        assert!(lines.contains("(literal \"/Users/me/Library/Application Support\")"));
    }
}
