//! Version ordering: the kit's release tags (semver with a pre-release, e.g. v0.0.4-dev.1) and
//! Fedora CoreOS releases (dotted numbers, e.g. 44.20261023.3.1).

use std::cmp::Ordering;

/// Fedora CoreOS releases: every dot-separated part is a number, compared left to right.
pub fn compare_fcos(a: &str, b: &str) -> Option<Ordering> {
    let parse = |s: &str| -> Option<Vec<u64>> { s.split('.').map(|p| p.parse().ok()).collect() };
    Some(parse(a)?.cmp(&parse(b)?))
}

#[derive(Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Ident {
    // semver: numeric identifiers sort before alphanumeric ones
    Num(u64),
    Alnum(String),
}

#[derive(Debug, PartialEq, Eq)]
struct Release {
    core: Vec<u64>,
    pre: Vec<Ident>,
}

fn parse_release(tag: &str) -> Option<Release> {
    let s = tag.strip_prefix('v').unwrap_or(tag);
    let (core, pre) = match s.split_once('-') {
        Some((c, p)) => (c, Some(p)),
        None => (s, None),
    };
    let core: Vec<u64> = core
        .split('.')
        .map(|p| p.parse().ok())
        .collect::<Option<_>>()?;
    if core.len() != 3 {
        return None;
    }
    let pre = match pre {
        None => Vec::new(),
        Some(p) => p
            .split('.')
            .map(|i| {
                if i.is_empty() {
                    None
                } else if let Ok(n) = i.parse() {
                    Some(Ident::Num(n))
                } else {
                    Some(Ident::Alnum(i.to_owned()))
                }
            })
            .collect::<Option<_>>()?,
    };
    Some(Release { core, pre })
}

/// Semver precedence of two release tags (`v` prefix optional); None if either is not one.
pub fn compare_release(a: &str, b: &str) -> Option<Ordering> {
    let (a, b) = (parse_release(a)?, parse_release(b)?);
    Some(a.core.cmp(&b.core).then_with(|| {
        // a release sorts after any of its pre-releases
        match (a.pre.is_empty(), b.pre.is_empty()) {
            (true, true) => Ordering::Equal,
            (true, false) => Ordering::Greater,
            (false, true) => Ordering::Less,
            (false, false) => a.pre.cmp(&b.pre),
        }
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fcos() {
        assert_eq!(
            compare_fcos("44.20261023.3.1", "44.20261106.3.0"),
            Some(Ordering::Less)
        );
        assert_eq!(
            compare_fcos("44.20261023.3.1", "44.20261023.3.1"),
            Some(Ordering::Equal)
        );
        assert_eq!(
            compare_fcos("45.20270101.3.0", "44.20261231.3.9"),
            Some(Ordering::Greater)
        );
        assert_eq!(compare_fcos("44.x", "44.1"), None);
    }

    #[test]
    fn releases() {
        use Ordering::{Equal, Greater, Less};
        assert_eq!(compare_release("v0.0.4-dev.1", "v0.0.4-dev.2"), Some(Less));
        assert_eq!(
            compare_release("v0.0.4-dev.10", "v0.0.4-dev.9"),
            Some(Greater)
        );
        assert_eq!(compare_release("v0.0.4", "v0.0.4-dev.9"), Some(Greater));
        assert_eq!(compare_release("v0.0.5-dev.1", "v0.0.4"), Some(Greater));
        assert_eq!(compare_release("0.0.4-dev.1", "v0.0.4-dev.1"), Some(Equal));
        assert_eq!(
            compare_release("v0.1.0-rc.1", "v0.1.0-dev.3"),
            Some(Greater)
        );
        assert_eq!(compare_release("dev", "v0.0.4"), None);
        assert_eq!(compare_release("v0.0", "v0.0.4"), None);
    }
}
