# virtgpu-container

GPU in containers on macOS: llama.cpp (GGML) at near-native speed.

Containers on a Mac normally cannot use the GPU, so llama.cpp in a container runs on the CPU.
virtgpu-container gives it the GPU.

- Fast: llama.cpp generates text at 0.98x its native speed (Llama 3.2 3B on an M4 Pro).
- Isolated: containers run in a small VM, inside a macOS sandbox (Seatbelt), and see only the
  directories you allow.
- Familiar: use the `docker` or `podman` CLI you already have, with the llama.cpp project's
  own images.

## Requirements

- An Apple Silicon Mac with macOS 26 or later; 16 GB of memory or more is recommended.
- [Homebrew](https://brew.sh).
- The `docker` or `podman` CLI. Docker Desktop is compatible but not required.
  - If its [license](https://docs.docker.com/subscription-billing/desktop-license/) suits you,
    `brew install --cask docker-desktop`: Docker Desktop comes with the `docker` CLI and Docker
    Compose.
  - Otherwise, `brew install docker`, and `brew install docker-compose` for the
    [examples](#examples). Homebrew then prints a setting to add to `~/.docker/config.json`.

## Quickstart

```sh
brew trust ogukei/tap
brew install ogukei/tap/virtgpu-container
virtgpu-container up
```

`brew trust` lets Homebrew load what this tap holds: virtgpu-container and the OS image of its
VM. The first `up` takes a few minutes: it creates the VM's disk and boots it.

Point `docker` at the VM and list the GPU from inside a container. The image is the llama.cpp
project's own; `virtgpu-container image-tag` prints the tag of the llama.cpp release that this
version was built for:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" --list-devices
```

The first run pulls the image (about 290 MB). It prints `Available devices:` followed by the
Mac's GPU, for example `[virtgpu] MTL0: Apple M4 Pro (53084 MiB, 53083 MiB free)`.

`DOCKER_HOST` applies to this shell only. The VM is a second engine: Docker Desktop, if you have
it, keeps working beside it. For podman or a docker context see
[Connecting your CLI](docs/usage.md#connecting-your-cli).

Details: [docs/usage.md](docs/usage.md).

## Examples

A chat server, `llama-server` with Gemma 3 4B: a web UI and an OpenAI-compatible API. It needs
Docker Compose.

With the VM up:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
git clone https://github.com/ogukei/virtgpu-container
cd virtgpu-container/examples/llama-chat
docker compose up -d
docker compose logs -f
```

The first start pulls the image and downloads the model (3.3 GB). When the log says "listening on
http://0.0.0.0:8080", open http://127.0.0.1:8080. The API is at `http://127.0.0.1:8080/v1` and
asks for no key.

Stop the server with:

```sh
docker compose down
```

The model stays in a volume.

More, including a program that calls the API from a container of its own, larger models and
llama.cpp from Python: [examples/](examples/README.md). To use model files that are already on
the Mac, see [Models](docs/usage.md#models).

## Stopping

```sh
virtgpu-container down
```

The VM's disk stays, with its images, volumes and downloaded models, and the next `up` uses it
again. The VM does not start by itself: after the Mac restarts, run `virtgpu-container up`
again. To remove everything, see [Uninstall](docs/usage.md#uninstall).

## Limitations

- Only llama.cpp uses the GPU. Ollama, PyTorch and other programs that want one run on the CPU;
  they can call llama.cpp's server through its OpenAI-compatible API.
- Use the llama.cpp project's image at the tag `virtgpu-container image-tag` prints. Other
  versions are not supported.
- One program uses the GPU at a time. A second one stops when it starts, until the first has
  exited.
- Nothing fails without the GPU: llama.cpp falls back to the CPU. `--list-devices` shows whether
  a container has it.

Details: [docs/usage.md](docs/usage.md#limitations).

## How it works

- llama.cpp runs in a container inside a small VM (Fedora CoreOS on krunkit and libkrun). The
  container is the llama.cpp project's own image.
- Its GGML-VirtGPU backend sends each operation to the Mac, where llama.cpp's Metal backend runs
  it on the GPU.
- Your `docker` or `podman` talks to podman in the VM; published ports appear on the Mac's
  `127.0.0.1`.

## Security

- Files: containers see only the directories you allow, read-only by default.
- Network: containers reach the Internet and your LAN but not the Mac itself, and published
  ports stay on `127.0.0.1` unless you open them.
- GPU: only llama.cpp's operations reach the Mac, and the Mac checks each request before
  running it.
- macOS sandbox (Seatbelt): each process on the Mac side (the CLI, the VM, the network proxy)
  runs in its own deny-by-default sandbox and gets only what its job needs.
- Releases: signed with a Developer ID certificate and notarized by Apple.

Code in a container is two layers away from the rest of the Mac: the VM, then the macOS
sandbox. A bad model or image can still do harm, but it can reach much less of the Mac.

Details: [sharing directories](docs/usage.md#sharing-directories),
[ports and network](docs/usage.md#ports-and-network), [sandboxing](docs/usage.md#sandboxing).

## Documentation

- [docs/usage.md](docs/usage.md): requirements, connecting `docker` and `podman`, running
  llama.cpp, how the speed was measured, the limitations in detail, sharing models, ports,
  memory, VM size, updates, uninstalling, the state directory, the sandbox.
- [examples/](examples/README.md): ready-made compose files.

## Acknowledgements

virtgpu-container is packaging around [llama.cpp](https://github.com/ggml-org/llama.cpp): the
inference, its Metal and GGML-VirtGPU backends, `llama-server` and the container images are
that project's work. The path from the container to the GPU was built upstream, across
llama.cpp, virglrenderer, libkrun and krunkit.

## References

- [llama.cpp](https://github.com/ggml-org/llama.cpp): the inference engine, and its
  [GGML-VirtGPU backend](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/VirtGPU.md).
- [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer): API Remoting
  ([merge request !1590](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1590)).
- [libkrun](https://github.com/libkrun/libkrun) and
  [krunkit](https://github.com/libkrun/krunkit): the VM and its GPU device.
- [Fedora CoreOS](https://fedoraproject.org/coreos/) and [podman](https://podman.io): the VM's
  operating system and its container engine.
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
