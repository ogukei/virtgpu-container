# virtgpu-container

Run llama.cpp (GGML) in containers on macOS at near-native GPU speed.

A container on a Mac normally cannot use the GPU, so llama.cpp falls back to the CPU. With
virtgpu-container it runs on the GPU and generates at 0.97x its native speed. virtgpu-container
runs its own small VM, and you use it with the `docker` and `podman` CLIs you already have.

## Requirements

- An Apple Silicon Mac with macOS 26 or later.
- [Homebrew](https://brew.sh), and a `docker` or `podman` command (the one from Docker Desktop
  is fine).
- Memory: 4 GiB for the VM, plus the model, which the Mac holds as GPU memory rather than inside
  the VM. A 16 GB Mac is enough for Gemma 3 4B (a 2.5 GB file); see
  [docs/memory.md](docs/memory.md).

## Quickstart

```sh
brew tap ogukei/virtgpu-container https://github.com/ogukei/virtgpu-container
brew install ogukei/virtgpu-container/virtgpu-container
virtgpu-container up
```

The first `up` takes about 2 minutes. Point `docker` at the VM and list the GPU from inside a
container:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
docker run --rm localhost/llama-cpp-virtgpu --list-devices
```

```
Available devices:
  [virtgpu] MTL0: Apple <chip> (<total> MiB, <free> MiB free)
```

`DOCKER_HOST` applies to this shell only; for podman or a docker context see
[Connecting your CLI](docs/README.md#connecting-your-cli). `virtgpu-container down` stops the VM.

## Examples

A chat server, `llama-server` with Gemma 3 4B: a web UI and an OpenAI-compatible API. With the VM
up:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
git clone https://github.com/ogukei/virtgpu-container
cd virtgpu-container/examples/llama-chat
docker compose up -d
docker compose logs -f
```

The first start downloads the model (2.5 GB). When the log says "listening on
http://0.0.0.0:8080", open http://127.0.0.1:8080. `docker compose down` stops the server; the
model stays in a volume.

More, including larger models: [examples/](examples/README.md).

## How it works

- llama.cpp runs in a container inside a VM: Fedora CoreOS on krunkit and libkrun.
- In the container, llama.cpp's
  [GGML-VirtGPU backend](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/VirtGPU.md)
  sends each GGML operation over virtio-gpu to the host. There, virglrenderer's API Remoting (a
  branch not merged upstream yet) hands it to llama.cpp's Metal backend, which is loaded into the
  VM's host process.
- The model's weights and KV cache are Metal buffers in the Mac's unified memory, not in the
  VM's RAM.
- podman in the VM serves the Docker-compatible API. Ports published with `-p` appear on the
  Mac's `127.0.0.1`.
- Every component is pinned by version or hash in [VERSIONS](VERSIONS), and each release is
  assembled in CI.

## Security

Every process virtgpu-container starts (the VM, its network proxy, the port forwarder) and the
CLI itself run under deny-default macOS sandbox profiles. They write only inside the state
directory, read nothing else in your home directory except the directories you share, and only
the network proxy may reach the network. Containers can reach the Internet and your LAN, but not
the Mac's own addresses, which a firewall inside the VM blocks.

This limits what a mistake or a misbehaving container can do to the Mac. It is not a boundary
for workloads you do not trust: GPU forwarding lets the guest call into a library that runs on
the host, which a VM without it would not expose, and containers in the VM are not isolated from
each other on the GPU. Run only models and images you trust. Details:
[docs/README.md](docs/README.md#sandboxing).

## Documentation

- [docs/README.md](docs/README.md): connecting `docker` and `podman`, sharing models, ports, VM
  size, updates, uninstalling, the state directory, the sandbox.
- [docs/memory.md](docs/memory.md): how much memory a model needs, the 64 GiB limit, what
  Activity Monitor shows.
- [examples/](examples/README.md): ready-made compose files.

## License

MIT, see [LICENSE](LICENSE). The release bundle and the guest image contain third-party software
under its own licenses: [NOTICE](NOTICE) lists each component and [licenses/](licenses/) holds the
license texts. Both ship inside the bundle.
