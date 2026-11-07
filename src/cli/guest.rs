//! What `up` does inside the guest over the management ssh, and the guest image load.

use std::net::IpAddr;
use std::process::Stdio;

use crate::kit::paths::Kit;
use crate::kit::{pins, shares, ssh};
use crate::ui::{log, sanitize, warn};

/// The Mac's own addresses (not loopback, not link-local).
fn host_addresses() -> (Vec<String>, Vec<String>) {
    let mut v4 = Vec::new();
    let mut v6 = Vec::new();
    for iface in if_addrs::get_if_addrs().unwrap_or_default() {
        match iface.ip() {
            IpAddr::V4(a) if !a.is_loopback() => push_unique(&mut v4, a.to_string()),
            IpAddr::V6(a) if !a.is_loopback() && !a.is_unicast_link_local() => {
                push_unique(&mut v6, a.to_string())
            }
            _ => {}
        }
    }
    (v4, v6)
}

fn push_unique(v: &mut Vec<String>, s: String) {
    if !v.contains(&s) {
        v.push(s);
    }
}

fn nft_script(v4: &[String], v6: &[String]) -> String {
    let r4 = if v4.is_empty() {
        String::new()
    } else {
        format!("ip daddr {{ {} }} counter drop", v4.join(","))
    };
    let r6 = if v6.is_empty() {
        String::new()
    } else {
        format!("ip6 daddr {{ {} }} counter drop", v6.join(","))
    };
    format!(
        "sudo nft -f - <<'NFT'\ntable inet virtgpu_container\ndelete table inet virtgpu_container\ntable inet virtgpu_container {{\n  chain output {{ type filter hook output priority 0; policy accept;\n    {r4}\n    {r6}\n  }}\n}}\nNFT"
    )
}

/// The VM reaches the Internet through gvproxy's NAT, which also makes the Mac's own addresses
/// reachable (services bound to 0.0.0.0). Seatbelt cannot express "the host's IPs", so an
/// nftables output filter in the guest drops them (re-applied on every up; a root inside the VM
/// could remove it — containers cannot).
pub fn block_host_ips(kit: &Kit) {
    let (v4, v6) = host_addresses();
    if v4.is_empty() && v6.is_empty() {
        return;
    }
    if ssh::run(kit, &[], &nft_script(&v4, &v6)) {
        let mut shown = v4.join(",");
        if !v6.is_empty() {
            shown.push(' ');
            shown.push_str(&v6.join(","));
        }
        log(format!("guest: host addresses blocked ({shown})"));
    } else {
        warn("guest: could not install the nftables host-address filter");
    }
}

/// Every container in this VM gets /dev/dri by default (the VM exists for the GPU). Ignition
/// writes it for new VMs; this keeps older VMs in step and is idempotent.
pub fn default_devices(kit: &Kit) {
    let remote = r#"f=/etc/containers/containers.conf.d/10-virtgpu-container.conf; c=$(printf "[containers]\ndevices = [\"/dev/dri\"]"); if [ ! -f "$f" ] || [ "$(cat "$f")" != "$c" ]; then sudo mkdir -p /etc/containers/containers.conf.d && printf "%s\n" "$c" | sudo tee "$f" >/dev/null && systemctl --user try-restart podman.service 2>/dev/null; fi; test -f "$f""#;
    if !ssh::run(kit, &[], remote) {
        warn("guest: could not set the default /dev/dri device");
    }
}

pub fn mount_shares(kit: &Kit) {
    for s in shares::read(kit) {
        let n = &s.name;
        let remote = format!(
            "sudo mkdir -p /var/mnt/{n} && {{ mountpoint -q /var/mnt/{n} || sudo mount -t virtiofs -o ro,context=\"system_u:object_r:nfs_t:s0\" share-{n} /var/mnt/{n}; }}"
        );
        if ssh::run(kit, &[], &remote) {
            log(format!("guest: /mnt/{n} <- {} (read-only)", s.dir));
        } else {
            warn(format!("guest: could not mount share {n}"));
        }
    }
}

/// One line about the guest: kernel, GPU device nodes, podman socket state.
pub fn summary(kit: &Kit) -> String {
    let out = ssh::output(
        kit,
        r#"echo "$(uname -r) $(ls /dev/dri 2>/dev/null | tr "\n" " ")"; systemctl --user is-active podman.socket"#,
    );
    sanitize(&out).replace('\n', " ")
}

fn manifest_tag(kit: &Kit) -> Option<String> {
    let text = std::fs::read_to_string(kit.bundle.join("manifest.json")).ok()?;
    let v: serde_json::Value = serde_json::from_str(&text).ok()?;
    v.get("tag")?.as_str().map(str::to_owned)
}

/// Load the release's guest image into the VM over the management ssh (the same rootless podman
/// that the API socket serves), unless the VM already has this release's build of it. No
/// third-party CLI is involved: the archive is piped into `podman load` as its stdin.
pub fn autoload_image(kit: &Kit) {
    let archive = kit.bundle.join("guest-image.oci.tar");
    let tag = pins::GUEST_IMAGE_TAG;
    if !archive.is_file() {
        return;
    }
    let want = manifest_tag(kit).unwrap_or_default();
    let have = ssh::run_capture(
        kit,
        &format!(
            "podman image inspect --format '{{{{index .Config.Labels \"org.virtgpu-container.release\"}}}}' {tag}"
        ),
    );
    let have = have.stdout.trim();
    if !have.is_empty() && have == want {
        return;
    }
    log(format!(
        "loading guest image {tag} ({want}) into the VM (podman load over ssh)"
    ));
    let Ok(file) = std::fs::File::open(&archive) else {
        warn(format!("cannot read {}", archive.display()));
        return;
    };
    let ok = ssh::command(kit, &[])
        .arg("podman load")
        .stdin(Stdio::from(file))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success());
    if !ok {
        warn("could not load the guest image (podman load over ssh)");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nft_rules() {
        let s = nft_script(&["192.168.1.7".into(), "10.0.0.2".into()], &[]);
        assert!(s.contains("ip daddr { 192.168.1.7,10.0.0.2 } counter drop"));
        assert!(!s.contains("ip6 daddr"));
        assert!(s.starts_with("sudo nft -f - <<'NFT'\n"));
        assert!(s.ends_with("\nNFT"));
    }
}
