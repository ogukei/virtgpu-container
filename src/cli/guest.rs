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

/// `s` as one word of a POSIX shell command line.
fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Runs in the guest as root. Fedora CoreOS's root is a read-only composefs image, so a mount
/// point such as /Users/... cannot be created on it. ostree's `root.transient-ro` puts a tmpfs
/// layer over the root that stays read-only for everybody, except in a mount namespace that
/// lifts the flag for itself; the setting is read in the initramfs, hence the reboot.
/// Prints "staged" when the setting was just added and the VM has to restart.
/// The copy in /etc replaces the file in /usr/lib as a whole and is not refreshed afterwards;
/// CI stops the build when Fedora CoreOS changes its file (ci/check-fcos-root-config.sh).
const TRANSIENT_ROOT: &str = r#"findmnt -no OPTIONS / | grep -q upperdir= && exit 0
conf=/etc/ostree/prepare-root.conf
grep -qs '^transient-ro *= *true' "$conf" || {
  { cat /usr/lib/ostree/prepare-root.conf && printf '\n[root]\ntransient-ro = true\n'; } > "$conf.tmp" && mv "$conf.tmp" "$conf"
} || exit 1
out=$(rpm-ostree initramfs-etc --track="$conf" 2>&1) || exit 1
case "$out" in *"No changes"*) exit 1 ;; esac
echo staged"#;

/// Runs in the guest as root: $1 = directory, $2 = virtio-fs tag, $3 = ro | rw. The directory
/// is created in the root's tmpfs layer, from a private mount namespace (see TRANSIENT_ROOT).
const MOUNT_SHARE: &str = r#"mountpoint -q "$1" && exit 0
[ -d "$1" ] || unshare -m sh -c 'mount -o remount,rw,bind / && mkdir -p "$1"' sh "$1" || exit 1
mount -t virtiofs -o "$3",context=system_u:object_r:nfs_t:s0 "$2" "$1""#;

/// Make sure the guest can create mount points for the shares. True when the VM has to restart
/// for that.
pub fn stage_transient_root(kit: &Kit) -> bool {
    let out = ssh::run_capture(kit, &format!("sudo sh -c {}", sh_quote(TRANSIENT_ROOT)));
    if !out.ok {
        warn("guest: could not prepare the root for shared directories");
    }
    out.ok && out.stdout.contains("staged")
}

/// Mount each share at the path it has on the Mac, so that a `-v` or a compose file written for
/// the Mac works unchanged.
pub fn mount_shares(kit: &Kit) {
    for (i, s) in shares::active(kit).iter().enumerate() {
        let remote = format!(
            "sudo sh -c {} sh {} {} {}",
            sh_quote(MOUNT_SHARE),
            sh_quote(&s.dir),
            shares::tag(i),
            s.mode()
        );
        if ssh::run(kit, &[], &remote) {
            log(format!("share: {} ({})", s.dir, s.label()));
        } else {
            warn(format!("guest: could not mount the share {}", s.dir));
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

/// The identity of the guest image this bundle was released with (its manifest names it).
fn manifest_guest_image(kit: &Kit) -> Option<String> {
    let text = std::fs::read_to_string(kit.bundle.join("manifest.json")).ok()?;
    let v: serde_json::Value = serde_json::from_str(&text).ok()?;
    v.get("guest_image")?.as_str().map(str::to_owned)
}

/// Load the bundle's guest image into the VM over the management ssh (the same rootless podman
/// that the API socket serves), unless the VM already has that image: the image carries its
/// identity as a label, and a release that did not change the image names the same one. No
/// third-party CLI is involved: the archive is piped into `podman load` as its stdin. The image
/// also gets the tag `latest`, so that it can be named without the llama.cpp commit.
pub fn autoload_image(kit: &Kit) {
    let archive = kit.bundle.join("guest-image.oci.tar");
    let tag = pins::GUEST_IMAGE_TAG;
    if !archive.is_file() {
        return;
    }
    let want = manifest_guest_image(kit).unwrap_or_default();
    let have = ssh::run_capture(
        kit,
        &format!(
            "podman image inspect --format '{{{{index .Config.Labels \"org.virtgpu-container.guest-image\"}}}}' {tag}"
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
        .arg(format!(
            "podman load && podman tag {tag} {}:latest",
            pins::GUEST_IMAGE_NAME
        ))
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
    fn sh_quote_keeps_one_word() {
        assert_eq!(sh_quote("/Users/me/My Models"), "'/Users/me/My Models'");
        assert_eq!(sh_quote("/Users/me/it's"), "'/Users/me/it'\\''s'");
    }

    #[test]
    fn nft_rules() {
        let s = nft_script(&["192.168.1.7".into(), "10.0.0.2".into()], &[]);
        assert!(s.contains("ip daddr { 192.168.1.7,10.0.0.2 } counter drop"));
        assert!(!s.contains("ip6 daddr"));
        assert!(s.starts_with("sudo nft -f - <<'NFT'\n"));
        assert!(s.ends_with("\nNFT"));
    }
}
