#!/bin/bash
# build.sh — Build iosurface_observer for Stage 3 / Experiment 4.
#
# Run from anywhere; the script navigates to the repo root automatically.
# Output binary: stage3/experiments/exp4_iosurface/iosurface_observer
#
# Usage:
#   ./stage3/experiments/exp4_iosurface/build.sh
#   # then run from repo root:
#   ./stage3/experiments/exp4_iosurface/iosurface_observer

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Navigate up three levels: exp4_iosurface -> experiments -> stage3 -> repo root
cd "$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")"

echo "Building from repo root: $(pwd)"

clang -fobjc-arc \
    -framework Foundation \
    -framework IOSurface \
    -framework CoreML \
    -isysroot "$(xcrun --show-sdk-path)" \
    stage3/experiments/exp4_iosurface/iosurface_observer.m \
    -o stage3/experiments/exp4_iosurface/iosurface_observer

echo "Build successful: stage3/experiments/exp4_iosurface/iosurface_observer"
file stage3/experiments/exp4_iosurface/iosurface_observer
