# Examples

Every command here talks to the kit's VM, not Docker Desktop: set `DOCKER_HOST` in each shell
(or use a docker context, see [docs/README.md](../docs/README.md#connecting-your-cli)). Without it,
compose reaches Docker Desktop and fails with "No such image: localhost/llama-cpp-virtgpu:...".

| example | what |
|---------|------|
| [llama-chat](llama-chat/compose.yaml) | `llama-server` with Gemma 3 4B: chat in the browser at http://127.0.0.1:8080 and an OpenAI-compatible API. 16 GB Mac or more. |

## llama-chat

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
cd examples/llama-chat
docker compose up -d
docker compose logs -f     # wait for "listening on http://0.0.0.0:8080"; until then the web UI
                           # says "Server unavailable"
docker compose down        # the model stays in the llama-cache volume (down -v removes it)
```

The first start downloads the model into the `llama-cache` volume (2.5 GB, about a minute) and
shows no progress in the logs. To see how far it is, from another shell:

```sh
export DOCKER_HOST="$(virtgpu-container socket)"
docker run --rm -v llama-chat_llama-cache:/cache --entrypoint du localhost/llama-cpp-virtgpu:<commit> -sh /cache
```

(`<commit>` is the tag in compose.yaml, also shown by `virtgpu-container status`.)

Another model from Hugging Face: `LLAMA_HF_REPO=<repo>[:<quant>] docker compose up -d`, e.g.
`LLAMA_HF_REPO=ggml-org/gemma-3-27b-it-GGUF:Q8_0` (28.7 GB, a 64 GB Mac; the download takes about
15 minutes). For models of that size, prefer a directory on the Mac shared with `--share` (see the
comment in compose.yaml and "Large models" in docs/README.md): they then survive
`virtgpu-container reset` and use no VM disk.

The image (`localhost/llama-cpp-virtgpu:<commit>`) is loaded into the VM by `virtgpu-container up`;
it is on no registry, hence `pull_policy: never`. Published ports need no host IP: the kit binds
them on the Mac's `127.0.0.1` itself.
