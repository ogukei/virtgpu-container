#!/usr/bin/env bash
# The checks to pass before a pull request: formatting, clippy, the unit tests, and shellcheck over
# the scripts. Runs in the dev container (.devcontainer/bootstrap.sh starts it):
#   devcontainer exec --workspace-folder . -- bash .github/workflows/ci/check.sh
#
# clippy runs twice because the code that ships is compiled only for aarch64-apple-darwin: the
# second run type-checks and lints the macOS-only code on Linux (clippy does not link, so the
# target's standard library is all it needs). The tests run for Linux.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."

run() { printf '\033[1;34m[check]\033[0m %s\n' "$*"; "$@"; }

run cargo fmt --all -- --check
run cargo clippy --locked --all-targets -- -D warnings
run cargo clippy --locked --all-targets --target aarch64-apple-darwin -- -D warnings
run cargo test --locked

scripts=()
while IFS= read -r -d '' f; do scripts+=("$f"); done \
  < <(find .devcontainer .github profiles -name '*.sh' -print0 | sort -z)
run shellcheck --severity=warning --external-sources "${scripts[@]}"

printf '\033[1;34m[check]\033[0m all checks passed\n'
