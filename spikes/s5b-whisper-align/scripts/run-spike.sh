#!/usr/bin/env bash
# Throwaway Spike S5b runner. Builds whisper.cpp if needed and scores tiny/base/small.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="$ROOT/.cache"
WHISPER_DIR="${WHISPER_DIR:-$CACHE/whisper.cpp}"
CLI="$WHISPER_DIR/build/bin/whisper-cli"

"$ROOT/scripts/fetch-corpus.sh"

if [[ ! -x "$CLI" ]]; then
  if [[ ! -d "$WHISPER_DIR/.git" ]]; then
    git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git "$WHISPER_DIR"
  fi
  cmake -S "$WHISPER_DIR" -B "$WHISPER_DIR/build" \
    -DCMAKE_C_COMPILER="${CC:-gcc}" -DCMAKE_CXX_COMPILER="${CXX:-g++}" \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=ON
  cmake --build "$WHISPER_DIR/build" -j"$(nproc 2>/dev/null || sysctl -n hw.ncpu)" --config Release
fi

# If models were pre-downloaded elsewhere, prefer the spike cache.
MODELS_DIR="$CACHE/models"
python3 "$ROOT/align.py" \
  --cli "$CLI" \
  --models-dir "$MODELS_DIR" \
  --models "${MODELS:-tiny,base,small}" \
  "$@"
