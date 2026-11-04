//! `up --share DIR[:NAME]` / `--unshare NAME`: Mac directories visible read-only at /mnt/NAME.
//! machine/shares holds "<name> <dir>" lines (CLI-owned); every read validates them again.

use std::fs;
use std::path::Path;

use crate::kit::paths::Kit;
use crate::ui::{Context, Result, bail, log};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Share {
    pub name: String,
    pub dir: String,
}

pub fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name != "models"
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-'))
}

/// Absolute, existing, and free of characters that would break a krunkit device spec or a profile.
pub fn valid_dir(dir: &str) -> bool {
    dir.starts_with('/') && !dir.contains(['"', ',', ':', '\\', '\n']) && Path::new(dir).is_dir()
}

fn parse(text: &str) -> Vec<Share> {
    text.lines()
        .filter_map(|line| {
            let (name, dir) = line.split_once(' ')?;
            (valid_name(name) && valid_dir(dir)).then(|| Share {
                name: name.to_owned(),
                dir: dir.to_owned(),
            })
        })
        .collect()
}

pub fn read(kit: &Kit) -> Vec<Share> {
    fs::read_to_string(kit.shares_file())
        .map(|t| parse(&t))
        .unwrap_or_default()
}

fn write(kit: &Kit, shares: &[Share]) -> Result<()> {
    let text: String = shares
        .iter()
        .map(|s| format!("{} {}\n", s.name, s.dir))
        .collect();
    let tmp = kit.machine().join("shares.tmp");
    fs::write(&tmp, text).ctx("writing machine/shares")?;
    fs::rename(&tmp, kit.shares_file()).ctx("writing machine/shares")
}

pub fn add(kit: &Kit, spec: &str) -> Result<()> {
    let (dir, name) = match spec.split_once(':') {
        Some((d, n)) => (d.to_owned(), n.to_owned()),
        None => {
            let base = Path::new(spec)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or_default();
            (spec.to_owned(), base.to_owned())
        }
    };
    if !dir.starts_with('/') {
        bail!("share: give an absolute path: {dir}"); // the CLI runs from /
    }
    if !Path::new(&dir).is_dir() {
        bail!("share: not a directory: {dir}");
    }
    let dir = fs::canonicalize(&dir)
        .ctx(format!("share: {dir}"))?
        .to_str()
        .ctx("share: path is not valid UTF-8")?
        .to_owned();
    if !valid_name(&name) {
        bail!("share: bad name '{name}' (letters, digits, . _ - ; not 'models')");
    }
    if !valid_dir(&dir) {
        bail!("share: the directory path must not contain \" , : or \\");
    }
    let mut shares: Vec<Share> = read(kit).into_iter().filter(|s| s.name != name).collect();
    shares.push(Share {
        name: name.clone(),
        dir: dir.clone(),
    });
    write(kit, &shares)?;
    log(format!("share: /mnt/{name} <- {dir} (read-only)"));
    Ok(())
}

pub fn remove(kit: &Kit, name: &str) -> Result<()> {
    if !valid_name(name) {
        bail!("unshare: bad name '{name}'");
    }
    let shares: Vec<Share> = read(kit).into_iter().filter(|s| s.name != name).collect();
    write(kit, &shares)?;
    log(format!("unshare: /mnt/{name}"));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names() {
        assert!(valid_name("my-models_1.0"));
        assert!(!valid_name("models"));
        assert!(!valid_name(""));
        assert!(!valid_name("a b"));
        assert!(!valid_name("a/b"));
    }

    #[test]
    fn parse_skips_invalid_lines() {
        let tmp = std::env::temp_dir();
        let t = tmp.to_str().unwrap_or("/tmp");
        let text = format!("ok {t}\nmodels {t}\nbad /nonexistent/dir\nspace {t}/x y\n");
        let shares = parse(&text);
        assert_eq!(shares.len(), 1);
        assert_eq!(shares.first().map(|s| s.name.as_str()), Some("ok"));
    }
}
