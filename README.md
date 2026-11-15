# virtgpu-container

GPU in containers on macOS: llama.cpp (GGML) at near-native speed.

A container on a Mac normally cannot use the GPU, so llama.cpp falls back to the CPU.
virtgpu-container gives it the GPU: llama.cpp generates at 0.97x its native speed. You keep using
the `docker` and `podman` CLIs you already have; they talk to a small VM that virtgpu-container
runs.

## Requirements

- An Apple Silicon Mac with macOS 26 or later; 16 GB of memory or more is recommended.
- [Homebrew](https://brew.sh).
- The `docker` or `podman` CLI. The command-line client alone is enough (`brew install docker`);
  Docker Desktop is not needed.

Details: [docs/usage.md](docs/usage.md#requirements).

## Quickstart

```sh
brew tap ogukei/virtgpu-container https://github.com/ogukei/virtgpu-container
brew trust ogukei/virtgpu-container
brew install ogukei/virtgpu-container/virtgpu-container
virtgpu-container up
```

The first `up` takes a few minutes: it creates the VM's disk and boots it.

Point `docker` at the VM and list the GPU from inside a container. The image is the llama.cpp
project's own; `virtgpu-container image-tag` prints the tag of the release that this version
pairs with:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" --list-devices
```

The first run pulls the image (about 290 MB). It prints `Available devices:` followed by the
Mac's GPU, for example `[virtgpu] MTL0: Apple M4 Pro (53084 MiB, 53083 MiB free)`.

`DOCKER_HOST` applies to this shell only; for podman or a docker context see
[Connecting your CLI](docs/usage.md#connecting-your-cli).

## Examples

A chat server, `llama-server` with Gemma 3 4B: a web UI and an OpenAI-compatible API. It needs
Docker Compose.

Only llama.cpp runs on the GPU, from the llama.cpp project's image of the release that
`virtgpu-container image-tag` names. Other containers can be any image and call it over that API
([limitations](docs/usage.md#limitations)).

With the VM up:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
git clone https://github.com/ogukei/virtgpu-container
cd virtgpu-container/examples/llama-chat
docker compose up -d
docker compose logs -f
```

The first start pulls the image and downloads the model (2.5 GB). When the log says "listening on
http://0.0.0.0:8080", open http://127.0.0.1:8080.

Stop the server with:

```sh
docker compose down
```

The model stays in a volume.

More, including larger models: [examples/](examples/README.md).

## Stopping

```sh
virtgpu-container down
```

The VM's disk stays, with its images, volumes and downloaded models, and the next `up` uses it
again. To remove everything, see [Uninstall](docs/usage.md#uninstall).

## How it works

- llama.cpp runs in a container inside a VM: Fedora CoreOS on krunkit and libkrun. The container
  is the llama.cpp project's own image, unchanged.
- The VM gives every container llama.cpp's
  [GGML-VirtGPU backend](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/VirtGPU.md)
  as a library, which llama.cpp loads. It sends each GGML operation over virtio-gpu to the host.
  There, virglrenderer's API Remoting (a branch not merged upstream yet) hands it to llama.cpp's
  Metal backend, which is loaded into the VM's host process.
- The model's weights and KV cache are Metal buffers in the Mac's unified memory, not in the
  VM's RAM.
- podman in the VM serves the Docker-compatible API. Ports published with `-p` appear on the
  Mac's `127.0.0.1`.
- What is built is pinned by commit or hash in [VERSIONS](VERSIONS), and each release is
  assembled in CI. Three things are taken as they are on the day of the build: MoltenVK and
  libepoxy from Homebrew, and the packages of the Ubuntu image that the backend library is built
  in.

## Security

Every process virtgpu-container starts (the VM, its network proxy, the port forwarder) and the
CLI itself run under deny-default macOS sandbox profiles. They write only inside the state
directory and the directories you share as writable, read nothing else in your home directory
except the directories you share, and only the network proxy may reach the network. Containers
can reach the Internet and your LAN, but not the Mac's own addresses, which a firewall inside the
VM blocks.

This limits what a mistake or a misbehaving container can do to the Mac. It is not a boundary
for workloads you do not trust: GPU forwarding lets the guest call into a library that runs on
the host, which a VM without it would not expose, and containers in the VM are not isolated from
each other on the GPU. Run only models and images you trust. Details:
[docs/usage.md](docs/usage.md#sandboxing).

## Documentation

- [docs/usage.md](docs/usage.md): connecting `docker` and `podman`, sharing models, ports, VM
  size, updates, uninstalling, the state directory, the sandbox.
- [docs/memory.md](docs/memory.md): how much memory a model needs, the 64 GiB limit, what
  Activity Monitor shows.
- [examples/](examples/README.md): ready-made compose files.

## References

The GPU path is upstream work; virtgpu-container adds the packaging, the pinned versions and the
sandbox around it.

- [llama.cpp](https://github.com/ggml-org/llama.cpp): the
  [GGML-VirtGPU backend](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/VirtGPU.md).
- [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer): API Remoting
  ([merge request !1590](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1590)).
- [libkrun](https://github.com/libkrun/libkrun) and
  [krunkit](https://github.com/libkrun/krunkit): the VM and its GPU device.
- Kevin Pouget,
  [Reach native speed with MacOS llama.cpp container inference](https://developers.redhat.com/articles/2025/09/18/reach-native-speed-macos-llamacpp-container-inference),
  Red Hat Developer, 2025.
- Kevin Pouget,
  [How we improved AI inference on macOS Podman containers](https://developers.redhat.com/articles/2025/06/05/how-we-improved-ai-inference-macos-podman-containers),
  Red Hat Developer, 2025.

Every bundled component is listed in [NOTICE](NOTICE).

## License

MIT, see [LICENSE](LICENSE). The release bundle contains third-party software under its own
licenses: [NOTICE](NOTICE) lists each component and [licenses/](licenses/) holds the license
texts. Both ship inside the bundle. The container images are the llama.cpp project's and come
from its registry; this project does not distribute them.
