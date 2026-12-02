//! Things `up` prepares on the Mac before the VM starts: identity, Ignition, the VM disk.

use std::fs;
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;

use rustix::fs::Mode;
use rustix::process::umask;
use sha2::{Digest, Sha256};

use crate::kit::paths::Kit;
use crate::kit::pins;
use crate::ui::{Context, Result, bail, log};

/// Run `f` with umask 077 (children started inside inherit it).
fn with_private_umask<T>(f: impl FnOnce() -> T) -> T {
    let old = umask(Mode::from_raw_mode(0o077));
    let out = f();
    umask(old);
    out
}

fn write_private(path: &Path, data: &[u8]) -> Result<()> {
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .ctx(format!("writing {}", path.display()))?;
    f.write_all(data).ctx(format!("writing {}", path.display()))
}

fn random_hex(bytes: usize) -> Result<String> {
    let mut buf = vec![0u8; bytes];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut buf))
        .ctx("reading /dev/urandom")?;
    Ok(buf.iter().map(|b| format!("{b:02x}")).collect())
}

/// The VM's ssh identity and gvproxy's API token (secrets/, mode 600).
pub fn ensure_identity(kit: &Kit) -> Result<()> {
    let key = kit.ssh_key();
    if !key.is_file() {
        let status = with_private_umask(|| {
            Command::new("/usr/bin/ssh-keygen")
                .args([
                    "-q",
                    "-t",
                    "ed25519",
                    "-N",
                    "",
                    "-C",
                    "virtgpu-container-machine",
                    "-f",
                ])
                .arg(&key)
                .stdin(Stdio::null())
                .status()
        })
        .ctx("ssh-keygen")?;
        if !status.success() {
            bail!("ssh-keygen failed");
        }
    }
    let token = kit.gv_token();
    if !token.is_file() {
        write_private(&token, random_hex(32)?.as_bytes())?;
    }
    for p in [&key, &token] {
        fs::set_permissions(p, fs::Permissions::from_mode(0o600))
            .ctx(format!("chmod {}", p.display()))?;
    }
    Ok(())
}

const IGNITION_HEAD: &str = r#"{
  "ignition": {"version": "3.4.0"},
  "passwd": {"users": [{"name": "core", "sshAuthorizedKeys": [""#;

const IGNITION_TAIL: &str = r#""]}]},
  "storage": {
    "files": [
      {"path": "/etc/hostname", "mode": 420, "overwrite": true, "contents": {"source": "data:,virtgpu-container"}},
      {"path": "/var/lib/systemd/linger/core", "mode": 420, "overwrite": true, "contents": {"source": "data:,"}}
    ],
    "links": [
      {"path": "/etc/systemd/user/sockets.target.wants/podman.socket", "target": "/usr/lib/systemd/user/podman.socket", "overwrite": true, "hard": false}
    ]
  },
  "systemd": {"units": [
    {"name": "zincati.service", "enabled": false},
    {"name": "var-mnt-models.mount", "enabled": true, "contents": "[Unit]\nDescription=models (virtiofs, read-only)\n[Mount]\nWhat=models\nWhere=/var/mnt/models\nType=virtiofs\nOptions=ro,context=\"system_u:object_r:nfs_t:s0\"\n[Install]\nWantedBy=local-fs.target\n"}
  ]}
}"#;

pub fn ignition_text(pubkey: &str) -> Result<String> {
    let key = pubkey.trim_end_matches('\n');
    if key.contains(['"', '\\', '\n']) {
        bail!("unexpected characters in the ssh public key");
    }
    Ok(format!("{IGNITION_HEAD}{key}{IGNITION_TAIL}\n"))
}

pub fn write_ignition(kit: &Kit) -> Result<()> {
    let pubkey = fs::read_to_string(kit.ssh_pub()).ctx("reading the ssh public key")?;
    write_private(&kit.ignition(), ignition_text(&pubkey)?.as_bytes())
}

/// First boot: Fedora CoreOS fetches its Ignition config with one HTTP GET over vsock port 1024,
/// which krunkit connects to run/ignition.sock. `up` answers from a thread while it waits for the
/// guest; the thread ends with the process (podman machine serves Ignition the same way).
pub fn serve_ignition(kit: &Kit) -> Result<()> {
    let body = fs::read(kit.ignition()).ctx("reading ignition.json")?;
    let sock = kit.ign_sock();
    let _ = fs::remove_file(&sock);
    let listener = UnixListener::bind(&sock).ctx(format!("listening on {}", sock.display()))?;
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let _ = answer(stream, &body);
        }
    });
    Ok(())
}

/// Whatever the request, the response is the config (HTTP/1.1, one request per connection).
fn answer(mut s: UnixStream, body: &[u8]) -> io::Result<()> {
    let mut head = [0u8; 4096];
    let _ = s.read(&mut head);
    write!(
        s,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    s.write_all(body)?;
    s.shutdown(Shutdown::Write)
}

fn sha256_file(path: &Path) -> Result<String> {
    let mut f = fs::File::open(path).ctx(format!("reading {}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f
            .read(&mut buf)
            .ctx(format!("reading {}", path.display()))?;
        match buf.get(..n) {
            Some([]) | None => break,
            Some(chunk) => hasher.update(chunk),
        }
    }
    Ok(hasher
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}

/// Expand the pinned FCOS image into a sparse VM disk.
pub fn prepare_disk(kit: &Kit) -> Result<()> {
    let gz = kit.fcos_image();
    if !gz.is_file() {
        // Not the formula by name: Homebrew removes an image that the tap's cask no longer names,
        // which is this one once the tap has a release that pins a newer Fedora CoreOS, and
        // that release's tap no longer has the formula. Reinstalling the cask installs the
        // image of the release it brings.
        let reinstall = kit
            .cask()
            .map(|c| format!(" (brew reinstall {c} installs it)"));
        bail!(
            "Fedora CoreOS {} is missing: {}{}",
            pins::FCOS_RELEASE,
            gz.display(),
            reinstall.unwrap_or_default()
        );
    }
    if sha256_file(&gz)? != pins::FCOS_RAW_GZ_SHA256 {
        bail!(
            "FCOS image does not match the pinned sha256: {}",
            gz.display()
        );
    }
    let raw = kit.fcos_raw();
    let gib = pins::machine_disk_gib()?;
    log(format!(
        "expanding FCOS {} to {} ({gib} GiB sparse)",
        pins::FCOS_RELEASE,
        raw.display()
    ));
    let part = kit.fcos_raw_part();
    {
        let mut out = fs::File::create(&part).ctx(format!("creating {}", part.display()))?;
        let mut dec =
            flate2::read::GzDecoder::new(fs::File::open(&gz).ctx("opening the FCOS image")?);
        io::copy(&mut dec, &mut out).ctx("expanding the FCOS image")?;
        let size = gib.saturating_mul(1 << 30);
        if out.metadata().map(|m| m.len()).unwrap_or(0) < size {
            out.set_len(size).ctx("extending the VM disk")?;
        }
    }
    fs::rename(&part, &raw).ctx("moving the VM disk into place")?;
    // keep the VM disk out of Time Machine
    let _ = Command::new("/usr/bin/tmutil")
        .arg("addexclusion")
        .arg(&raw)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    fs::write(kit.firstboot_mark(), b"").ctx("writing the first-boot marker")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ignition_is_valid_json_with_the_key() {
        let text =
            ignition_text("ssh-ed25519 AAAAC3Nza virtgpu-container-machine\n").unwrap_or_default();
        let v: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
        assert_eq!(
            v.pointer("/passwd/users/0/sshAuthorizedKeys/0")
                .and_then(|k| k.as_str()),
            Some("ssh-ed25519 AAAAC3Nza virtgpu-container-machine")
        );
        assert_eq!(
            v.pointer("/ignition/version").and_then(|k| k.as_str()),
            Some("3.4.0")
        );
        assert!(text.ends_with("}\n"));
        assert!(ignition_text("bad\"key").is_err());
    }
}
