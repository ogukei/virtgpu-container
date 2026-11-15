//! `network port allow PORT` / `network port deny PORT` / `network port ls`: the host ports that
//! other machines may reach. A published port listens on the Mac's 127.0.0.1; one in this list
//! listens on all of the Mac's addresses instead.
//!
//! One CLI-owned file, machine/network-ports, with a port per line. The port forwarder reads it
//! each time it has to choose the address of a port, and the CLI tells it when the list changed
//! (SIGHUP), so that the ports of running containers move at once. Which address a port gets is
//! decided there and nowhere else: Seatbelt cannot tell 127.0.0.1 from the Mac's other addresses
//! in a bind rule (profiles/kit.sb).

use std::fs;
use std::path::Path;

use crate::kit::paths::Kit;
use crate::ui::{Context, Result, bail};

/// A host port that is forwarded to the Mac at all: a plain number, not a privileged port.
pub fn host_port(port: &str) -> Option<u16> {
    if port.is_empty() || !port.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    port.parse().ok().filter(|n| *n >= 1024)
}

/// The ports listed in the file at `path`; none when it does not exist.
pub fn read(path: &Path) -> Vec<u16> {
    fs::read_to_string(path)
        .map(|t| t.lines().filter_map(host_port).collect())
        .unwrap_or_default()
}

fn write(path: &Path, ports: &[u16]) -> Result<()> {
    let text: String = ports.iter().map(|p| format!("{p}\n")).collect();
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, text).ctx(format!("writing {}", path.display()))?;
    fs::rename(&tmp, path).ctx(format!("writing {}", path.display()))
}

fn parse(port: &str) -> Result<u16> {
    host_port(port).ctx(format!(
        "network: the port must be a number from 1024 to 65535: {port}"
    ))
}

pub fn allowed(kit: &Kit) -> Vec<u16> {
    read(&kit.network_ports_file())
}

/// `network port allow PORT`.
pub fn allow(kit: &Kit, port: &str) -> Result<u16> {
    let port = parse(port)?;
    let mut ports = allowed(kit);
    if !ports.contains(&port) {
        ports.push(port);
        ports.sort_unstable();
        write(&kit.network_ports_file(), &ports)?;
    }
    Ok(port)
}

/// `network port deny PORT`.
pub fn deny(kit: &Kit, port: &str) -> Result<u16> {
    let port = parse(port)?;
    let ports = allowed(kit);
    if !ports.contains(&port) {
        bail!("network: port {port} is not allowed (see: virtgpu-container network port ls)");
    }
    let kept: Vec<u16> = ports.into_iter().filter(|p| *p != port).collect();
    write(&kit.network_ports_file(), &kept)?;
    Ok(port)
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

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
    fn a_port_is_allowed_until_it_is_denied() {
        let state = std::env::temp_dir().join(format!("virtgpu-network-{}", std::process::id()));
        let _ = fs::remove_dir_all(&state);
        let kit = Kit {
            exe: PathBuf::from("/x/X.app/Contents/MacOS/virtgpu-container"),
            bundle: PathBuf::from("/x/X.app/Contents"),
            state: state.clone(),
        };
        let _ = fs::create_dir_all(kit.machine());
        assert!(allowed(&kit).is_empty(), "nothing is allowed at first");

        assert_eq!(allow(&kit, "8080").ok(), Some(8080));
        assert_eq!(allow(&kit, "3000").ok(), Some(3000));
        assert_eq!(allow(&kit, "8080").ok(), Some(8080));
        assert_eq!(allowed(&kit), vec![3000, 8080]);
        assert!(allow(&kit, "80").is_err(), "a privileged port");

        assert_eq!(deny(&kit, "8080").ok(), Some(8080));
        assert_eq!(allowed(&kit), vec![3000]);
        assert!(deny(&kit, "8080").is_err(), "not allowed any more");
        let _ = fs::remove_dir_all(&state);
    }
}
