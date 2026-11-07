//! Version ordering: the kit's release tags (semver with a pre-release, e.g. v0.0.4-dev.1) and
//! Fedora CoreOS releases (dotted numbers, e.g. 44.20261023.3.1).

use std::cmp::Ordering;

/// Fedora CoreOS releases: every dot-separated part is a number, compared left to right.
pub fn compare_fcos(a: &str, b: &str) -> Option<Ordering> {
    let parse = |s: &str| -> Option<Vec<u64>> { s.split('.').map(|p| p.parse().ok()).collect() };
    Some(parse(a)?.cmp(&parse(b)?))
}

/// Semver precedence of two release tags (`v` prefix optional); None if either is not one.
pub fn compare_release(a: &str, b: &str) -> Option<Ordering> {
    let parse = |s: &str| semver::Version::parse(s.strip_prefix('v').unwrap_or(s)).ok();
    Some(parse(a)?.cmp(&parse(b)?))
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
