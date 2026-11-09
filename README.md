# virtgpu-container

Run llama.cpp in a Linux container on an Apple Silicon Mac, on the Mac's GPU.

Containers on macOS run inside a Linux VM, where Metal is not available. virtgpu-container starts
a small VM whose containers do get the GPU: llama.cpp's GGML-VirtGPU backend forwards the
computation from the container to Metal on the Mac. In `llama-bench`, prompt processing runs at
1.00 times and generation at 0.97 times the speed of llama.cpp running natively on Metal. The VM
offers a Docker-compatible API socket, so `docker`, `docker compose` and `podman` work as clients,
alongside Docker Desktop if you use it.

Status: pre-release (0.0.x). Commands and the layout of the state directory may still change.

## Requirements

- An Apple Silicon Mac with macOS 26 or later.
- [Homebrew](https://brew.sh), and a `docker` or `podman` command (the one from Docker Desktop
  is fine).
- Memory: the VM takes 4 GiB, and the model sits next to it in the Mac's memory, on the GPU
  side. A 16 GB Mac runs a 4B model (2.5 GB); see [docs/memory.md](docs/memory.md).

## Quickstart

```sh
brew tap ogukei/virtgpu-container https://github.com/ogukei/virtgpu-container
brew install ogukei/virtgpu-container/virtgpu-container

virtgpu-container up                               # the first boot takes about 2 minutes
export DOCKER_HOST="$(virtgpu-container socket)"   # point docker at the VM
```

List the GPU from inside a container:

```sh
docker run --rm localhost/llama-cpp-virtgpu --list-devices
```

```
Available devices:
  [virtgpu] MTL0: Apple <chip> (<total> MiB, <free> MiB free)
```

`virtgpu-container down` stops the VM.

## Examples

A chat server, `llama-server` with Gemma 3 4B: a web UI and an OpenAI-compatible API.

```sh
git clone https://github.com/ogukei/virtgpu-container
cd virtgpu-container/examples/llama-chat
docker compose up -d          # the first start downloads the model (2.5 GB)
open http://127.0.0.1:8080
```

More, including larger models: [examples/](examples/README.md).

## How it works

- llama.cpp runs in a container inside a VM: Fedora CoreOS on krunkit and libkrun.
- In the container, llama.cpp's GGML-VirtGPU backend sends each GGML operation over virtio-gpu
  to the host. There, virglrenderer's API Remoting hands it to llama.cpp's Metal backend, which
  is loaded into the VM's host process.
- The model's weights and KV cache are Metal buffers in the Mac's unified memory, not in the
  VM's RAM.
- podman in the VM serves the Docker-compatible API. Ports published with `-p` appear on the
  Mac's `127.0.0.1`.
- Every component is pinned in [VERSIONS](VERSIONS) and built in CI. A release is the bundle for
  the Mac, the guest image, and a Homebrew formula with their checksums.

## Security

Every process the kit starts (the VM, its network proxy, the port forwarder) and the CLI itself
run under deny-default macOS sandbox profiles. They write only inside the kit's state directory,
read nothing in your home directory except the directories you share, and only the network proxy
may reach the network. From inside the VM, the Mac's own addresses are blocked.

This limits what a mistake or a misbehaving container can do to the Mac. It is not a boundary
for workloads you do not trust: GPU forwarding lets the guest call into a library that runs on
the host, which a VM without it would not expose, and containers in the VM are not isolated from
each other on the GPU. Run only models and images you trust. Details:
[docs/README.md](docs/README.md#sandboxing).

## Documentation

- [docs/README.md](docs/README.md): connecting `docker` and `podman`, sharing models, ports, VM
  size, updates, the state directory, the sandbox.
- [docs/memory.md](docs/memory.md): how much memory a model needs, the 64 GiB limit, what
  Activity Monitor shows.
- [examples/](examples/README.md): ready-made compose files.

## Development

`cargo test`, `cargo clippy --all-targets -- -D warnings` and the same with
`--target aarch64-apple-darwin` (checks the macOS-only code without linking). The bundle and the
guest image are built by `.github/workflows/build.yml` when a tag is pushed;
`.github/workflows/pins.yml` proposes updates of the versions pinned in `VERSIONS`.

## License

MIT, see [LICENSE](LICENSE). The release bundle and the guest image contain third-party software
under its own licenses: [NOTICE](NOTICE) lists each component and [licenses/](licenses/) holds the
license texts. Both ship inside the bundle.
