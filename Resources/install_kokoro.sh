#!/bin/bash
# Installs Ollie's open-source voice (Kokoro-82M via kokoro-onnx) into
# ~/Library/Application Support/Ollie/kokoro: uv, a Python 3.12 venv, and the model files.
# Files already there (uv, models; e.g. copied in by the family package's setup) aren't downloaded again.
# KOKORO_DIR overrides the folder (for testing).
set -euo pipefail
K="${KOKORO_DIR:-$HOME/Library/Application Support/Ollie/kokoro}"
mkdir -p "$K/bin" "$K/models" "$K/dl"

if [ ! -x "$K/bin/uv" ]; then
  echo "==> uv"
  curl -fsSL -o "$K/dl/uv.tar.gz" https://github.com/astral-sh/uv/releases/latest/download/uv-aarch64-apple-darwin.tar.gz
  tar xzf "$K/dl/uv.tar.gz" -C "$K/dl"
  cp "$K/dl/uv-aarch64-apple-darwin/uv" "$K/bin/"
fi

echo "==> python venv + kokoro-onnx"
export UV_PYTHON_INSTALL_DIR="$K/python" UV_CACHE_DIR="$K/dl/uv-cache"
# Always its own Python in $K/python (downloaded once), never one that happens to be on this Mac.
export UV_PYTHON_PREFERENCE=only-managed
"$K/bin/uv" venv --python 3.12 "$K/venv"
"$K/bin/uv" pip install --python "$K/venv/bin/python" kokoro-onnx soundfile

echo "==> model (~310 MB) + voices (~27 MB)"
R=https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0
[ -f "$K/models/kokoro-v1.0.onnx" ] || curl -fL -o "$K/models/kokoro-v1.0.onnx" "$R/kokoro-v1.0.onnx"
[ -f "$K/models/voices-v1.0.bin" ] || curl -fL -o "$K/models/voices-v1.0.bin" "$R/voices-v1.0.bin"
echo "done: $K"
