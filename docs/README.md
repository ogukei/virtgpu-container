# ggml-container — usage

GGML (llama.cpp) runs inside a Linux container in a Fedora CoreOS VM (krunkit); every GGML op is
forwarded over virtio-gpu to the host, where `libggml-virtgpu-backend` → `libggml-metal` runs it on
the Apple GPU. Your own `docker` or `podman` CLI talks to the VM through a Docker-compatible API
socket. Docker Desktop keeps working alongside: the kit is a second engine, the one with the GPU.

Requirements: Apple Silicon Mac, macOS 26, a `docker` (Docker Desktop) or `podman` CLI. Nothing is
installed on the host; the kit is a relocatable directory, and it only writes to its state directory.

## Quickstart

```sh
ggml-container up                                  # first boot ~2 minutes (Fedora CoreOS + Ignition)
export DOCKER_HOST="$(ggml-container socket)"      # the API socket URL, see "Connecting" below
docker run --rm -p 8080:8080 -v /mnt/models:/models:ro \
  localhost/llama-cpp-virtgpu:<commit> -m /models/model.gguf
curl http://127.0.0.1:8080/health             # published ports appear on the Mac's loopback
ggml-container down                                # clean guest power-off
```

- Every container in this VM gets the GPU device (`/dev/dri`) by default: the VM's podman is
  configured with `devices = ["/dev/dri"]`, so no `--device` flag is needed.
- Models: share a directory read-only with `ggml-container up --share ~/my-models` (visible at
  `/mnt/my-models`; the VM's root is immutable, so Mac paths are not mirrored, use the `/mnt/...`
  path in `-v`; `--unshare my-models` removes it), or let the container fetch them
  (`llama-server -hf <repo>` into a volume). The kit's own `state/models` is `/mnt/models`.
- `-p HOST:GUEST` works like Docker Desktop, bound to `127.0.0.1` only (host ports below 1024
  are not forwarded). From the VM, the Mac's own addresses are blocked (nftables in the
  guest, re-applied on every `up`); the rest of your LAN and the Internet are reachable, as from
  any process of yours.
- The image's entrypoint is `llama-server`; for other tools use `--entrypoint`
  (`docker run --rm --entrypoint llama-bench localhost/llama-cpp-virtgpu:<commit> --list-devices`).
- `ggml-container status` shows processes, published ports and shares; `ggml-container logs <name>`,
  `ggml-container ssh`, `ggml-container reset` (wipe the VM disk) are there when something is wrong.
- Nothing is ever meant to be `eval`ed into your shell: `ggml-container socket` prints a URL and that is all.

## Connecting your CLI

`ggml-container socket` prints the Docker-compatible API socket of the VM, a unix socket under the kit's
state directory (`~/Library/Application Support/ggml-container/machine/podman.sock` for a normal user).
Use it as you prefer:

```sh
# per shell
export DOCKER_HOST="$(ggml-container socket)"

# as a docker context (persistent, switch with `docker context use`)
docker context create ggml-container --docker "host=$(ggml-container socket)"
docker context use ggml-container            # back to Docker Desktop: docker context use desktop-linux

# podman
podman system connection add ggml-container "$(ggml-container socket)"
podman system connection default ggml-container
```

The guest image is loaded into the VM automatically on `ggml-container up` when a docker or podman CLI is
available. apple/container is not a Docker client and its runtime cannot use VirtGPU, so it is out
of scope.

## Install with Homebrew (private stage)

The repository doubles as a Homebrew tap (`Formula/ggml-container.rb`, written by CI for every release).
Both the tap clone and the release assets need GitHub credentials while the repository is private:

```sh
gh auth setup-git                                   # lets git (and so `brew tap`) clone the private repo
export HOMEBREW_GITHUB_API_TOKEN=<read-only PAT>    # fine-grained, Contents: read on ogukei/ggml-container
brew tap ogukei/ggml-container https://github.com/ogukei/ggml-container
brew install ogukei/ggml-container/ggml-container            # bundle + guest image + Fedora CoreOS, all checksummed (the only install path)
```

It is a formula, not a cask, on purpose: Homebrew's own downloads carry no quarantine attribute,
so the ad-hoc signed binaries of this stage run without notarization (the public release will be a
notarized cask). `brew upgrade ggml-container` follows new releases. The state directory is created on
first `ggml-container up`.

## State directory

`~/Library/Application Support/ggml-container` (override with `GGML_CONTAINER_STATE`): `machine/` (VM config,
generated profiles), `secrets/` (ssh key, gvproxy token), `models/`, and the parts the VM processes
may write: `run/` (sockets), `log/`, `disk/` (the 60 GiB sparse VM image, excluded from Time
Machine), `tmp/`.

## Sandboxing

Every process the kit starts (krunkit, gvproxy, the Ignition helper, the port forwarder) runs under
`sandbox-exec` with `profiles/kit.sb` (deny default; writes only under `run/ log/ disk/ tmp/` of the
state directory, no access to `secrets/`, reads only the bundle, state and shares) plus a
per-process fragment (only gvproxy may use the network; only gvproxy reads its token and ssh key).
The CLI itself runs under `profiles/cli.sb` (writes only inside the state directory, no IP network,
no home directory, starts only the few programs it needs); its only way out is starting `/usr/bin/sandbox-exec`, which immediately applies a
kit profile to the VM process it starts. It never trusts what those processes could have written:
its configuration, pid files and generated profiles live in `machine/`, which they cannot write.
There is no switch to run anything unsandboxed. Violations:

```sh
log stream --predicate 'eventMessage CONTAINS "ggml-container-"' --style compact
```

`profiles/tests.sh` is the acceptance test: commands that must be denied, and a few that must work.
After `ggml-container up`, `profiles/tests.sh --profiles <bundle> <state>` (from a normal shell) checks the
generated profiles: kit processes may start only bundle programs (plus the nesting check), the CLI
only ssh, ssh-keygen, tmutil, nc, /bin/sh and your docker / podman.

## Pins

Everything is pinned in `VERSIONS` (llama.cpp commit, virglrenderer commit, libkrun / krunkit tags,
EDK2 firmware hash, MoltenVK / libepoxy versions, gvproxy hash, FCOS release + hash, Rust toolchain,
minimum macOS). `manifest.json` in the bundle lists the SHA-256 of every file and the release tag;
`ggml-container --version` prints the same tag.

## Moving from ggml-virt (0.0.2 and earlier)

The project was renamed: new command, formula, tap and state directory, no migration. With the old
version still installed:

```sh
ggml-virt down && ggml-virt reset
brew uninstall ggml-virt && brew untap ogukei/ggml-virt
rm -rf ~/Library/Application\ Support/ggml-virt   # old state (VM disk, ssh key, logs)
brew tap ogukei/ggml-container https://github.com/ogukei/ggml-container
brew install ogukei/ggml-container/ggml-container
ggml-container up                              # first boot (Ignition), the guest image is loaded
```

Environment variables are now `GGML_CONTAINER_*` (e.g. `GGML_CONTAINER_STATE`), and Seatbelt
violation messages start with `ggml-container-`.
