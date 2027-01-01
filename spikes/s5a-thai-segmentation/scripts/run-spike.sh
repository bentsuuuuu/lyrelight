#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CRATE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

cd "${CRATE_DIR}"

MODE="${1:---full}"

echo "==> Running unit tests (release)..."
cargo test --release

echo ""
echo "==> Running Spike S5a (${MODE})..."
cargo run --release -- "${MODE}"
