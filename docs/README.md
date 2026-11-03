# ggml-virt — usage

GGML (llama.cpp) runs inside a Linux container in a Fedora CoreOS VM (krunkit); every GGML op is
forwarded over virtio-gpu to the host, where `libggml-virtgpu-backend` → `libggml-metal` runs it on
the Apple GPU. Your own `docker` or `podman` CLI talks to the VM through a Docker-compatible API
socket. Docker Desktop keeps working alongside: the kit is a second engine, the one with the GPU.

Requirements: Apple Silicon Mac, macOS 26, a `docker` (Docker Desktop) or `podman` CLI. Nothing is
installed on the host; the kit is a relocatable directory, and it only writes to its state directory.

## Quickstart

```sh
ggml-virt up                                  # first boot ~2 minutes (Fedora CoreOS + Ignition)
export DOCKER_HOST=$(ggml-virt socket)        # the API socket URL, see "Connecting" below
docker run --rm --device /dev/dri -p 8080:8080 -v /mnt/models:/models:ro \
  localhost/llama-cpp-virtgpu:<commit> -m /models/model.gguf
curl http://127.0.0.1:8080/health             # published ports appear on the Mac's loopback
ggml-virt down                                # clean guest power-off
```

- `--device /dev/dri` is what gives the container the GPU; without it the image's entrypoint prints
  a hint and GGML falls back to the CPU.
- Models: share a directory read-only with `ggml-virt up --share ~/my-models` (visible at
  `/mnt/my-models`; the VM's root is immutable, so Mac paths are not mirrored, use the `/mnt/...`
  path in `-v`), or let the container fetch them (`llama-server -hf <repo>` into a volume). The kit's
  own `state/models` is `/mnt/models`.
- `-p HOST:GUEST` works like Docker Desktop, bound to `127.0.0.1` only.
- The image's entrypoint runs `llama-server`; pass a tool name to run something else
  (`... localhost/llama-cpp-virtgpu:<commit> llama-bench --list-devices`).
- `ggml-virt status` shows processes, published ports and shares; `ggml-virt logs <name>`,
  `ggml-virt ssh`, `ggml-virt reset` (wipe the VM disk) are there when something is wrong.
- Nothing is ever meant to be `eval`ed into your shell: `ggml-virt socket` prints a URL and that is all.

## Connecting your CLI

`ggml-virt socket` prints the Docker-compatible API socket of the VM, a unix socket under the kit's
state directory (`~/Library/Application Support/ggml-virt/machine/podman.sock` for a normal user).
Use it as you prefer:

```sh
# per shell
export DOCKER_HOST=$(ggml-virt socket)

# as a docker context (persistent, switch with `docker context use`)
docker context create ggml-virt --docker "host=$(ggml-virt socket)"
docker context use ggml-virt            # back to Docker Desktop: docker context use desktop-linux

# podman
podman system connection add ggml-virt $(ggml-virt socket)
podman system connection default ggml-virt
```

The guest image is loaded into the VM automatically on `ggml-virt up` when a docker or podman CLI is
available; otherwise `docker load -i current/guest-image.oci.tar` once. apple/container is not a
Docker client and its runtime cannot use VirtGPU, so it is out of scope.

## Getting a release (development stage)

```sh
# read-only fine-grained PAT (Contents: read) for the private repo, 0600
printf '%s' '<PAT>' > "$STATE/secrets/github-pat"
ggml-virt fetch v0.0.1-dev.3        # bundle + guest image + manifest, SHA-256 verified; FCOS from Fedora
```

Development Mac: `$STATE` is `/Users/agent/virtgpu/state`, the bundle lands in
`/Users/agent/virtgpu/releases/<tag>` and `current` points at it. Elsewhere the state directory is
`~/Library/Application Support/ggml-virt` (override with `VIRTGPU_STATE`).

## Sandboxing

Every process the kit starts (krunkit, gvproxy, the Ignition helper, the port forwarder) runs under
`sandbox-exec` with `profiles/kit.sb` (deny default; writes only under the state directory, reads
only the bundle, state and shares) plus a per-process fragment (only gvproxy may use the network).
`VIRTGPU_NO_SANDBOX=1` disables it for debugging. Violations:

```sh
log stream --predicate 'eventMessage CONTAINS "virtgpu-kit"' --style compact
```

`profiles/tests.sh` is the acceptance test: commands that must be denied, and a few that must work.

## Pins

Everything is pinned in `VERSIONS` (llama.cpp commit, virglrenderer commit, libkrun / krunkit tags,
EDK2 firmware hash, MoltenVK / libepoxy versions, gvproxy hash, FCOS release + hash). `manifest.json`
in the bundle lists the SHA-256 of every file; `ggml-virt status` re-checks it.

## Developers

`dev/bench.sh <model.gguf>` compares native Metal (`llama-bench` from the `devtools` overlay attached
to each release) with the container through VirtGPU and prints the ratio. Not part of the user CLI.
