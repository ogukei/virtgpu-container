# ggml-virt

GGML (llama.cpp) on Apple Silicon, GPU-accelerated through the GGML-VirtGPU (API Remoting)
backend, with the workload isolated in a Linux container inside a libkrun/krunkit VM.

Status: CI builds the bundle (`v0.0.1-dev.1`); first run on real hardware pending. Usage: [docs/README.md](docs/README.md).

```
VERSIONS            pinned commits and hashes (sourced by every script)
bin/ggml-virt       single CLI (up / down / status / socket / context; fetch / reset / ssh / logs)
lib/                CLI implementation (bash): common.sh (state, pids, shares), sandbox.sh (Seatbelt), machine.sh (up/down + process bodies), fetch.sh, status.sh
helper/             virtgpu-helper (Go): serve-ignition, port-forwarder
profiles/           Seatbelt profiles (kit.sb) and acceptance tests
guest/Containerfile guest container image (built in CI)
ci/                 build scripts run by GitHub Actions
.github/workflows/  build.yml, release.yml
dev/                owner-side files for the development Mac (sb-login, dev.sb, install script)
docs/               user docs; README.scaffold.md is the original scaffold README (history)
scaffold/           original scaffold tarball and README (unchanged)
```

Design and decision history live outside this repo (workspace `agent/tasks/ggml-virt/design/`).
