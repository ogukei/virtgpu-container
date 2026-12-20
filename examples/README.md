# Examples

Every command here talks to the kit's VM, not Docker Desktop: set `DOCKER_HOST` in each shell
(or use a docker context, see [docs/usage.md](../docs/usage.md#connecting-your-cli)). Without it,
compose reaches Docker Desktop, where the containers run without the GPU.

Run one example at a time, and `docker compose down` before the next: one program uses the GPU
at a time (see [Limitations](../docs/usage.md#one-program-on-the-gpu-at-a-time)).

| example | what |
|---------|------|
| [llama-chat](llama-chat/compose.yaml) | `llama-server` with Gemma 3 4B: chat in the browser at http://127.0.0.1:8080, with pictures as well as text, and an OpenAI-compatible API. 16 GB Mac or more. |
| [llama-api](llama-api/compose.yaml) | A Python program in a container of its own asks `llama-server` one question through that API, with the OpenAI SDK. |
| [llama-tts](llama-tts/compose.yaml) | Text to speech: `llama-server` with Qwen3-TTS turns a sentence into a WAV file, through the OpenAI-compatible API. |
| [llama-embeddings](llama-embeddings/compose.yaml) | Search by meaning: `llama-server` with EmbeddingGemma embeds a text, and a Python program finds the passages that answer a question. |
| [llama-python](llama-python/compose.yaml) | llama.cpp from Python: `llama-cpp-python` in a venv asks Gemma 3 4B one question. |
| [stable-diffusion](stable-diffusion/compose.yaml) | Image generation: stable-diffusion.cpp, built for the GPU of this release, makes a picture from a prompt with Qwen-Image 2.1 Turbo. |
| [sbx-opencode-integration](sbx-opencode-integration/compose.yaml) | A coding agent in a sandbox: OpenCode in Docker Sandboxes (`sbx`) works on a project with Flint 1.1, a model made for coding agents, which `llama-server` runs for it. It has been run on an M4 Pro with 64 GB of memory. |

The examples download Gemma 3 4B, and llama-embeddings downloads EmbeddingGemma, which Google
provides under the [Gemma Terms of Use](https://ai.google.dev/gemma/terms). Gemma 4, named below for a larger
model, is Apache-2.0. So are Qwen3-TTS, the model of the llama-tts example, and Flint 1.1, the
model of the sbx-opencode-integration example.

The stable-diffusion example downloads Qwen-Image 2.1 Turbo and its VAE, which are under the
[Qwen Research License](https://huggingface.co/Qwen/Qwen-Image-2.1-Turbo/blob/main/LICENSE):
for non-commercial use, that is research or evaluation, and nothing else. Its text encoder,
Qwen3-VL 8B, is Apache-2.0. That license is the model's; it has nothing to do with the license
of virtgpu-container. The files come from three repositories on Hugging Face: the model as
quantized by Unsloth, the VAE as repackaged by Comfy-Org, and the text encoder from Qwen.

In llama-chat, llama-api, llama-tts, llama-embeddings and sbx-opencode-integration the image is the
llama.cpp project's, at the tag of the release that this version of virtgpu-container pairs with.
The compose files take the tag from `LLAMA_CPP_TAG`:

```sh
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
```

## llama-chat

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/llama-chat
docker compose run --rm download
docker compose up -d
docker compose logs -f
docker compose down
```

`docker compose run --rm download` pulls the image (about 310 MB), then downloads the model into
the `llama-cache` volume (3.3 GB: the model, and the part of it that reads images) with a
progress bar, and exits. When the model is already in the volume it returns at once. Without
this step the server downloads the model itself at its first start, but its log shows no
progress: llama.cpp draws the bar only on a terminal, which `docker compose run` gives it and
the server started by `up` does not have. Ctrl-C stops the download, and the same line run
again goes on from where it stopped.

In the logs, wait for "listening on http://0.0.0.0:8080"; until then the web UI says "Server
unavailable". After `down` the model stays in the `llama-cache` volume (`down -v` removes it).

The port has no host IP in the compose file: virtgpu-container publishes it on the Mac's
`127.0.0.1` itself.

Another model from Hugging Face: put `LLAMA_HF_REPO=<repo>[:<quant>]` in front of both
commands, `docker compose run --rm download` and `docker compose up -d`; an `up` without it
starts the default model. For example, `LLAMA_HF_REPO=ggml-org/gemma-4-26B-A4B-it-GGUF:Q8_0`:
that model is 26.9 GB and runs on a Mac with 64 GB of memory. For models of that size, prefer a
directory on the Mac shared with `share add` (see "Models" in
[docs/usage.md](../docs/usage.md#models)): they then survive `virtgpu-container reset` and use
no VM disk. A model that reads images brings that part with it, as Gemma 4 does; on the GPU,
only Gemma 3's was tried.

Gemma 4 reasons before it answers. The web UI shows the reasoning apart from the answer, and
the API returns it as `reasoning_content` next to `content`.

## llama-api

Only llama.cpp uses the GPU (see [Limitations](../docs/usage.md#limitations)). Everything else
can be an ordinary container that uses the model through the OpenAI-compatible API.

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/llama-api
docker compose run --rm download
docker compose run --rm python
docker compose down
```

`run --rm download` downloads the model (2.5 GB) with a progress bar and exits, as in
llama-chat. `run --rm python` builds the image of the Python program, starts `llama-server` with
it, and prints the question and the answer of [main.py](llama-api/main.py). Without the download
step the server downloads the model at its first start: the program waits for it meanwhile,
without saying so. `down` stops the server.

The program is the OpenAI SDK with nothing particular to llama.cpp in it. It finds the server
through two environment variables, set in the compose file:

```yaml
environment:
  OPENAI_BASE_URL: http://llama:8080/v1
  OPENAI_API_KEY: unused
```

An application that already talks to OpenAI needs the same two settings, with the service name
of the server in the URL; `llama-server` asks for no key. A program on the Mac reaches the
server of llama-chat at `http://127.0.0.1:8080/v1`.

## llama-tts

Text to speech. `llama-server`, in the same image as llama-chat, loads
[Qwen3-TTS](https://huggingface.co/ggml-org/Qwen3-TTS-12Hz-1.7B-Base-GGUF) and answers a
sentence with a WAV file.

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/llama-tts
docker compose run --rm download
docker compose up -d
docker compose logs -f
```

The `run` line downloads the model (1.5 GB) with a progress bar and exits, as in llama-chat.
The `up` line starts the server, and the `logs` line follows its log: when it says "listening on
http://0.0.0.0:8080", from another shell on the Mac:

```sh
curl http://127.0.0.1:8080/v1/audio/speech -H 'Content-Type: application/json' \
  -d '{"input": "Hello from a container."}' -o hello.wav
afplay hello.wav
```

`docker compose down` stops the server.

- `/v1/audio/speech` is the endpoint of the OpenAI API. The answer is a WAV file (24 kHz, mono),
  where OpenAI's answers with MP3.
- Another language goes next to the sentence: `{"input": "こんにちは。", "lang": "ja"}`. The
  model speaks ten, listed in
  [llama.cpp's notes on text to speech](https://github.com/ggml-org/llama.cpp/blob/master/tools/tts/README.md).
- The server answers one request at a time (`-np 1` in the compose file), a short sentence in
  a little over a second on an M4 Pro. With llama-server's usual four slots, each slot that has
  spoken holds about 1.2 GB of the VM's memory, which a VM of 4 GiB does not have for more than
  two: the server is then killed (the container exits with 137).
- The voice changes from one request to the next. `"seed": 42` gives the same voice each time.
  A recording gives its voice, through the server's own endpoint:
  `curl http://127.0.0.1:8080/tts -F "input=Hello." -F "speaker_ref=@voice.wav;type=audio/wav" -o hello.wav`

## llama-embeddings

Search by meaning. `llama-server` loads
[EmbeddingGemma](https://huggingface.co/ggml-org/embeddinggemma-300M-GGUF) and turns texts into
embeddings; a Python program in a container of its own uses them to find the passages of a text
that answer a question. Here the text is the documentation of virtgpu-container:

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/llama-embeddings
docker compose run --rm download
cat ../../docs/*.md | docker compose run --rm -T search "Can another computer on my network connect to the server?"
docker compose down
```

`run --rm download` downloads the model (0.3 GB) with a progress bar and exits, as in
llama-chat. `run --rm -T search` builds the image of the program, starts `llama-server` with it,
and prints the three passages closest to the question, each with its score and the heading it
stands under:

```
0.46  Reaching a port from another machine
      Without a rule, an SSH tunnel from the other machine reaches the port too, when Remote Login is
      on for the Mac. The port then appears on that machine's `127.0.0.1`:
      ...

0.44  Reaching a port from another machine
      To let other machines reach a port, for example to call llama.cpp's API from another computer,
      add a rule for it on `0.0.0.0`:
      ...

0.38  Ports and network
      - `-p HOST:GUEST` works as with Docker Desktop. A published port listens on the Mac's
        `127.0.0.1` unless a rule says otherwise (below), and host ports below 1024 are not forwarded.
      ...
```

Without the download step the server downloads the model at its first start: the program waits
for it meanwhile, without saying so, and `docker compose logs llama` shows what the server is
doing. `down` stops the server. On an M4 Pro the documentation, about fifty passages, is
embedded in 0.8 seconds.

- The search goes by meaning, not by words: the first passage has neither "computer" nor
  "connect" in it. A question in another language works too: the model was trained on over a
  hundred.
- The text comes in on standard input, since a container sees no file of the Mac's: any text
  does, for example `cat ~/notes/*.md`. `-T` keeps a terminal out of the way.
- [search.py](llama-embeddings/search.py) is the OpenAI SDK (`client.embeddings.create`) and a
  hundred lines in all. It cuts the text into passages of at most 1,200 characters, at Markdown
  headings and blank lines where there are any, and embeds them again on every run: a program
  that searches often would keep the embeddings.
- `llama-server` runs with `-ub 2048`, to embed a passage in one piece: it otherwise takes 512
  tokens at a time and refuses a longer text.

## llama-python

llama.cpp as a library in a Python program, instead of a server in a container of its own.

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
cd examples/llama-python
docker compose run --rm python
```

The first run builds the image, which compiles llama.cpp (a minute or two), and downloads the
model into a volume (2.5 GB). [main.py](llama-python/main.py) then prints one question and the
answer. Before them, llama.cpp reports the GPU backend:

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
  [Limitations](../docs/usage.md#it-has-to-be-the-llamacpp-of-this-release)). The pinned one has
  a llama.cpp from just after v1.0.0, older than the one this release is built for (v1.1.1), and
  the example was tried with it; another may load the backend and then fail or give wrong
  results.

## stable-diffusion

llama.cpp does not make pictures. [stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp)
does, on the same ggml, and this example builds it so that it runs on the GPU here.

```sh
virtgpu-container down
VIRTGPU_CONTAINER_MEMORY_MIB=8192 virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/stable-diffusion
docker compose build
docker compose run --rm models
docker compose run --rm -T generate "a lovely cat holding a sign that says hello" > cat.png
```

- The VM is started with 8 GiB of memory, not the 4 GiB it has by default
  ([VM size](../docs/usage.md#vm-size)): one file of stable-diffusion.cpp takes more than 3 GB
  to compile. With 4 GiB the compiler is killed and the build stops.
- `build` compiles ggml and stable-diffusion.cpp in the VM, two files at a time: about five
  minutes on an M4 Pro.
- `models` downloads the model's three files into a volume, 9.9 GB of the VM's disk, and checks
  each against its SHA-256. Run again, it only checks.
- `generate` writes one picture, a PNG of 1024x1024, to its standard output, and
  stable-diffusion.cpp's log to the terminal. `-T` keeps a terminal from getting in the way of
  the picture. On an M4 Pro it takes about four minutes.

The log says where each part of the model runs:

```
auto-fit: --backend "diffusion=[virtgpu] MTL0,te=[virtgpu] MTL0,vae=[virtgpu] MTL0"
```

What follows the prompt goes to `sd-cli`, after the options of
[generate.sh](stable-diffusion/generate.sh). A smaller picture is quicker, 384x384 took 31
seconds, and the seed is 42 unless you name one (a negative one is random):

```sh
docker compose run --rm -T generate "a lighthouse at dusk, oil painting" -W 384 -H 384 -s 7 > lighthouse.png
```

What makes stable-diffusion.cpp use the GPU, and what to know about it:

- It is built against the ggml of the llama.cpp that this release of virtgpu-container is built
  for, with backends loaded at run time ([Dockerfile](stable-diffusion/Dockerfile)). The release
  comes from `LLAMA_CPP_TAG`: after an upgrade of virtgpu-container, build again. The image of
  the stable-diffusion.cpp project itself does not run on the GPU here.
- The build applies two patches to stable-diffusion.cpp's source
  ([patches/](stable-diffusion/patches/)), each of which says what it changes and why. One of
  them cuts the names of a model's weights at 63 characters. Qwen-Image 2.1 Turbo loads
  correctly that way.
- The image is stable-diffusion.cpp's `sd-cli` as a whole, and `generate` is only a set of
  options for this model. Another model that stable-diffusion.cpp supports can be tried by
  running `sd-cli` yourself (`docker compose run --rm --entrypoint sd-cli generate ...`), with
  its files and its output (`-o`) under `/models`, the volume. None was tried on the GPU: a
  model whose weights have long names may load wrongly, and one that needs an operation the
  Mac's GPU does not run in that form may stop the VM.
- The model's weights take about 9 GB of the Mac's memory. The example was tried on a Mac with
  64 GB.
- It was tried with llama.cpp v1.1.1 and stable-diffusion.cpp `master-1104-5dcfa79`, the commit
  the Dockerfile names.
- The picture is not the same, pixel for pixel, as the one a CPU makes from the same prompt and
  seed: the two compute in a different order. On the GPU the same prompt and seed give the same
  picture again.
- With `virtgpu-container gpu --on-request`, add `devices: ["/dev/dri"]` to the `generate`
  service.

## sbx-opencode-integration

A coding agent with its model on the Mac. [OpenCode](https://opencode.ai) runs in a sandbox of
[Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (`sbx`), where it reads and changes
the files of one project, and `llama-server` runs
[Flint 1.1](https://huggingface.co/ggml-org/Flint-v1.1-GGUF), a model made for coding agents,
for it on the GPU. It needs `sbx` 0.45 or later.

Start the server:

```sh
virtgpu-container up
export DOCKER_HOST="$(virtgpu-container socket)"
export LLAMA_CPP_TAG="$(virtgpu-container image-tag)"
cd examples/sbx-opencode-integration
docker compose run --rm download
docker compose up -d
docker compose logs -f
```

The `run` line downloads the model (23.4 GB) with a progress bar and exits, as in llama-chat.
The model goes into a volume, on the VM's disk, which is 60 GiB unless you made it larger: for
another way see "Models" in [docs/usage.md](../docs/usage.md#models). The `up` line starts the
server, and the `logs` line follows its log.

When the log says "listening on http://0.0.0.0:8080", start OpenCode from another shell, in
the same directory, with the project it is to work on:

```sh
sbx run opencode --kit ./llama-server ~/my-project
```

`sbx` makes a sandbox for the project and starts OpenCode in it, with the model of the server
selected. On the way it warns that it has no OpenAI credentials: the example needs none.
`docker compose down` stops the server; the sandbox is `sbx`'s to stop and remove (`sbx ls`,
`sbx rm`).

A first task to give it, in an empty project:

```text
Build a command-line tool in Python called "logstat" that summarizes a web server access log in Common Log Format.

- `python -m logstat access.log` prints: total requests, requests per status code, the 5 most requested paths, and the 5 busiest hours.
- `--json` prints the same summary as JSON.
- Skip lines that do not parse, and report how many were skipped.
- Use only the standard library.
- Write unit tests with unittest, including a small sample log as a fixture, and run them until they pass.
- Add a short README.md with usage.
```

On an M4 Pro the task takes about a quarter of an hour: the model thinks at length before it
writes the first file, and it installs Python first, which the sandbox comes without.

What joins the two is the kit, [llama-server.yaml](sbx-opencode-integration/llama-server/llama-server.yaml). It
adds two things to the `opencode` kit that `sbx` ships:

- A rule that lets the sandbox reach port 8080 of the Mac, and no other port of it. From a
  sandbox the Mac is `host.docker.internal`, and the request arrives at the Mac's `127.0.0.1`,
  where virtgpu-container publishes the server's port: no rule of `virtgpu-container ports` is
  needed.
- OpenCode's configuration: the server as a provider, at
  `http://host.docker.internal:8080/v1`, and its model as the one to start with.

And what to know about it:

- A sandbox keeps the kit it was made with. After a change to the kit, make another sandbox
  (`--name` gives it a name of its own), or remove the first one.
- The server runs with a context of 65,536 tokens (`-c` in the compose file), and the kit tells
  OpenCode the same number (`limit.context`), so that OpenCode shortens a long conversation
  before the server refuses it. Change the two together.
- Another model from Hugging Face goes in front of both `docker compose` commands, as in
  llama-chat (`LLAMA_HF_REPO`). It has to be one that calls tools. OpenCode goes on showing the
  name in the kit: `llama-server` serves the one model it loaded, whatever name a request
  carries. The compose file's `--temp`, `--top-p` and `--top-k` are what Flint's card
  recommends: change them for another model.
