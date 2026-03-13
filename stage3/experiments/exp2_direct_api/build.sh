#!/bin/bash
# build.sh
#
# Stage 3 / Experiment 2: Build script for ane_direct_call
#
# Compiles ane_direct_call.m with ARC, linking Foundation and IOSurface.
# No CoreML dependency — that is the whole point of this experiment.
#
# Usage:
#   bash stage3/experiments/exp2_direct_api/build.sh
#
# The binary is written next to this script:
#   stage3/experiments/exp2_direct_api/ane_direct_call
#
# To run (Apple Silicon only, may need ANE entitlement):
#   ./stage3/experiments/exp2_direct_api/ane_direct_call

set -euo pipefail

# Resolve paths relative to the repo root regardless of where the script is
# invoked from.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")"

echo "Working directory: $(pwd)"
echo "SDK path: $(xcrun --show-sdk-path)"

clang \
    -fobjc-arc \
    -framework Foundation \
    -framework IOSurface \
    -isysroot "$(xcrun --show-sdk-path)" \
    -lobjc \
    stage3/experiments/exp2_direct_api/ane_direct_call.m \
    -o stage3/experiments/exp2_direct_api/ane_direct_call

echo "Build successful"
echo "Binary: stage3/experiments/exp2_direct_api/ane_direct_call"
