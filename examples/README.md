# Examples

Every command here talks to the kit's VM, not Docker Desktop: set `DOCKER_HOST` in each shell
(or use a docker context, see [docs/usage.md](../docs/usage.md#connecting-your-cli)). Without it,
compose reaches Docker Desktop, where the containers run without the GPU.

| example | what |
|---------|------|
| [llama-chat](llama-chat/compose.yaml) | `llama-server` with Gemma 3 4B: chat in the browser at http://127.0.0.1:8080 and an OpenAI-compatible API, with a second container that calls it. 16 GB Mac or more. |
| [llama-python](llama-python/compose.yaml) | llama.cpp from Python: `llama-cpp-python` in a venv asks Gemma 3 4B one question. |

For llama-chat the image is the llama.cpp project's, at the tag of the release that this version
of virtgpu-container pairs with. The compose file takes the tag from `LLAMA_CPP_TAG`:

```sh
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
```

## llama-chat

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/llama-chat
docker compose up -d
docker compose logs -f
docker compose down
```

In the logs, wait for "listening on http://0.0.0.0:8080"; until then the web UI says "Server
unavailable". After `down` the model stays in the `llama-cache` volume (`down -v` removes it).

The first start pulls the image (about 290 MB), then downloads the model into the `llama-cache`
volume (2.5 GB) and shows no progress in the logs. To see how far it is, from
another shell:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
docker run --rm -v llama-chat_llama-cache:/cache --entrypoint du "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" -sh /cache
```

Another model from Hugging Face: `LLAMA_HF_REPO=<repo>[:<quant>] docker compose up -d`, e.g.
`LLAMA_HF_REPO=ggml-org/gemma-4-26B-A4B-it-GGUF:Q8_0`. That model is 26.9 GB and runs on a Mac
with 64 GB of memory; the download takes a while. For models of that size, prefer a directory
on the Mac shared with `share add` (see the comment in compose.yaml and "Models" in
docs/usage.md): they then survive `virtgpu-container reset` and use no VM disk.

Gemma 4 reasons before it answers. The web UI shows the reasoning apart from the answer, and
the API returns it as `reasoning_content` next to `content`. Gemma 4 E2B, the smallest, needs
`-fa off` on this GPU: see
[Limitations](../docs/usage.md#some-models-need-flash-attention-off).

Published ports need no host IP: the kit binds them on the Mac's `127.0.0.1` itself.

### Calling the API from another container

Only the `llama` service uses the GPU; that takes llama.cpp at this release's version (see
[Limitations](../docs/usage.md#limitations)). Other containers can be any image and use the
model through the OpenAI-compatible API. The compose file has one,
`ask`: `python:3.13-slim` with the OpenAI Python SDK, which finds the server through two
environment variables.

```yaml
environment:
  OPENAI_BASE_URL: http://llama:8080/v1
  OPENAI_API_KEY: unused
```

After `docker compose up -d`:

```sh
docker compose run --rm ask "Why is the sky blue?"
```

It prints the model's answer. While the server is still downloading or loading the model it
says so and waits. `ask` is not started by `docker compose up`. An application that
already talks to OpenAI needs the same two settings, with the service name of the server in the
URL; `llama-server` asks for no key.

## llama-python

llama.cpp as a library in a Python program, instead of a server in a container of its own.

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
cd examples/llama-python
docker compose run --rm python
```

The first run builds the image, which compiles llama.cpp (a minute or two), and downloads the
model into a volume (2.5 GB). [main.py](llama-python/main.py) then asks one question and prints
the answer. Before the answer, llama.cpp reports the GPU backend:

```
ggml-virtgpu: The API Remoting backend was successfully loaded and initialized
load_backend: loaded ggml-virtgpu backend from /opt/virtgpu-container/libggml-virtgpu.so
```

Three things make a program on `llama-cpp-python` use the GPU:

- It is installed with `CMAKE_ARGS="-DGGML_BACKEND_DL=ON"`, so that llama.cpp loads its backends
  at run time, in an image that has `libdrm2` ([Dockerfile](llama-python/Dockerfile)).
- The program loads the backends before it creates a model, which `llama-cpp-python` does not
  do: the first lines of `main.py`.
- The version of `llama-cpp-python` is pinned. It compiles the llama.cpp that it vendors, which
  has to fit the GPU backend of this release of virtgpu-container (see
  [Limitations](../docs/usage.md#it-has-to-be-the-llamacpp-of-this-release)). The pinned one was
  tried with v0.0.7-dev.19; another may load the backend and then fail or give wrong results.
