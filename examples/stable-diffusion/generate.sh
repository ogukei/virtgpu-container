#!/bin/sh
# generate PROMPT [sd-cli options]: one picture (PNG) on standard output, sd-cli's log on
# standard error. Options given after the prompt come last on sd-cli's command line.
set -eu
prompt="${1:?usage: generate PROMPT [sd-cli options]}"
shift

# Eight steps with this schedule and no guidance is how Qwen-Image 2.1 Turbo is meant to be run.
# Flash attention is set and not left to sd-cli's timing probe, which picks one or the other from
# run to run: the same prompt and seed then give the same picture.
sd-cli \
    --diffusion-model /models/qwen-image-2.1-turbo-Q4_K_M.gguf \
    --vae /models/qwen_image_2.1_vae_bf16.safetensors \
    --llm /models/Qwen3VL-8B-Instruct-Q4_K_M.gguf \
    --sigmas qwen-image-2.1-turbo --steps 8 --cfg-scale 1.0 --sampling-method euler \
    --flash-attn off -W 1024 -H 1024 \
    -p "$prompt" "$@" -o /tmp/picture.png >&2
cat /tmp/picture.png
