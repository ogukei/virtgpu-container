#!/bin/sh
# Download the three files of Qwen-Image 2.1 Turbo into /models, those that are not there yet,
# and check each against its SHA-256 as Hugging Face publishes it.
set -eu
cd /models

fetch() { # <sha256> <file> <url>
    if [ ! -f "$2" ]; then
        echo "downloading $2" >&2
        curl -L --fail --progress-bar -o "${2:?}.part" "$3"
        # a file gets its name only once it is known to be the right one
        if ! echo "$1  $2.part" | sha256sum -c --status -; then
            rm -f "${2:?}.part"
            echo "$2: what was downloaded does not have the published SHA-256; removed it" >&2
            exit 1
        fi
        mv "${2:?}.part" "${2:?}"
    fi
    echo "$1  $2" | sha256sum -c -
}

# the VAE (0.7 GB), the diffusion model (4.2 GB) and the text encoder (5.0 GB)
fetch bb21f7473051e1ac368515dd3f2e15cd44d7a11748ee8823e1ddca3e4876b7c9 qwen_image_2.1_vae_bf16.safetensors \
    https://huggingface.co/Comfy-Org/Qwen-Image-2.1/resolve/main/vae/qwen_image_2.1_vae_bf16.safetensors
fetch 8940e8b522af886e0c0f5afddf720e82dd223cb9a43580b5f61c4d740452ac20 qwen-image-2.1-turbo-Q4_K_M.gguf \
    https://huggingface.co/unsloth/Qwen-Image-2.1-Turbo-GGUF/resolve/main/qwen-image-2.1-turbo-Q4_K_M.gguf
fetch 67d1659bfe71b89d50b45a4ad1a9e5b997e5bb16ce5da66a6a6167abd569e9e2 Qwen3VL-8B-Instruct-Q4_K_M.gguf \
    https://huggingface.co/Qwen/Qwen3-VL-8B-Instruct-GGUF/resolve/main/Qwen3VL-8B-Instruct-Q4_K_M.gguf
