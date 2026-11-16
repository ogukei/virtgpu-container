//! `ports` / `ports --publish ADDRESS:PORT` / `ports --unpublish ADDRESS:PORT`: the rules that
//! say on which of the Mac's addresses a host port listens when a container publishes it.
//!
//! A rule is `127.0.0.1:PORT`, `127.0.0.1:*` or `0.0.0.0:PORT`. A published host port listens
//! where a rule covers it and nowhere when none does; with nothing configured the one rule is
//! `127.0.0.1:*`, so every published port reaches the Mac itself and no other machine.
//! `0.0.0.0` takes a port number only: a rule for all ports would open, to every network the Mac
//! is on, whatever a compose file from somewhere else publishes.
//!
//! One CLI-owned file, machine/ports, with a rule per line. The port forwarder reads it each
//! time it has to choose the address of a port, and the CLI tells it when the rules changed
//! (SIGHUP), so that the ports of running containers move at once. Which address a port gets is
//! decided there and nowhere else: Seatbelt cannot tell 127.0.0.1 from the Mac's other addresses
//! in a bind rule (profiles/kit.sb).

use std::fmt;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use crate::kit::paths::Kit;
use crate::ui::{Context, Result, bail};

/// Where a port listens. `All` is what gvproxy is given as 0.0.0.0, which includes 127.0.0.1.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Address {
    Loopback,
    All,
}

impl Address {
    pub fn as_str(self) -> &'static str {
        match self {
            Address::Loopback => "127.0.0.1",
            Address::All => "0.0.0.0",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Port {
    Any,
    Number(u16),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Rule {
    pub address: Address,
    pub port: Port,
}

impl fmt::Display for Rule {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.port {
            Port::Any => write!(f, "{}:*", self.address.as_str()),
            Port::Number(n) => write!(f, "{}:{n}", self.address.as_str()),
        }
    }
}

const DEFAULT: Rule = Rule {
    address: Address::Loopback,
    port: Port::Any,
};

/// A host port that is forwarded to the Mac at all: a plain number, not a privileged port.
pub fn host_port(port: &str) -> Option<u16> {
    if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    port.parse().ok().filter(|n| *n >= 1024)
}

/// A rule as the user writes it and as the file holds it.
pub fn parse(spec: &str) -> Result<Rule> {
    let Some((address, port)) = spec.rsplit_once(':') else {
        bail!("ports: write the address and the port, as in 0.0.0.0:8080 or '127.0.0.1:*': {spec}");
    };
    let address = match address {
        "127.0.0.1" => Address::Loopback,
        "0.0.0.0" => Address::All,
        _ => bail!("ports: the address must be 127.0.0.1 or 0.0.0.0: {spec}"),
    };
    let port = match (port, address) {
        ("*", Address::Loopback) => Port::Any,
        ("*", Address::All) => {
            bail!(
                "ports: 0.0.0.0 takes a port number: name each port that other machines may reach"
            )
        }
        _ => Port::Number(host_port(port).ctx(format!(
            "ports: the port must be a number from 1024 to 65535, or * with 127.0.0.1: {spec}"
        ))?),
    };
    Ok(Rule { address, port })
}

/// The rules in the file at `path`; the default rule when there is no file, which is when
/// nothing was ever configured. A file that cannot be read is an error and not the default:
/// the default would publish ports that the rules in the file may have closed.
pub fn read(path: &Path) -> Result<Vec<Rule>> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(text.lines().filter_map(|line| parse(line).ok()).collect()),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(vec![DEFAULT]),
        Err(e) => Err(e).ctx(format!("reading {}", path.display())),
    }
}

fn write(path: &Path, rules: &[Rule]) -> Result<()> {
    let text: String = rules.iter().map(|rule| format!("{rule}\n")).collect();
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, text).ctx(format!("writing {}", path.display()))?;
    fs::rename(&tmp, path).ctx(format!("writing {}", path.display()))
}

/// The address that host port `port` listens on: all of them when a 0.0.0.0 rule covers it,
/// 127.0.0.1 when only a 127.0.0.1 rule does, none when no rule does.
pub fn listen_address(rules: &[Rule], port: u16) -> Option<Address> {
    rules
        .iter()
        .filter(|rule| rule.port == Port::Any || rule.port == Port::Number(port))
        .map(|rule| rule.address)
        .max()
}

pub fn rules(kit: &Kit) -> Result<Vec<Rule>> {
    read(&kit.ports_file())
}

/// `ports --publish ADDRESS:PORT`.
pub fn publish(kit: &Kit, spec: &str) -> Result<Rule> {
    let rule = parse(spec)?;
    let mut rules = rules(kit)?;
    if !rules.contains(&rule) {
        rules.push(rule);
        rules.sort_unstable();
        write(&kit.ports_file(), &rules)?;
    }
    Ok(rule)
}

/// `ports --unpublish ADDRESS:PORT`: take away a rule that is there. A port that `127.0.0.1:*`
/// covers has no rule of its own to take away.
pub fn unpublish(kit: &Kit, spec: &str) -> Result<Rule> {
    let rule = parse(spec)?;
    let rules = rules(kit)?;
    if !rules.contains(&rule) {
        if let (Address::Loopback, Port::Number(port)) = (rule.address, rule.port)
            && rules.contains(&DEFAULT)
        {
            bail!(
                "ports: no rule {rule}; '{DEFAULT}' covers port {port}. To choose ports one by one:\n  \
                 virtgpu-container ports --unpublish '{DEFAULT}'\n  \
                 virtgpu-container ports --publish 127.0.0.1:PORT"
            );
        }
        bail!("ports: no rule {rule} (see: virtgpu-container ports)");
    }
    let kept: Vec<Rule> = rules.into_iter().filter(|r| *r != rule).collect();
    write(&kit.ports_file(), &kept)?;
    Ok(rule)
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    fn rule(spec: &str) -> Rule {
        parse(spec).unwrap_or(DEFAULT)
    }

    #[test]
    fn host_ports_are_plain_numbers_from_1024() {
        assert_eq!(host_port("8080"), Some(8080));
        assert_eq!(host_port("1024"), Some(1024));
        assert_eq!(host_port("65535"), Some(65535));
        assert_eq!(host_port("80"), None);
        assert_eq!(host_port("65536"), None);
        assert_eq!(host_port("+8080"), None);
        assert_eq!(host_port("8o80"), None);
        assert_eq!(host_port(""), None);
    }

    #[test]
    fn a_rule_names_an_address_and_a_port() {
        for spec in ["127.0.0.1:*", "127.0.0.1:8080", "0.0.0.0:8080"] {
            assert_eq!(
                parse(spec).map(|r| r.to_string()).ok().as_deref(),
                Some(spec)
            );
        }
        for spec in [
            "8080",           // which address?
            "0.0.0.0:*",      // every port, for other machines
            "192.0.2.1:8080", // an address other than the two
            "[::]:8080",
            "0.0.0.0:80", // a privileged port
            "0.0.0.0:8080/tcp",
            "0.0.0.0:",
        ] {
            assert!(parse(spec).is_err(), "{spec}");
        }
    }

    #[test]
    fn a_port_listens_where_a_rule_covers_it() {
        let rules = [rule("127.0.0.1:9090"), rule("0.0.0.0:8080")];
        assert_eq!(listen_address(&rules, 9090), Some(Address::Loopback));
        assert_eq!(listen_address(&rules, 8080), Some(Address::All));
        assert_eq!(listen_address(&rules, 5432), None);
        // 0.0.0.0 includes 127.0.0.1, whatever else covers the port
        let rules = [rule("127.0.0.1:*"), rule("0.0.0.0:8080")];
        assert_eq!(listen_address(&rules, 8080), Some(Address::All));
        assert_eq!(listen_address(&rules, 5432), Some(Address::Loopback));
        assert_eq!(listen_address(&[], 8080), None);
    }

    #[test]
    fn rules_are_published_and_unpublished() {
        let state = std::env::temp_dir().join(format!("virtgpu-ports-{}", std::process::id()));
        let _ = fs::remove_dir_all(&state);
        let kit = Kit {
            exe: PathBuf::from("/x/X.app/Contents/MacOS/virtgpu-container"),
            bundle: PathBuf::from("/x/X.app/Contents"),
            state: state.clone(),
        };
        let _ = fs::create_dir_all(kit.machine());
        let listed = |kit: &Kit| -> Vec<String> {
            let rules = rules(kit).unwrap_or_default();
            rules.iter().map(Rule::to_string).collect()
        };
        assert_eq!(listed(&kit), ["127.0.0.1:*"], "with nothing configured");

        assert!(publish(&kit, "0.0.0.0:8080").is_ok());
        assert!(publish(&kit, "0.0.0.0:8080").is_ok(), "twice is once");
        assert_eq!(listed(&kit), ["127.0.0.1:*", "0.0.0.0:8080"]);

        assert!(unpublish(&kit, "127.0.0.1:8080").is_err(), "no such rule");
        assert!(unpublish(&kit, "127.0.0.1:*").is_ok());
        assert!(unpublish(&kit, "0.0.0.0:8080").is_ok());
        assert!(listed(&kit).is_empty(), "an empty list stays empty");
        assert!(unpublish(&kit, "0.0.0.0:8080").is_err(), "gone already");

        assert!(publish(&kit, "127.0.0.1:*").is_ok());
        assert_eq!(listed(&kit), ["127.0.0.1:*"]);

        // a file that cannot be read is not "nothing configured"
        let _ = fs::write(kit.ports_file(), [0xff]);
        assert!(rules(&kit).is_err());
        assert!(publish(&kit, "0.0.0.0:8080").is_err());
        let _ = fs::remove_dir_all(&state);
    }
}
