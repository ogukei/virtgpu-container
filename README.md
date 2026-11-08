# virtgpu-container

GGML (llama.cpp) on Apple Silicon, GPU-accelerated through the GGML-VirtGPU (API Remoting)
backend, with the workload isolated in a Linux container inside a libkrun/krunkit VM.

Status: working on real hardware (M4 Pro, macOS 26) since `v0.0.1-dev.9`; `v0.0.2` replaced the
bash CLI with a Rust binary; `v0.0.3` renamed it from ggml-virt to ggml-container and `v0.0.6` to
virtgpu-container. Usage: [docs/README.md](docs/README.md).

```
VERSIONS            pinned commits and hashes (embedded into the CLI at build time, read by .github/workflows/ci/*.sh)
Cargo.toml, src/    the virtgpu-container CLI (Rust, single binary)
  src/cli/            commands: up / down / status / socket; update-vm / reset / ssh / logs
  src/daemon/         long-running kit process: the port forwarder
  src/kit/            shared: state layout, pid tokens, Seatbelt profiles, pins, ssh, HTTP over unix
profiles/           Seatbelt profiles (kit.sb + per-unit fragments, cli.sb) and acceptance tests
guest/Containerfile guest container image (built in CI)
examples/           docker compose examples (llama-chat: Gemma 3 4B chat server)
.github/workflows/  build.yml (tags, manual), pins.yml (upstream pins, weekly)
  ci/                 the scripts the workflows run; under .github/workflows so that a token without the
                      Workflows permission cannot change them (scan-pins.sh: pins workflow)
.github/dependabot.yml  Actions (pinned by SHA) and Cargo crates
docs/               user docs; README.scaffold.md is the original scaffold README (history)
scaffold/           original scaffold tarball and README (unchanged)
```

Development: `cargo test`, `cargo clippy --all-targets -- -D warnings` and the same with
`--target aarch64-apple-darwin` (checks the macOS-only code without linking). `unsafe` is forbidden
and `unwrap` / `expect` / indexing / `panic!` are denied crate-wide.

Keeping up with upstream: every week the pins workflow proposes minor / patch updates of
`VERSIONS` (released at least 7 days ago, hashes recomputed) in one PR, everything else it can write
(majors, llama.cpp master, virglrenderer, the next Fedora, Rust) in a second PR that needs a test on
hardware, and lists what it could not write (a patch that no longer applies) in one issue; Dependabot
does the same for Actions and crates. Nothing is built on those PRs: review, merge, then tag a
release. For an urgent fix, run the workflow by hand with `urgent` set to the component(s). The
commits are made through the API (signed by GitHub, authored by github-actions[bot]); the PRs and
the issue need the secret `PINS_TOKEN`, a fine-grained PAT for this repository only, with Contents,
Pull requests and Issues read/write (GITHUB_TOKEN may not open pull requests in this organisation).

Design and decision history live outside this repo (workspace `agent/tasks/virtgpu-container/design/`).

## License

MIT, see [LICENSE](LICENSE). The release bundle and the guest image contain third-party software under
its own licenses; [NOTICE](NOTICE) lists each component and [THIRD_PARTY_LICENSES/](THIRD_PARTY_LICENSES/)
holds the license texts. Both ship inside the bundle.
