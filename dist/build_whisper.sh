#!/bin/bash
# Builds a whisper-server that runs on any Apple-chip Mac with macOS 14+ (the one in ../whisper/bin is
# built for this Mac only: GGML_NATIVE, macOS 26). Output: ~/Library/Application Support/Ollie/whisper/portable/.
# Uses the whisper.cpp source in whisper/src and a throwaway cmake from PyPI (via uv). Not in git (9 MB binary).
set -euo pipefail
W="$HOME/Library/Application Support/Ollie/whisper"
OUT="$W/portable"
BUILD=$(mktemp -d)
cm() { "$HOME/.local/bin/uv" tool run --from cmake cmake "$@"; }
cm -S "$W/src" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DGGML_NATIVE=OFF -DGGML_CPU_ARM_ARCH=armv8.2-a+dotprod+fp16 \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_METAL_MACOSX_VERSION_MIN=14.0 \
  -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_SDL2=OFF >/dev/null
cm --build "$BUILD" --config Release -j 10 --target whisper-server >/dev/null
mkdir -p "$OUT"
cp "$BUILD/bin/whisper-server" "$OUT/"
cp "$W/src/LICENSE" "$OUT/LICENSE-whisper.cpp.txt"
rm -rf "$BUILD"
otool -l "$OUT/whisper-server" | grep -A4 LC_BUILD_VERSION | grep minos
echo "done: $OUT/whisper-server"
