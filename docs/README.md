# virtgpu-container — usage

GGML (llama.cpp) runs inside a Linux container in a Fedora CoreOS VM (krunkit); every GGML op is
forwarded over virtio-gpu to the host, where `libggml-virtgpu-backend` → `libggml-metal` runs it on
the Apple GPU. Your own `docker` or `podman` CLI talks to the VM through a Docker-compatible API
socket. Docker Desktop keeps working alongside: the kit is a second engine, the one with the GPU.

Nothing is installed on the host; the kit is a relocatable directory, and it only writes to its
state directory.

## Requirements

- Apple Silicon Mac, macOS 26 or later, and a `docker` (Docker Desktop) or `podman` CLI.
- Memory: the VM takes 4 GiB; the model and its KV cache sit on the GPU side, in the Mac's unified
  memory, next to it. As a guide, Gemma 3 4B (Q4_K_M, 2.5 GB) runs on a 16 GB Mac and Gemma 3 27B
  (Q8_0, 28.7 GB) on a 64 GB Mac. Metal lets the GPU use only part of the memory: `--entrypoint
  llama-bench ... --list-devices` prints how much (53 GB on a 64 GB Mac). Upstream krunkit
  caps VM memory plus GPU shared memory at 64 GiB in total; the kit's krunkit lifts that cap on
  Macs whose Hypervisor.framework supports a 40-bit guest address space (macOS 15 or later; not
  the base M1), so the GPU side can use the Mac's memory up to Metal's limit. Checked on a 64 GB
  Mac; models larger than 64 GB are untested (no hardware). Details:
  [64GIB-LIMIT.md](64GIB-LIMIT.md). Activity Monitor overstates krunkit's memory: [MEMORY.md](MEMORY.md).
- Disk: about 1.1 GB for the installation (including the 1 GB Fedora CoreOS image), plus the VM
  disk: a sparse file of at most 60 GiB that grows as the VM writes (images, volumes, models
  fetched inside containers). Deleting files inside the VM may not give the space back;
  `virtgpu-container reset` does. Models shared with `--share` stay on the Mac's
  disk and use no VM disk.

### VM size

Set at `virtgpu-container up` (not saved: the next `up` without them uses the defaults again).

| variable | default | |
|----------|---------|---|
| `VIRTGPU_CONTAINER_MEMORY_MIB` | 4096 | VM memory (the model does not live here); more leaves less of the 64 GiB cap for the GPU and keeps more page cache resident after a container stops |
| `VIRTGPU_CONTAINER_CPUS` | 4 | VM CPUs |
| `VIRTGPU_CONTAINER_DISK_GIB` | 60 | VM disk size; only when the disk is created (first `up` after `reset`) |

```sh
virtgpu-container down
VIRTGPU_CONTAINER_MEMORY_MIB=16384 virtgpu-container up
```

## Quickstart

```sh
virtgpu-container up                                  # first boot ~2 minutes (Fedora CoreOS + Ignition)
export DOCKER_HOST="$(virtgpu-container socket)"      # the API socket URL, see "Connecting" below
docker run --rm -p 8080:8080 -v /mnt/models:/models:ro \
  localhost/llama-cpp-virtgpu:<commit> -m /models/model.gguf
curl http://127.0.0.1:8080/health             # published ports appear on the Mac's loopback
virtgpu-container down                                # clean guest power-off
```

- A ready-made chat server (Gemma 3 4B, web UI + OpenAI-compatible API): [examples/](../examples/README.md).
- Large models (e.g. Gemma 3 27B Q8_0, 28.7 GB): keep them in a directory on the Mac and share it,
  rather than downloading them into the VM with `-hf`. They survive `virtgpu-container reset`, use no
  VM disk, and other tools on the Mac can use the same files:

  ```sh
  hf download ggml-org/gemma-3-27b-it-GGUF gemma-3-27b-it-Q8_0.gguf --local-dir ~/gguf
  virtgpu-container up --share ~/gguf            # read-only at /mnt/gguf in the VM
  docker run --rm -p 8080:8080 -v /mnt/gguf:/models:ro \
    localhost/llama-cpp-virtgpu:<commit> -m /models/gemma-3-27b-it-Q8_0.gguf -ngl 99 -c 8192
  ```
- Every container in this VM gets the GPU device (`/dev/dri`) by default: the VM's podman is
  configured with `devices = ["/dev/dri"]`, so no `--device` flag is needed.
- Models: share a directory read-only with `virtgpu-container up --share ~/my-models` (visible at
  `/mnt/my-models`; the VM's root is immutable, so Mac paths are not mirrored, use the `/mnt/...`
  path in `-v`; `--unshare my-models` removes it; shares change only at start, so `down` first), or let the container fetch them
  (`llama-server -hf <repo>` into a volume). The kit's own `state/models` is `/mnt/models`.
- `-p HOST:GUEST` works like Docker Desktop, bound to `127.0.0.1` only (host ports below 1024
  are not forwarded). From the VM, the Mac's own addresses are blocked (nftables in the
  guest, re-applied on every `up`); the rest of your LAN and the Internet are reachable, as from
  any process of yours.
- The image's entrypoint is `llama-server`; for other tools use `--entrypoint`
  (`docker run --rm --entrypoint llama-bench localhost/llama-cpp-virtgpu:<commit> --list-devices`).
- `virtgpu-container status` shows processes, published ports and shares; `virtgpu-container logs <name> [lines]`,
  `virtgpu-container ssh`, `virtgpu-container reset` (wipe the VM disk) are there when something is wrong;
  `virtgpu-container update-vm` brings the VM's OS to this release's (see Updates).
- Nothing is ever meant to be `eval`ed into your shell: `virtgpu-container socket` prints a URL and that is all.

## Connecting your CLI

`virtgpu-container socket` prints the Docker-compatible API socket of the VM, a unix socket under the kit's
state directory (`~/Library/Application Support/virtgpu-container/run/podman.sock` for a normal user).
Use it as you prefer:

```sh
# per shell
export DOCKER_HOST="$(virtgpu-container socket)"

# as a docker context (persistent, switch with `docker context use`)
docker context create virtgpu-container --docker "host=$(virtgpu-container socket)"
docker context use virtgpu-container            # back to Docker Desktop: docker context use desktop-linux

# podman
podman system connection add virtgpu-container "$(virtgpu-container socket)"
podman system connection default virtgpu-container
```

The guest image is loaded into the VM automatically on `virtgpu-container up` (over the kit's own
management ssh, so no docker or podman CLI is needed for that). apple/container is not a Docker
client and its runtime cannot use VirtGPU, so it is out of scope.

## Install with Homebrew (private stage)

The repository doubles as a Homebrew tap (`Formula/virtgpu-container.rb`, written by CI for every release
through the GitHub API, so the commit carries GitHub's signature).
Both the tap clone and the release assets need GitHub credentials while the repository is private:

```sh
gh auth setup-git                                   # lets git (and so `brew tap`) clone the private repo
export HOMEBREW_GITHUB_API_TOKEN=<read-only PAT>    # fine-grained, Contents: read on ogukei/virtgpu-container
brew tap ogukei/virtgpu-container https://github.com/ogukei/virtgpu-container
brew install ogukei/virtgpu-container/virtgpu-container  # bundle + guest image + Fedora CoreOS, all checksummed (the only install path)
```

It is a formula, not a cask, on purpose: Homebrew's own downloads carry no quarantine attribute,
so the ad-hoc signed binaries of this stage run without notarization (the public release will be a
notarized cask). `brew upgrade virtgpu-container` follows new releases. The state directory is created on
first `virtgpu-container up`.

## Updates

Security fixes reach you as releases of virtgpu-container: every component is pinned in `VERSIONS`
(see Pins) and moves only with a release.

- **The kit**: `brew upgrade virtgpu-container`. `virtgpu-container up` and `status` say when a newer
  release is available. The CLI has no network access (its sandbox forbids it); it reads the
  formula in your local Homebrew tap, which brew refreshes whenever you use brew (at most once a
  day by default), so the hint shows up once brew has seen the release.
- **The VM's OS** (Fedora CoreOS: kernel, podman, crun, ...): the pinned disk image is only used
  when the VM disk is created, so an existing VM is brought to the release's Fedora CoreOS in
  place. On `virtgpu-container up`, if the VM runs an older release than the one this kit pins, it is
  rebased to it (`rpm-ostree`, the signed image from `quay.io/fedora/fedora-coreos` by digest)
  and restarted: a download and about a minute more. Images, volumes and models stay. It never
  downgrades (a VM newer than the pin is kept, with a warning), and a failure (no network, for
  example) leaves the VM on its current OS and is retried on the next `up`.
  `virtgpu-container update-vm` does the same on a running VM. Not yet exercised on hardware: the
  first Fedora CoreOS release after this one will be.
- **The guest image** (llama.cpp): rebuilt for every release and loaded by `up`.

## State directory

`~/Library/Application Support/virtgpu-container` (override with `VIRTGPU_CONTAINER_STATE`): `machine/` (VM config,
generated profiles), `secrets/` (ssh key, gvproxy token), `models/`, and the parts the VM processes
may write: `run/` (sockets), `log/`, `disk/` (the 60 GiB sparse VM image, excluded from Time
Machine), `tmp/`.

## Sandboxing

Every process the kit starts (krunkit, gvproxy, the port forwarder) runs under
`sandbox-exec` with `profiles/kit.sb` (deny default; writes only under `run/ log/ disk/ tmp/` of the
state directory, no access to `secrets/`, reads only the bundle, state and shares) plus a
per-process fragment (only gvproxy may use the network; only gvproxy reads its token and ssh key).
The CLI itself runs under `profiles/cli.sb` (writes only inside the state directory, no IP network,
no home directory, starts only the few programs it needs); its only way out is starting `/usr/bin/sandbox-exec`, which immediately applies a
kit profile to the VM process it starts. It never trusts what those processes could have written:
its configuration, pid files and generated profiles live in `machine/`, which they cannot write.
There is no switch to run anything unsandboxed. Violations:

```sh
log stream --predicate 'eventMessage CONTAINS "virtgpu-container-"' --style compact
```

`profiles/tests.sh` is the acceptance test: commands that must be denied, and a few that must work.
After `virtgpu-container up`, `profiles/tests.sh --profiles <bundle> <state>` (from a normal shell) checks the
generated profiles: kit processes may start only bundle programs (plus the nesting check), the CLI
itself, ssh, ssh-keygen, tmutil, nc and /bin/sh.

## Pins

Everything is pinned in `VERSIONS` (llama.cpp commit, virglrenderer commit, libkrun / krunkit tags,
EDK2 firmware hash, MoltenVK / libepoxy versions, gvproxy hash, FCOS release + hash + OCI image
digest, Rust toolchain, minimum macOS). `manifest.json` in the bundle lists the SHA-256 of every file and the release tag;
`virtgpu-container --version` prints the same tag.

## Moving from ggml-container (0.0.5 and earlier) or ggml-virt (0.0.2 and earlier)

The project was renamed (to avoid using another project's name, ggml): new command, formula, tap
and state directory, no migration. With the old version still installed (`OLD` is `ggml-container`,
or `ggml-virt` for 0.0.2 and earlier):

```sh
OLD=ggml-container
$OLD down && $OLD reset
brew uninstall $OLD && brew untap ogukei/$OLD
rm -rf ~/Library/Application\ Support/$OLD        # old state (VM disk, ssh key, logs, models)
brew tap ogukei/virtgpu-container https://github.com/ogukei/virtgpu-container
brew install ogukei/virtgpu-container/virtgpu-container
virtgpu-container up                              # first boot (Ignition), the guest image is loaded
```

Environment variables are now `VIRTGPU_CONTAINER_*` (e.g. `VIRTGPU_CONTAINER_STATE`), and Seatbelt
violation messages start with `virtgpu-container-`.
