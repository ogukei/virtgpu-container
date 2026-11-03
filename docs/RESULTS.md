# Results

## 2026-11-03 — first end-to-end run (release v0.0.1-dev.1)

Host: Mac mini (Mac16,11), Apple M4 Pro, 64 GiB, macOS 26.7.1 (25G241). Bundle built on the
GitHub-hosted `macos-26` runner (Xcode 26.6), ad-hoc signed. Everything ran under the development
Seatbelt envelope (`dev/dev.sb`, deny default) as the non-admin `agent` user.

| component | version |
| --- | --- |
| llama.cpp (host backend, native llama-bench, guest frontend) | `3f8af15a` |
| virglrenderer (kpouget `main-macos`, APIR) | `40a802c0` |
| libkrun-efi | 1.19.7 |
| krunkit | v1.3.2 (EDK2 `9ba725c2…`) |
| MoltenVK / libepoxy (bundled from Homebrew bottles) | 1.4.2 / 1.5.10 |
| gvproxy | v0.9.0 |
| Fedora CoreOS (guest) | 44.20261023.3.1, kernel 7.2.11-200.fc44.aarch64, podman 5.8.9 |
| podman client on the Mac (dev only, unpacked release) | 6.1.4 |

Scaffold success criteria:

1. `lsof` on krunkit shows the bundled `lib/libvirglrenderer.1.dylib` (plus `libkrun-efi`,
   `libMoltenVK`, `libggml-metal`). ✔
2. `podman run --rm --device /dev/dri … llama-bench --list-devices` →
   `[virtgpu] MTL0: Apple M4 Pro (53084 MiB, 53083 MiB free)` (Venus capset, APIR handshake guest 0.2 / host 0.1). ✔
3. Ratio virtgpu / native with Llama 3.2 3B Instruct Q4_K_M (bartowski, 1.87 GiB), `-p 512 -n 128 -r 3 -ngl 99`: ✔

   | test  | native (Metal) t/s | virtgpu (container) t/s | ratio |
   | ----- | -----------------: | ----------------------: | ----: |
   | pp512 | 872.53 ± 3.55      | 873.78 ± 0.27           | 1.00  |
   | tg128 | 95.39 ± 0.16       | 92.12 ± 0.33            | 0.97  |

   Upstream's reference on an M-series Mac: pp512 ≈ 991, tg128 ≈ 86 (docs/backend/VirtGPU/development.md).
4. Host logs: `apir-virgl.log` has the APIR backend load, `apir-ggml.log` has
   `ggml_metal_init: picking default device: Apple M4 Pro`. ✔

Notes: `/dev/dri` worked with neither `--security-opt label=disable` nor any SELinux boolean
change; the models virtiofs mount needs `context="system_u:object_r:nfs_t:s0"`. First boot to
Ignition applied: ~30 s. Seatbelt cannot be nested, so inside `dev.sb` the kit profile is not
applied (see `docs/README.md`).

### Same day, production profile

The same run repeated with `virtgpu` outside the development envelope, so every kit process ran
under `profiles/kit.sb` (gvproxy with the loopback-deny fragment): `--list-devices` shows the
Metal device, ratio pp512 0.99 / tg128 0.97, and `profiles/tests.sh` passes all 17 checks under
`kit.sb`. The kit processes survive the end of the SSH session that started them.

### Per-process profiles (same day)

With `profiles/krunkit.sb`, `helper.sb` and `llama-bench.sb` (no IP network; only gvproxy may
reach the outside) appended to `kit.sb` per process: fresh first boot after `virtgpu reset`
(Ignition served by the helper under its fragment), `--list-devices` OK, ratio pp512 0.99 /
tg128 0.97, acceptance tests 17/17. No process ever attempted a denied network operation.
Policy (owner decision): profiles keep some slack; harmless allowances stay even if unused,
risky operations are closed (XPC-mediated writes, launchd persistence, Launch Services /
Apple Events, task ports, home reads, writes and unix sockets outside the state directory,
IP network for everything but gvproxy).

### Hardening pass (same day)

- `kit.sb` denies exec of `sudo` / `su` / `login` and reads of `/dev/disk*` / `/dev/rdisk*` (both verified denied).
- krunkit's fragment denies the keychain services (`SecurityServer`, `securityd.xpc`).
- SBPL cannot deny the Mac's own LAN addresses (remote-ip host must be `*` or `localhost`), so
  `virtgpu up` installs an nftables output filter in the guest: from the VM, the Mac's LAN sshd is
  unreachable (packets counted and dropped), the Internet is reachable, and gvproxy's gateway API
  (192.168.127.1:80) is reachable but token-protected.
- Cycle after these changes: ratio pp512 0.99 / tg128 0.97, acceptance tests 17/17.

### Docker CLI compatibility (2026-11-04)

With the static Docker CLI 29.9.2 on the Mac: `virtgpu context` creates a docker context,
`docker --context ggml-virt info` reports podman 5.8.9 (rootless, SELinux), `docker run --device
/dev/dri` enumerates the Metal device, `docker run -d -p 8080:8080 … llama-server` serves
`/health` inside the VM. Published ports do not reach the Mac yet (the VM-side podman does not ask
gvproxy to forward them); a host-side port forwarder is required for the Docker Desktop-like `-p`.
`virtgpu down` now powers the guest off cleanly (a SIGTERM shutdown had zero-length overlay
metadata files on XFS and broke the guest's podman storage).

### Use-case pass (2026-11-04)

Docker Desktop-style workflow verified with the static Docker CLI 29.9.2 against the kit's VM:
`virtgpu up --share <dir>` (read-only virtiofs at `/mnt/<name>`, SELinux context `nfs_t`),
`docker --context ggml-virt run -d --device /dev/dri -p 8080:8080 … llama-server` reachable from
the Mac at `127.0.0.1:8080` (`/health`, a GPU completion), the port is unpublished when the
container stops, `virtgpu down` powers the guest off cleanly. The publishing is done by
`virtgpu-helper port-forwarder` (events stream → gvproxy host-side API), bound to loopback only.
`virtgpu model` was dropped: models live in shared directories or are fetched inside containers.

### Release v0.0.1-dev.4 (2026-11-04)

CLI renamed to `ggml-virt` (up / down / status / socket / context; fetch / reset / ssh / logs).
Verified on the Mac mini with the CI-built release: user bundle 18 MB without llama-bench
(backend + Metal + base only), devtools overlay 10 MB (llama-bench + libllama, extracted by
`ggml-virt fetch` on the dev Mac), `export DOCKER_HOST=$(ggml-virt socket)` → `docker ps` /
`docker run --device /dev/dri`, published ports via the CI-built forwarder, the image entrypoint
(`IMAGE llama-bench …` runs the tool, `IMAGE -m …` runs llama-server, without `--device /dev/dri`
it prints a hint and GGML falls back to the CPU), `dev/bench.sh`: pp512 1.00 / tg128 0.98.

### Host-safety pass (2026-11-04)

Independent review before running on the owner's own account found one blocker (ssh options
word-split on the default state path with a space) and a design gap (the whole state directory was
writable by the sandboxed processes, so a compromised krunkit could have tampered with what the
unsandboxed CLI reads: shares, generated profiles, pid files, log targets, secrets). Fixed and
verified on the Mac mini: the state directory is split into CLI-owned (`machine/ secrets/ releases/
models/`) and kit-writable (`run/ log/ disk/ tmp/`) parts enforced by `kit.sb`; secrets are
unreadable to kit processes except gvproxy's token and ssh key; each process body runs via
`sandboxed <profile> start_<name>` (CLI re-entered under `sandbox-exec`); pid files are validated;
root is refused; `fetch` validates tags and asset names and never puts the PAT in argv; ssh uses
`-F /dev/null` with no agent or forwardings. Verified with a state path containing a space
(`.../Application Support/ggml-virt`): first boot, `-p` from the Mac, trust-boundary probes
(secrets denied, `machine/` not writable, `run/` writable), acceptance tests 17/17 under the
generated base profile; the development envelope and `dev/bench.sh` (0.99 / 0.97) still work.
