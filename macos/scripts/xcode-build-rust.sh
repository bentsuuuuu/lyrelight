#!/usr/bin/env bash
# Xcode Run Script: build the Rust staticlib and generate UniFFI Swift.
set -euo pipefail

if [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
  export LYRELIGHT_CARGO_PROFILE=release
else
  export LYRELIGHT_CARGO_PROFILE=debug
fi

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-26.0}"
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/generate-uniffi.sh"
