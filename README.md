# virtgpu-container

GPU in containers on macOS: llama.cpp (GGML) at near-native speed.

A container on a Mac normally cannot use the GPU, so llama.cpp falls back to the CPU.
virtgpu-container gives it the GPU.

- Fast: llama.cpp generates at 0.97x its native speed.
- Isolated: containers run in a small VM and see only the directories you share. The VM's
  processes on the Mac are sandboxed by macOS (Seatbelt).
- Familiar: you keep using the `docker` and `podman` CLIs you already have, and you run the
  llama.cpp project's own container images.

## Requirements

- An Apple Silicon Mac with macOS 26 or later; 16 GB of memory or more is recommended.
- [Homebrew](https://brew.sh).
- The `docker` or `podman` CLI. The command-line client alone is enough (`brew install docker`);
  Docker Desktop is not needed.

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

The first start pulls the image and downloads the model (2.5 GB). When the log says "listening on
http://0.0.0.0:8080", open http://127.0.0.1:8080.

Stop the server with:

```sh
docker compose down
```

The model stays in a volume.

More, including a program that calls the API from a container of its own, larger models and
llama.cpp from Python: [examples/](examples/README.md).

## Stopping

```sh
virtgpu-container down
```

The VM's disk stays, with its images, volumes and downloaded models, and the next `up` uses it
again. To remove everything, see [Uninstall](docs/usage.md#uninstall).

## Limitations

- Only llama.cpp uses the GPU. Ollama, PyTorch and other programs that want one run on the CPU.
- Use the llama.cpp project's image at the tag `virtgpu-container image-tag` prints. Other
  versions are not supported.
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

- Only what you share is visible: containers see the Mac's files only in the directories you
  add with `share add`, read-only unless you ask for writing.
- Sandboxed by macOS (Seatbelt): the CLI and every process it starts run under deny-default
  profiles. They write only in the state directory and the directories you share as writable,
  and only the network proxy uses the network.
- The Mac's own addresses are blocked: containers reach the Internet and your LAN, but not
  services on the Mac.
- Published ports stay on the Mac: they listen on `127.0.0.1`, unless you open a port to
  other machines.
- Signed and notarized: releases carry a Developer ID signature and Apple's notarization.

These limit what a mistake or a misbehaving container can do to the Mac. They are not a boundary
for workloads you do not trust: GPU forwarding lets the VM call into a library on the Mac. Run
only models and images you trust.

Details: [docs/usage.md](docs/usage.md#sandboxing).

## Documentation

- [docs/usage.md](docs/usage.md): requirements, connecting `docker` and `podman`, running
  llama.cpp, the limitations in detail, sharing models, ports, VM size, updates, uninstalling,
  the state directory, the sandbox.
- [docs/memory.md](docs/memory.md): how much memory a model needs, the 64 GiB limit, what
  Activity Monitor shows.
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
