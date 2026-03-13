#!/bin/bash
# build.sh - Build the ANEServices C API probe binary.
#
# Stage 3 / Experiment 3: Compile ane_services_probe.m against the macOS SDK.
# The binary is placed next to this script.
#
# Usage:
#   bash stage3/experiments/exp3_ane_services/build.sh
#
# Requirements:
#   - Xcode Command Line Tools (clang, xcrun)
#   - macOS (uses Foundation + dlopen/dlsym against private frameworks)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Walk up three levels from the script to find the repo root.
# Layout: <repo_root>/stage3/experiments/exp3_ane_services/build.sh
cd "$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")"
REPO_ROOT="$(pwd)"

SRC="$REPO_ROOT/stage3/experiments/exp3_ane_services/ane_services_probe.m"
OUT="$REPO_ROOT/stage3/experiments/exp3_ane_services/ane_services_probe"

echo "Repo root : $REPO_ROOT"
echo "Source    : $SRC"
echo "Output    : $OUT"
echo ""

# Resolve the active macOS SDK path via xcrun so the build works with any
# Xcode version installed on the machine.
SDK="$(xcrun --show-sdk-path)"
echo "SDK       : $SDK"
echo ""

clang \
    -fobjc-arc \
    -framework Foundation \
    -isysroot "$SDK" \
    "$SRC" \
    -o "$OUT"

echo "Build successful"
echo "Run with: $OUT"
