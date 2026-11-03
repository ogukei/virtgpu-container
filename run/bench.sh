#!/usr/bin/env bash
# Side-by-side llama-bench: host-native Metal vs. container via VirtGPU, same model, same commit.
# The ratio (virtgpu / native) is the number worth publishing.
#   ./bench.sh                      # uses the Qwen3.8-27B file from models/kit.env
#   MODEL_GGUF=/path/x.gguf ./bench.sh
#   PP=512 TG=128 REPS=3 ./bench.sh
source "$(dirname "$0")/../host/env.sh"
export CONTAINERS_MACHINE_PROVIDER=libkrun

PP="${PP:-512}"; TG="${TG:-128}"; REPS="${REPS:-3}"
if [[ -z "${MODEL_GGUF:-}" ]]; then
  source "$MODELS_DIR/qwen3.8-27b/kit.env" 2>/dev/null || die "no model; set MODEL_GGUF or run models/get-qwen3.8-27b.sh"
fi
[[ -f "$MODEL_GGUF" ]] || die "model missing: $MODEL_GGUF"
NATIVE_BENCH="$LLAMA_MAC_BUILD/bin/llama-bench"
[[ -x "$NATIVE_BENCH" ]] || die "host llama-bench missing (host/10-build-llama-host.sh)"

OUT="$KIT_LOG/bench-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
COMMON=(-m "$MODEL_GGUF" -p "$PP" -n "$TG" -r "$REPS" -ngl 99 -o json)

log "[1/2] native Metal (host)"
"$NATIVE_BENCH" "${COMMON[@]}" > "$OUT/native.json" 2> "$OUT/native.err"

log "[2/2] VirtGPU (container -> host Metal)"
podman run --rm --device /dev/dri --security-opt label=disable --cgroupns host --user root:root \
  -v "$MODELS_DIR:$MODELS_DIR:ro" --entrypoint llama-bench "$GUEST_IMAGE_TAG" \
  "${COMMON[@]}" > "$OUT/virtgpu.json" 2> "$OUT/virtgpu.err"

python3 - "$OUT" <<'PY'
import json, sys, pathlib
out = pathlib.Path(sys.argv[1])
def load(p):
    d = json.loads(p.read_text())
    return {r["test"] if "test" in r else f'{"pp" if r.get("n_prompt") else "tg"}{r.get("n_prompt") or r.get("n_gen")}': r for r in d}
try:
    nat, vg = load(out/"native.json"), load(out/"virtgpu.json")
except Exception as e:
    print("could not parse results:", e); print((out/"virtgpu.err").read_text()[-2000:]); sys.exit(1)
first = next(iter(nat.values()))
print(f"\nmodel: {first.get('model_filename','?')}  backend(native)={first.get('backends','?')}  backend(vm)={next(iter(vg.values())).get('backends','?')}")
print(f"{'test':<8}{'native t/s':>14}{'virtgpu t/s':>14}{'ratio':>8}")
for k in nat:
    a = nat[k]["avg_ts"]; b = vg.get(k, {}).get("avg_ts", float('nan'))
    print(f"{k:<8}{a:>14.2f}{b:>14.2f}{b/a:>8.2f}")
print(f"\nraw: {out}/")
PY
