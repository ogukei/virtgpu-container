#!/usr/bin/env bash
# Download a Qwen3.8-27B GGUF (+ the vision projector) into $MODELS_DIR.
#   ./get-qwen3.8-27b.sh            -> Q6_K  (~22 GB; good default for 64 GB unified memory)
#   QUANT=Q8_0 ./get-qwen3.8-27b.sh -> Q8_0  (~29 GB)
#   QUANT=Q4_K_M ./get-qwen3.8-27b.sh
# Requires: pip install -U huggingface_hub   (provides the `hf` CLI)
source "$(dirname "$0")/../host/env.sh"

REPO="${REPO:-unsloth/Qwen3.8-27B-GGUF}"
QUANT="${QUANT:-Q6_K}"
DEST="$MODELS_DIR/qwen3.8-27b"
mkdir -p "$DEST"

command -v hf >/dev/null || die "install the Hugging Face CLI first: python3 -m pip install -U huggingface_hub"

log "downloading $REPO :: *${QUANT}* + mmproj -> $DEST"
hf download "$REPO" --include "*${QUANT}*.gguf" "*mmproj*" --local-dir "$DEST"

log "files:"
find "$DEST" -name '*.gguf' -exec ls -lh {} \; | sed 's/^/    /'
# quant repos sometimes nest files in a per-quant folder, so search recursively
MODEL="$(find "$DEST" -name "*${QUANT}*.gguf" ! -name '*mmproj*' | sort | head -1)"
MMPROJ="$(find "$DEST" -name '*mmproj*.gguf' | sort | head -1)"
[[ -n "$MODEL" ]] || die "no *${QUANT}*.gguf found under $DEST — check the repo's file list"
# split GGUFs (-00001-of-0000N) load from the first shard; llama.cpp finds the rest automatically
cat > "$DEST/kit.env" <<EOF
MODEL_GGUF="$MODEL"
MMPROJ_GGUF="$MMPROJ"
EOF
log "wrote $DEST/kit.env (used by run/serve.sh and run/bench.sh)"
