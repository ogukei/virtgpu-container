# Using virtgpu-container

virtgpu-container runs a small VM whose containers can use the Mac's GPU for llama.cpp (GGML).
You drive it with the `docker` or `podman` CLI you already have, through a Docker-compatible API
socket. Docker Desktop keeps working alongside it: this is a second engine, the one with the GPU.

For a first run, start with the [README](../README.md#quickstart).

## Requirements

- An Apple Silicon Mac with macOS 26 or later.
- The `docker` CLI. Docker Desktop is compatible but not required. The `podman` CLI works too.
  - If Docker Desktop's
    [license](https://docs.docker.com/subscription-billing/desktop-license/) suits you,
    `brew install --cask docker-desktop`: it comes with the `docker` CLI and Docker Compose.
  - Otherwise, `brew install docker`, and `brew install docker-compose` for the
    [examples](../examples/README.md). Homebrew installs Compose where `docker` does not look,
    so `docker compose` finds it only once `~/.docker/config.json` names that directory:

    ```json
    {
      "cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]
    }
    ```
- Memory: 4 GiB for the VM, plus the model and its KV cache, which sit in the Mac's unified
  memory on the GPU side. As a guide, Gemma 3 4B (Q4_K_M, 2.5 GB) runs on a 16 GB Mac and
  Gemma 4 26B A4B (Q8_0, 26.9 GB) on a 64 GB Mac. More in [Memory](#memory).
- Disk: about 1.1 GB for the installation, plus the VM disk, a sparse file of at most 60 GiB
  that grows as the VM writes (images, volumes, models downloaded inside containers).

## Install

```sh
brew trust ogukei/tap
brew install ogukei/tap/virtgpu-container
```

`brew trust` lets Homebrew load what this tap holds: the cask `virtgpu-container` and a formula
with the Fedora CoreOS image that the VM disk is made from. The formula is a dependency of the
cask and is installed with it; Homebrew downloads it from Fedora (about 1 GB).

Upgrade to a new release with:

```sh
brew upgrade virtgpu-container
```

Stop the VM first (`virtgpu-container down`): an upgrade replaces the files a running VM was
started from. When a release moves to a newer Fedora CoreOS, the upgrade downloads that image
too: it is a formula of its own, named after the Fedora CoreOS release
(`virtgpu-container-fcos@45.20261030.3.1`, for example). The image of the release before is
then unused: Homebrew removes it the next time it cleans up, and `brew autoremove` does so at
once.

Development builds, which have tags like `v1.2.3-dev.4`, come before a release and do not reach
the cask above. To try them, install the cask `virtgpu-container@dev` in its place. It follows
every build, and each release as well, so it is never behind. The two casks install the same
command, so uninstall one before installing the other; the VM, its images and volumes stay as
they are.

```sh
virtgpu-container down
brew uninstall virtgpu-container
brew install ogukei/tap/virtgpu-container@dev
```

The tap is a repository of its own, `ogukei/homebrew-tap`: CI writes the casks and the formulae
there, with the checksums of what they install. The release archive is an app bundle,
`VirtgpuContainer.app`, with the binaries inside. It is signed with a
Developer ID certificate and notarized by Apple, and carries the notarization ticket. Homebrew
keeps the app under its own prefix and links the `virtgpu-container` command; nothing goes into
`/Applications`. The Fedora CoreOS image changes only when the release pins a newer one, so an
upgrade usually leaves it alone.

Homebrew installs everything under its own prefix. At run time virtgpu-container writes only to
its [state directory](#state-directory), which the first `up` creates.

## Starting and stopping

Start the VM:

```sh
virtgpu-container up
```

The first `up` takes a few minutes: it expands the Fedora CoreOS image into the VM's disk, boots
it and configures it. Every `up` also puts the GPU backend that containers load into the VM. It
pulls no image: docker does that where an image is first used.

See what is running (processes, the ports that listen, the rules for published ports, shared
directories, which containers get the GPU, pinned versions):

```sh
virtgpu-container status
```

Stop the VM, with a clean power-off of the guest:

```sh
virtgpu-container down
```

## Connecting your CLI

`virtgpu-container socket` prints the URL of the VM's Docker-compatible API socket, a unix socket
under the state directory. It prints the URL and nothing else; nothing is meant to be `eval`ed
into your shell. Use it as you prefer.

For one shell:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
```

As a docker context, which persists (`docker context use desktop-linux` switches back to Docker
Desktop):

```sh
docker context create virtgpu-container --docker "host=$(virtgpu-container socket)"
docker context use virtgpu-container
```

With podman:

```sh
podman system connection add virtgpu-container "$(virtgpu-container socket)"
podman system connection default virtgpu-container
```

apple/container is not a Docker client and its runtime cannot use VirtGPU, so it is out of scope.

## Running llama.cpp

The containers are the llama.cpp project's own images, from its registry. Each of its releases
has them, and the one to use is the release this version of virtgpu-container was built against:
`virtgpu-container image-tag` prints its tag.

```sh
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" --list-devices
```

The first run pulls the image (about 310 MB). The GPU shows as `[virtgpu] MTL0`.

That image is `server`: its entrypoint is `llama-server`. Serve a model from the VM's models
directory:

```sh
docker run --rm -p 8080:8080 -v /mnt/models:/models:ro \
  "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" -m /models/model.gguf
```

From another shell on the Mac, check that it answers:

```sh
curl http://127.0.0.1:8080/health
```

The project publishes two more kinds, and `image-tag` takes the kind: `light` is `llama-cli`
alone, and `full` (about 1.05 GB) has every tool behind one entrypoint, for example:

```sh
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag full)" --bench -h
```

In a compose file, put the tag into a variable, since compose cannot run a command:

```sh
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
```

```yaml
image: ghcr.io/ggml-org/llama.cpp:${LLAMA_CPP_TAG}
```

Every container in the VM gets the GPU device (`/dev/dri`) and llama.cpp's GPU backend by
default, so no `--device` flag is needed: the VM's podman is configured to hand them over. Which
programs can use them is under [Limitations](#limitations). To give the device only to the
containers you name, see [Keeping a container off the GPU](#keeping-a-container-off-the-gpu).

A ready-made chat server with a web UI is in [examples/](../examples/README.md).

## What has been run

The GPU does more than chat. These kinds of model have been run on it, all but the last in the
llama.cpp project's images:

| Kind | Model | With |
| --- | --- | --- |
| Text generation | Gemma 3 4B, Gemma 4 E2B, Gemma 4 26B A4B, Llama 3.2 3B, Qwen4 35B A3B | `llama-server` (the [llama-chat example](../examples/README.md#llama-chat)); `llama-bench` |
| Image input | Gemma 3 4B with its projector (`mmproj`) | `llama-server` (the [llama-chat example](../examples/README.md#llama-chat)) |
| Embeddings | EmbeddingGemma 300M | `llama-server --embedding` (the [llama-embeddings example](../examples/README.md#llama-embeddings)) |
| Text to speech | Qwen3-TTS | `llama-server` (the [llama-tts example](../examples/README.md#llama-tts)); `llama-tts`, in the `full` image |
| Image generation | Qwen-Image 2.1, Qwen-Image 2.1 Turbo | `sd-cli` of stable-diffusion.cpp, built as in the [stable-diffusion example](../examples/README.md#stable-diffusion) |

With this release (llama.cpp v1.1.1), the [examples](../examples/README.md) were run again, and
Qwen4 35B A3B for the first time. The rest was run with llama.cpp v1.0.0.

Image input is about 18x faster with the GPU: the part of a model that reads an image runs on
it too, and a prompt with one image took 2.4 seconds against 43 with that part on the VM's CPU
(`--no-mmproj-offload`; Gemma 3 4B on an M4 Pro, one run each, the same answer). The
[llama-chat example](../examples/README.md#llama-chat) runs that way: attach a picture in its
web UI.

## Speed

The figure in the README, 0.98x, compares llama.cpp in a container with llama.cpp on macOS
itself, on the same Mac (M4 Pro, 64 GB) and with the same release of llama.cpp.

| tokens per second | on macOS | in a container |
|-------------------|----------|----------------|
| text generation   | 96.7     | 94.7           |
| prompt processing | 890      | 890            |

The model is Llama 3.2 3B Instruct (Q4_K_M), measured with
`llama-bench -p 512 -n 128 -r 5 -ngl 99`. To measure the container side on your Mac:

```sh
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag full)" \
  --bench -hf bartowski/Llama-3.2-3B-Instruct-GGUF:Q4_K_M -p 512 -n 128 -r 5 -ngl 99
```

This pulls the `full` image (about 1.05 GB) and downloads the model (2.0 GB) into the container,
which is removed when the run ends.

## Limitations

The short list is in the [README](../README.md#limitations). This section has the reasons and
the details.

### Only llama.cpp runs on the GPU

The VM does not have a general GPU such as Vulkan or CUDA. What crosses from a container to the
Mac is llama.cpp's own tensor operations: its GGML-VirtGPU backend in the container sends them
to llama.cpp's Metal backend on the Mac (see [How it works](../README.md#how-it-works)). The
VM's GPU device carries only that: its Vulkan channel is the one this traffic is routed over, so
it is not there for other programs. Ollama, PyTorch, vLLM and other programs that want a GPU do
run, on the CPU.

### It has to be the llama.cpp of this release

The VM gives every container two things: the GPU device (`/dev/dri`) and the backend as a
library, `/opt/virtgpu-container/libggml-virtgpu.so`, with `GGML_BACKEND_PATH` naming it.
llama.cpp loads the backend named by that variable. Every container gets both, whatever its
image; a program that is not built on ggml ignores them. (With `virtgpu-container gpu --on-request`
a container gets the device only when it asks for it: see
[Keeping a container off the GPU](#keeping-a-container-off-the-gpu).)

The library is built from one llama.cpp commit, the one the Mac side is built from, with three
changes (`.github/workflows/ci/patches/llama.cpp/`): it asks the Mac which operations the GPU
runs, where llama.cpp's own takes every operation, and how much memory an operation needs, where
llama.cpp's own reserves the size of its result; and it says so in words when another program
has the GPU. It fits a llama.cpp of that commit:

| Image | GPU |
| --- | --- |
| The llama.cpp project's image at the tag `virtgpu-container image-tag` prints (`server`, `light` or `full`) | yes |
| An image built `FROM` one of these | yes: the backend comes from the VM, not from the image |
| Another program with llama.cpp inside (for example `llama-cpp-python`), built with `GGML_BACKEND_DL`, in an image with libdrm, whose llama.cpp has the ggml of this release | yes, when the program loads the backends: see the [llama-python example](../examples/README.md#llama-python) |
| A program on ggml that is not llama.cpp (for example stable-diffusion.cpp), built against the ggml of this release with `GGML_BACKEND_DL`, in an image with libdrm | yes: see the [stable-diffusion example](../examples/README.md#stable-diffusion) |
| A llama.cpp image of another release, or a moving tag such as `server` | not supported: it may load the backend and then fail or give wrong results |
| llama.cpp built without `GGML_BACKEND_DL` (backends loaded at run time), or in an image without libdrm | no: it runs on the CPU |

`virtgpu-container status` shows the image in its `image` line. After an upgrade of
virtgpu-container the tag may be another one: a compose file or a script that takes it from
`virtgpu-container image-tag` follows, and one with the tag written out does not.

### One program on the GPU at a time

The Mac side runs one llama.cpp backend, and the first program that loads the GPU backend has
it until it exits. A program that starts meanwhile does not fall back to the CPU. It stops at
once with this line and exit status 1, `--list-devices` included:

```
ggml-virtgpu: the GPU is in use by another program, and one program uses it at a time. Stop that program and start this one again.
```

Stop the first one and start the second again. `docker ps` lists the containers that run, and
`docker compose down` in an example's directory stops that example. One `llama-server` answers
several requests at once, so several programs can share it through its API.

### Nothing fails when the GPU is not used

llama.cpp falls back to the CPU and is slow. To see what a container has, list its devices; the
GPU shows as `[virtgpu] MTL0`:

```sh
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" --list-devices
```

Without the GPU the list is `(none)`, and lines that start with `ggml-virtgpu` say why when the
backend was loaded but could not reach the Mac.

One line is expected with this release and can be ignored:

```
W ggml-virtgpu: Host minor (1) and guest minor (2) version differ
```

The two ends compare protocol versions when they connect. The virglrenderer branch pinned on
the Mac side is one minor revision behind llama.cpp's, and the two work together.

### Flash attention over K/V rows is not used

Two lines are expected when a model starts:

```
W resolve_fused_ops: layer 0 is assigned to device [virtgpu] MTL0 but Flash Attention over K/V rows is assigned to device CPU (usually due to missing support)
W resolve_fused_ops: Flash Attention over K/V rows not supported, set to disabled
```

llama.cpp asks the backend in the container which operations the GPU runs, and the backend asks
the Mac. One form of flash attention, the one over rows of the key and value cache, cannot be
put to the Mac, so the backend declines it and llama.cpp uses plain flash attention in its
place. The model runs on the GPU.

### The images are not part of virtgpu-container

They come from the llama.cpp project's registry. The first use of an image needs the network
(about 310 MB for `server` and `light`, about 1.05 GB for `full`), and what a tag holds is up to
that project. Images are Linux arm64.

### What follows from this

Let llama.cpp do the inference and put everything else in ordinary containers that call it.
`llama-server` speaks the OpenAI API: a container in the same compose file reaches it at
`http://<service name>:8080/v1`, and a program on the Mac at `http://127.0.0.1:8080/v1` once
the port is published. The [llama-api example](../examples/README.md#llama-api) is such a
client.

## Sharing directories

`share add` lets the VM use a directory of the Mac. The directory appears in the VM under
`/mnt/share`, at its Mac path: `/Users/me/gguf` is `/mnt/share/Users/me/gguf` there. Use that
path in `-v` options and compose files.

```sh
virtgpu-container share add ~/gguf
virtgpu-container share add ~/work/comfy:w
virtgpu-container up
```

- A share is read-only unless its path ends in `:w`. Adding a directory again changes its mode.
- Shares are remembered until `virtgpu-container share rm` removes them. `share ls` and `status`
  list them, and `up` prints each one with its path in the VM as it mounts it.
- A running VM keeps the shares it started with. A change made while it runs takes effect
  after `down` and `up`; `share add`, `share rm`, `status` and `up` say so.
- Only what you share exists in the VM, and only under `/mnt/share`: the VM's root is read-only, so
  a Mac path cannot exist there as it is. Mounting a Mac path into a container without the
  `/mnt/share` in front fails with "no such file or directory".
- Give the directory's real, absolute path. Symlinks in it are not resolved, and a path through
  a symlink (such as `/tmp/...`, which is `/private/tmp/...`) stays inaccessible to the VM.
- The directory has to exist when the VM starts. `up` warns when it cannot mount a share.
- Refused are only the home directory itself and the directories above it, anything that
  overlaps the state directory or the installation, and a share that overlaps another.

A writable share lets containers change files on the Mac. Share a directory made for the
purpose, such as a workspace or a cache, rather than one whose files the Mac runs.

`models/` in the state directory is always shared read-only, at `/mnt/models`.

## Models

A model reaches a container in one of two ways: from a directory on the Mac that you share with
the VM, or by letting the container download it.

### From a shared directory

Shared models stay on the Mac's disk: they use no VM disk, survive `virtgpu-container reset`,
and other tools on the Mac can use the same files. Prefer this for large models, for example
Gemma 4 26B A4B Q8_0 (26.9 GB):

```sh
hf download ggml-org/gemma-4-26B-A4B-it-GGUF gemma-4-26B-A4B-it-Q8_0.gguf --local-dir ~/gguf
virtgpu-container share add ~/gguf
virtgpu-container up
docker run --rm -p 8080:8080 -v /mnt/share$HOME/gguf:/models:ro \
  "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" -m /models/gemma-4-26B-A4B-it-Q8_0.gguf -ngl 99 -c 8192
```

### Downloading inside a container

`llama-server -hf <repo>` downloads a model itself. Keep its cache in a volume so that it
outlives the container, as the [chat example](../examples/README.md) does. Models downloaded
this way live on the VM disk, unless the cache is a writable share.

## Ports and network

- `-p HOST:GUEST` works as with Docker Desktop. A published port listens on the Mac's
  `127.0.0.1` unless a rule says otherwise (below), and host ports below 1024 are not forwarded.
- From the VM, the Mac's own addresses are blocked (nftables in the guest, applied again on every
  `up`). The rest of your LAN and the Internet are reachable, as from any process of yours.

### Rules for published ports

Where a published port listens on the Mac is decided by rules. List them with:

```sh
virtgpu-container ports
```

With nothing configured there is one rule:

```
127.0.0.1:*
```

It makes every host port that a container publishes listen on the Mac's `127.0.0.1`, where only
the Mac itself reaches it. A rule is an address and a port:

| rule | what it does |
|------|--------------|
| `127.0.0.1:*` | every published port listens on `127.0.0.1` |
| `127.0.0.1:8080` | port 8080 listens on `127.0.0.1` |
| `0.0.0.0:8080` | port 8080 listens on all of the Mac's addresses, so other machines reach it |

A port that no rule covers is not published on the Mac: the container runs, and nothing listens
for it. A port that both a `127.0.0.1` rule and a `0.0.0.0` rule cover listens on all addresses,
which include `127.0.0.1`.

- `ports --publish` adds a rule and `ports --unpublish` removes one. Both take effect at once,
  also for a container that is running, and the rules are remembered.
- What counts is the host port, the first number of `-p 8080:8080`, for TCP and UDP alike. An
  address in `-p` plays no part: `-p 0.0.0.0:8080:8080` does the same as `-p 8080:8080`, so a
  compose file cannot open a port to other machines.
- `virtgpu-container status` shows the rules (`ports`) and what listens now (`listen`).

### Reaching a port from another machine

To let other machines reach a port, for example to call llama.cpp's API from another computer,
add a rule for it on `0.0.0.0`:

```sh
virtgpu-container ports --publish 0.0.0.0:8080
```

Port 8080 then listens on all of the Mac's addresses whenever a container publishes it. Remove
the rule with:

```sh
virtgpu-container ports --unpublish 0.0.0.0:8080
```

- `0.0.0.0` takes a port number. No rule opens every port to other machines.
- All of the Mac's addresses means every network the Mac is on, a VPN included, and not only
  your LAN.
- For now that includes the Mac's IPv6 addresses. `0.0.0.0` is meant as IPv4, but the network
  proxy (gvproxy) listens on it with a socket that takes IPv6 as well, and cannot yet be asked
  for IPv4 alone ([discussed upstream](https://github.com/containers/gvisor-tap-vsock/pull/777)).
  Where the Mac has a public IPv6 address, the router's IPv6 firewall decides whether the port
  can be reached from the Internet.
- Removing the rule stops new connections from other machines. Connections that are open stay
  until they close; restart the container to cut them.
- `llama-server` answers every request unless it is started with `--api-key`.

Without a rule, an SSH tunnel from the other machine reaches the port too, when Remote Login is
on for the Mac. The port then appears on that machine's `127.0.0.1`:

```sh
ssh -N -L 8080:127.0.0.1:8080 user@mac.local
```

### Publishing only the ports you name

A port on `127.0.0.1` can be reached by every program on the Mac, a page open in a browser
included. To publish only the ports that you name, remove the first rule and add a rule for
each port:

```sh
virtgpu-container ports --unpublish '127.0.0.1:*'
virtgpu-container ports --publish 127.0.0.1:8080
```

The quotes keep the shell from expanding the `*`. Put the first rule back with:

```sh
virtgpu-container ports --publish '127.0.0.1:*'
```

## Keeping a container off the GPU

At first every container gets the GPU device. That suits containers that run llama.cpp. It also
gives the device to a container that runs what it is told to, such as an agent with a shell
that carries out the commands a model proposes; and a container that has the device can send
requests over the GPU path to the Mac (see [Sandboxing](#sandboxing)).

To give the device only to the containers that ask for it:

```sh
virtgpu-container gpu --on-request
```

A change applies when the VM starts: if it is running, run `virtgpu-container down` and then
`virtgpu-container up`. The choice is remembered. A container keeps the devices it was created
with, so one that was created before the change has to be created again (`docker compose up
--force-recreate`, or remove it and run it again).

From then on a container gets the GPU when it is started with the device:

```sh
docker run --rm --device /dev/dri "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" --list-devices
```

In a compose file, name the device in the service that runs llama.cpp and in no other:

```yaml
services:
  llama:
    image: ghcr.io/ggml-org/llama.cpp:${LLAMA_CPP_TAG}
    devices:
      - /dev/dri
  agent:
    image: my-agent
    environment:
      OPENAI_BASE_URL: http://llama:8080/v1
```

Here `agent` reaches the model through llama.cpp's API and has no GPU device. A container
without the device still starts. llama.cpp in it finds no GPU, says so in lines that start with
`ggml-virtgpu`, and runs on the CPU: `--list-devices` shows which it is.

- `virtgpu-container gpu` prints the choice, `all` or `on-request`, and `status` shows what the
  running VM uses.
- `virtgpu-container gpu --all` goes back to giving every container the device.
- The examples in this repository name no device: with `--on-request`, add `devices` to the
  service that runs llama.cpp (in `llama-python`, the `python` service; in `stable-diffusion`,
  the `generate` service).
- This is about the GPU alone. A container still reaches the Internet and your LAN, and sees
  what is mounted into it.

## Memory

Two things use the Mac's memory:

- The VM: 4 GiB by default ([VM size](#vm-size)). The llama.cpp process and the guest's file
  cache live here. The model does not.
- The GPU side: the model's weights, its KV cache and its compute buffers are Metal buffers in
  the Mac's unified memory, outside the VM.

So a model needs about its file size plus its context on the GPU side, next to the VM's 4 GiB.
Metal lets the GPU use only part of the Mac's memory, about 53 GB on a 64 GB Mac:
`--list-devices` prints the amount.

### libkrun's 64 GB limit does not apply

llama.cpp's VirtGPU documentation says that with libkrun, VM memory plus GPU memory is limited
to 64 GB in total. virtgpu-container lifts that limit: its krunkit is patched
(`.github/workflows/ci/patches/krunkit/`) to size it by the address space the Mac can give a
VM. Where that is 40 bits (1 TiB), Metal is the only limit of the GPU side. Models larger than
64 GB are untested.

### What Activity Monitor shows

Activity Monitor and `ps` overstate the memory the VM uses. Guest RAM pages that the host side
has written (the guest's file cache, filled over virtio-blk) are counted twice for the krunkit
process: once in its own address space and once in the hypervisor's mapping. Reading a 2.5 GB
file inside the guest raises krunkit's reported size by 4.8 GB while the Mac's free memory
(`vm_stat`) falls by 2.4 GB. The system-wide numbers are the real ones.

What stays after a container stops is the guest's page cache. The guest kernel keeps it until
something needs the memory, so the VM's RAM is its upper bound. Memory the guest does free goes
back to the Mac within seconds, and the model's buffers on the GPU side are released when the
container exits.

## VM size

Three variables set the size of the VM at `virtgpu-container up`. They are not saved: the next
`up` without them uses the defaults again.

| variable | default | |
|----------|---------|---|
| `VIRTGPU_CONTAINER_MEMORY_MIB` | 4096 | VM memory. The model does not live here. More keeps more page cache resident after a container stops ([Memory](#memory)). |
| `VIRTGPU_CONTAINER_CPUS` | 4 | VM CPUs. |
| `VIRTGPU_CONTAINER_DISK_GIB` | 60 | VM disk size. Used only when the disk is created: the first `up`, or the first after `reset`. |

For example, 16 GiB of VM memory:

```sh
virtgpu-container down
VIRTGPU_CONTAINER_MEMORY_MIB=16384 virtgpu-container up
```

## Updates

Security fixes reach you as releases of virtgpu-container: every component is pinned (see
[Pins](#pins)) and moves only with a release.

- **virtgpu-container itself**: `brew upgrade virtgpu-container`. `up` and `status` say when a
  newer release is available. The CLI has no network access (its sandbox forbids it); it reads
  the cask in your local Homebrew tap, which brew refreshes whenever you use brew (at most
  once a day by default), so the hint shows up once brew has seen the release.
- **The VM's OS** (Fedora CoreOS: kernel, podman, crun, ...): the pinned disk image is only used
  when the VM disk is created, so an existing VM is brought to the release's Fedora CoreOS in
  place. On `up`, if the VM runs an older release than the one the installed version pins, it is
  rebased to it (`rpm-ostree`, the signed image from `quay.io/fedora/fedora-coreos` by digest)
  and restarted. The VM downloads the layers of the image that it does not have, and `up` shows
  nothing until that is done. It took nine minutes from Fedora CoreOS 44 to 45, a new Fedora
  major, where every layer is new; releases of one major share most of their layers. Images,
  volumes and models stay. It never downgrades (a VM newer than the pin is kept, with a
  warning), and a failure (no network, for example) leaves the VM on its current OS and is
  retried on the next `up`. `virtgpu-container update-vm` does the same on a running VM.
- **llama.cpp**: a release may move to a newer llama.cpp. `virtgpu-container image-tag` then
  prints another tag, and the first use of that image pulls it. The backend library that the VM
  gives to containers is replaced on the next `up`.

## Troubleshooting

- `virtgpu-container logs <name> [lines]` shows the end of a log. The names are `console` (the
  guest's console), `krunkit`, `gvproxy`, `forwarder`, `apir-virgl` and `apir-ggml` (the host
  side of the GPU path).
- `virtgpu-container ssh` opens a shell in the VM.
- `virtgpu-container reset` wipes the VM disk: images, volumes and models downloaded inside
  containers. The next `up` creates a new VM. It is also the way to get disk space back, since
  deleting files inside the VM may not shrink the disk file.
- `virtgpu-container update-vm` brings the VM's OS to the installed release's (see
  [Updates](#updates)).
- Operations that the sandbox denied show up in the system log:

  ```sh
  log stream --predicate 'eventMessage CONTAINS "virtgpu-container-"' --style compact
  ```

## Uninstall

```sh
virtgpu-container down
brew uninstall virtgpu-container
brew untap ogukei/tap
rm -rf ~/Library/Application\ Support/virtgpu-container
```

With the cask `virtgpu-container@dev`, uninstall that one. Homebrew removes the Fedora CoreOS
image with the cask, as a dependency that nothing needs any more (`brew autoremove` does it if
that is turned off).

The last command removes the state directory: the VM disk (up to 60 GiB) with its images and
volumes, the logs, the ssh key, and anything you put in its `models/`.

## State directory

`~/Library/Application Support/virtgpu-container`; override it with `VIRTGPU_CONTAINER_STATE`.

- Not writable by the VM's processes: `machine/` (VM configuration, generated sandbox
  profiles), `secrets/` (ssh key, gvproxy token) and `models/`.
- Writable by the VM's processes: `run/` (sockets), `log/`, `disk/` (the VM disk, a sparse file
  of up to 60 GiB, excluded from Time Machine) and `tmp/`.

## Sandboxing

Every process virtgpu-container starts (krunkit, gvproxy, the port forwarder) runs under
`sandbox-exec` with `profiles/kit.sb`, a deny-default profile:

- writes only under `run/`, `log/`, `disk/` and `tmp/` of the state directory, and krunkit
  alone in the directories shared with `:w`;
- no access to `secrets/`;
- reads only the bundle, the state directory and the shared directories.

A fragment per process narrows it further: only gvproxy may use the network, and only gvproxy
reads its token and the ssh key.

The CLI itself runs under `profiles/cli.sb`: it writes only inside the state directory, has no IP
network and no access to the home directory, and starts only the few programs it needs. Its only
way out is starting `/usr/bin/sandbox-exec`, which immediately applies a profile to the VM process
it starts. The CLI never trusts what those processes could have written: its configuration, pid
files and generated profiles live in `machine/`, which they cannot write. There is no switch to
run anything unsandboxed.

On the GPU path, requests from the VM are carried out by libraries in the VM's host process:
virglrenderer and the Mac side of llama.cpp's GGML-VirtGPU backend. virtgpu-container builds
both with patches (`.github/workflows/ci/patches/`) that check what a request names before it is
used: buffer and buffer type handles, the ranges that are read and written, the size of the
shared memory, and the types, operations and tensor ids of a graph, which is decoded from a copy
that the VM cannot change. Requests are taken from the one program that has the backend and
from no other. What the operations of a graph do with its shapes is not checked.

Past these checks, what keeps work on the GPU from the rest of the Mac is macOS itself: the GPU
keeps each process's memory apart. That is Apple's to maintain, so keep macOS up to date.

The sandbox and these checks limit what a mistake or a misbehaving container can do to the Mac.
They do not make virtgpu-container a place for workloads you do not trust: on the GPU path the
guest still has a library in the VM's host process work for it, and containers in the VM are
not isolated from each other on the GPU. Run only models and images you trust. A container can
be kept off the GPU path altogether: see
[Keeping a container off the GPU](#keeping-a-container-off-the-gpu).

`profiles/tests.sh` is the acceptance test: commands that must be denied, and a few that must
work. After `virtgpu-container up`, `profiles/tests.sh --profiles <bundle> <state>` (from a
normal shell, with the two directories as `virtgpu-container status` prints them) checks the
generated profiles: the VM's processes may start only programs from the bundle (plus the nesting
check), and the CLI may start only itself, ssh, ssh-keygen, tmutil, nc and /bin/sh.

## Pins

What is built is pinned by commit or hash in `VERSIONS`: the llama.cpp commit, the virglrenderer
commit, the libkrun and krunkit tags, the EDK2 firmware hash, the gvproxy hash, the Fedora CoreOS
release with its hash and OCI image digest, the Rust toolchain and the minimum macOS. Each
release is assembled in CI. Three things are taken as they are on the day of the build: MoltenVK
and libepoxy from Homebrew, and the packages of the Ubuntu image that the backend library is
built in.

`manifest.json` in the bundle records the release tag and the versions that went into it;
`virtgpu-container --version` prints the same tag. The app's signature seals every file of the
bundle: `codesign --verify --deep --strict` on `VirtgpuContainer.app` fails if one has changed.
