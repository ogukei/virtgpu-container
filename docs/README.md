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
virtgpu context                   # creates docker context "ggml-virt" (your docker CLI writes it)
docker --context ggml-virt info   # your CLI talks to the VM's rootless podman
virtgpu docker ps                 # same, without a context (runs your docker with DOCKER_HOST set)
virtgpu socket                    # just the socket path, if you prefer DOCKER_HOST=... yourself
virtgpu model <url> <sha256>      # GGUF into state/models (shared read-only with the VM at /var/mnt/models)
virtgpu bench                     # native llama-bench vs. container via VirtGPU, prints the ratio
virtgpu ssh                       # core@VM
virtgpu logs apir-ggml            # console | apir-virgl | apir-ggml | gvproxy | krunkit | helper
virtgpu status
virtgpu down
virtgpu reset                     # wipe the disk; next `up` re-runs Ignition
```

Nothing is ever meant to be `eval`ed into your shell. Containers use the GPU with `--device /dev/dri` and read models from `-v /var/mnt/models:/models:ro`.
The guest image `localhost/llama-cpp-virtgpu:<commit>` is loaded from the release's OCI archive on
the first `virtgpu bench`; load it yourself with `podman load -i current/guest-image.oci.tar`.

## Sandboxing

Every process the kit starts (krunkit, gvproxy, the Ignition helper, llama-bench) runs under
`sandbox-exec` with `profiles/kit.sb` (deny default; writes only under the state directory, reads
only the bundle, state and models). `VIRTGPU_NO_SANDBOX=1` disables it for debugging. Violations:

```sh
log stream --predicate 'eventMessage CONTAINS "virtgpu-kit"' --style compact
```

`profiles/tests.sh` is the acceptance test: commands that must be denied, and a few that must work.

## Pins

Everything is pinned in `VERSIONS` (llama.cpp commit, virglrenderer commit, libkrun / krunkit tags,
EDK2 firmware hash, MoltenVK / libepoxy versions, gvproxy hash, FCOS release + hash). `manifest.json`
in the bundle lists the SHA-256 of every file; `virtgpu status` re-checks it.
