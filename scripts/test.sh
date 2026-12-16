#!/bin/bash
# Offline application checks on macOS, with no signing or device required.
set -euo pipefail
cd "$(dirname "$0")/.."

# As in core/build-xcframework.sh, Askama needs a canonical Cargo cache path.
if [[ -d "${CARGO_HOME:-$HOME/.cargo}" ]]; then
  export CARGO_HOME="$(cd "${CARGO_HOME:-$HOME/.cargo}" && pwd -P)"
fi
cargo test --locked --manifest-path core/Cargo.toml
scripts/tests/app-model.sh
scripts/test-wave.sh
scripts/tests/cache-upgrade.sh
scripts/tests/audio-inspection.sh
scripts/tests/dsp.sh
