//! ssh to the guest over vsock: krunkit proxies run/ssh-vsock.sock to the guest's vsock port 22,
//! where systemd's ssh generator makes sshd listen. Independent of gvproxy, so `down` can always
//! ask the guest to power off cleanly. Fixed options, never the user's ~/.ssh/config or agent.
//!
//! ssh runs ProxyCommand through $SHELL: it is pinned to /bin/sh (the user's login shell may be
//! anything, e.g. fish, and is not something cli.sb should have to allow), and the socket path is
//! quoted by sh rules (the default state directory contains a space).

use std::process::{Command, Stdio};

use crate::kit::paths::Kit;

/// Quote for /bin/sh: everything inside single quotes, `'` as `'\''`.
pub fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// `ssh ... core@virtgpu-container`, ready for a remote command (`extra` are ssh options).
pub fn command(kit: &Kit, extra: &[&str]) -> Command {
    let mut cmd = Command::new("/usr/bin/ssh");
    cmd.env("SHELL", "/bin/sh")
        .arg("-F")
        .arg("/dev/null")
        .arg("-i")
        .arg(kit.ssh_key())
        .arg("-o")
        .arg(format!(
            "UserKnownHostsFile=\"{}\"",
            kit.known_hosts().display()
        ));
    for opt in [
        "StrictHostKeyChecking=accept-new",
        "IdentitiesOnly=yes",
        "IdentityAgent=none",
        "ForwardAgent=no",
        "ClearAllForwardings=yes",
        "PermitLocalCommand=no",
        "BatchMode=yes",
        "ConnectTimeout=5",
        "LogLevel=ERROR",
    ] {
        cmd.arg("-o").arg(opt);
    }
    cmd.arg("-o").arg(format!(
        "ProxyCommand=/usr/bin/nc -U {}",
        sh_quote(&kit.ssh_vsock().to_string_lossy())
    ));
    cmd.args(extra);
    cmd.arg("core@virtgpu-container");
    cmd
}

/// Run a remote command quietly; true on success.
pub fn run(kit: &Kit, extra: &[&str], remote: &str) -> bool {
    command(kit, extra)
        .arg(remote)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Run a remote command; its success and its stdout and stderr together (lossy UTF-8).
pub fn run_capture(kit: &Kit, remote: &str) -> (bool, String) {
    match command(kit, &[]).arg(remote).stdin(Stdio::null()).output() {
        Ok(out) => {
            let mut s = String::from_utf8_lossy(&out.stdout).into_owned();
            s.push_str(&String::from_utf8_lossy(&out.stderr));
            (out.status.success(), s)
        }
        Err(e) => (false, e.to_string()),
    }
}

/// Run a remote command and return its stdout and stderr together (lossy UTF-8).
pub fn output(kit: &Kit, remote: &str) -> String {
    match command(kit, &[]).arg(remote).stdin(Stdio::null()).output() {
        Ok(out) => {
            let mut s = String::from_utf8_lossy(&out.stdout).into_owned();
            s.push_str(&String::from_utf8_lossy(&out.stderr));
            s
        }
        Err(e) => e.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn quoting() {
        assert_eq!(
            sh_quote("/Users/me/Library/Application Support/virtgpu-container/run/ssh-vsock.sock"),
            "'/Users/me/Library/Application Support/virtgpu-container/run/ssh-vsock.sock'"
        );
        assert_eq!(sh_quote("a'b"), "'a'\\''b'");
    }
}
