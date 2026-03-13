#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
# cd to repo root (parent of stage1)
cd "$(dirname "$PROJECT_DIR")"

clang -fobjc-arc -framework CoreML -framework Foundation \
    -isysroot "$(xcrun --show-sdk-path)" \
    stage1/src/ane_runner.m -o stage1/ane_runner

echo "Build successful: stage1/ane_runner"
file stage1/ane_runner
