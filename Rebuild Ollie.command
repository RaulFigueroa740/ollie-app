#!/bin/bash
# Rebuilds and reinstalls Ollie (same as ./build.sh), then waits so you can read the result.
cd "$(dirname "$0")"
./build.sh 2>&1 | tee build/last-build.log
echo
echo "Exit: ${PIPESTATUS[0]}  (0 = success). You can close this window."
