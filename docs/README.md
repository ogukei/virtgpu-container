# ggml-virt — usage

GGML (llama.cpp) runs inside a Linux container in a Fedora CoreOS VM (krunkit); every GGML op is
forwarded over virtio-gpu to the host, where `libggml-virtgpu-backend` → `libggml-metal` runs it on
the Apple GPU. The VM's podman API socket is exposed to your own `podman` / `docker` CLI.

Requirements: Apple Silicon Mac, macOS 26, a `podman` or `docker` CLI on the host (used only as
a client). Nothing is installed on the host; the kit is a relocatable directory.

## Get a release

```sh
# read-only fine-grained PAT (Contents: read) for the private repo, 0600
printf '%s' '<PAT>' > "$STATE/secrets/github-pat"
virtgpu fetch v0.0.1-dev.1        # bundle + guest image + manifest, SHA-256 verified; FCOS from Fedora
```

Development Mac: `$STATE` is `/Users/agent/virtgpu/state`, the bundle lands in
`/Users/agent/virtgpu/releases/<tag>` and `current` points at it. Elsewhere the state directory is
`~/Library/Application Support/ggml-virt` (override with `VIRTGPU_STATE`).

## Run

```sh
virtgpu up                        # first boot: Ignition over vsock, ~2 minutes
virtgpu context                   # registers "ggml-virt" with your docker and/or podman CLI
docker --context ggml-virt run --rm --device /dev/dri -p 8080:8080 \
  -v /mnt/models:/models:ro localhost/llama-cpp-virtgpu:<commit> -m /models/Llama-3.2-3B-Instruct-Q4_K_M.gguf
curl http://127.0.0.1:8080/health # published ports appear on the Mac's loopback
```

- Models: keep them where you like and share the directory read-only with
  `virtgpu up --share ~/my-models` (visible at `/mnt/my-models`; the VM's root is immutable, so Mac
  paths are not mirrored, use the `/mnt/...` path in `-v`). Or let the container fetch them
  (`llama-server -hf <repo>` into a volume). The kit's own `state/models` is `/mnt/models`.
- `-p HOST:GUEST` works like Docker Desktop, bound to `127.0.0.1` only (a small forwarder watches
  the VM's events and asks gvproxy to publish the port).
- The image's entrypoint runs `llama-server`; pass a tool name to run something else
  (`... localhost/llama-cpp-virtgpu:<commit> llama-bench --list-devices`). Without
  `--device /dev/dri` the entrypoint prints a hint and GGML falls back to the CPU.
- `virtgpu docker ...` / `virtgpu podman ...` run your CLI against the VM without a context, and
  `virtgpu socket` prints the API socket path. Nothing is ever meant to be `eval`ed into your shell.
- `virtgpu ssh`, `virtgpu logs <name>`,
  `virtgpu status`, `virtgpu down` (clean guest power-off), `virtgpu reset` (wipe the disk).

The guest image is loaded into the VM automatically on `virtgpu up` when a docker or podman CLI is
available; otherwise `docker load -i current/guest-image.oci.tar` once.

Docker Desktop keeps working alongside: the kit is a second engine (with the GPU) that your CLI
selects with `--context ggml-virt`. Docker Desktop's own VM cannot use the GPU, and apple/container
is neither a Docker client nor a VirtGPU-capable runtime.

## Sandboxing

Every process the kit starts (krunkit, gvproxy, the Ignition helper, llama-bench) runs under
`sandbox-exec` with `profiles/kit.sb` (deny default; writes only under the state directory, reads
only the bundle, state and models). `VIRTGPU_NO_SANDBOX=1` disables it for debugging. Violations:

```sh
log stream --predicate 'eventMessage CONTAINS "virtgpu-kit"' --style compact
```

`profiles/tests.sh` is the acceptance test: commands that must be denied, and a few that must work.

## Developers

`dev/bench.sh <model.gguf>` compares native Metal (`llama-bench` from the `devtools` overlay attached
to each release) with the container through VirtGPU and prints the ratio. Not part of the user CLI.

## Pins

Everything is pinned in `VERSIONS` (llama.cpp commit, virglrenderer commit, libkrun / krunkit tags,
EDK2 firmware hash, MoltenVK / libepoxy versions, gvproxy hash, FCOS release + hash). `manifest.json`
in the bundle lists the SHA-256 of every file; `virtgpu status` re-checks it.
