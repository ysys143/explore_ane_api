#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

RUNNER="stage1/ane_runner"
MODEL="${1:-stage1/model/minimal_ane.mlpackage}"
OUTPUT_DIR="stage1/output"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

mkdir -p "$OUTPUT_DIR"

echo "=== DYLD Library Trace ==="
echo "Runner: $RUNNER"
echo "Model: $MODEL"

# DYLD_PRINT_LIBRARIES prints to stderr
# Our program output goes to stdout
# SIP allows DYLD env vars for self-compiled binaries
DYLD_PRINT_LIBRARIES=1 "./$RUNNER" "$MODEL" \
    1>"$OUTPUT_DIR/program_output_${TIMESTAMP}.txt" \
    2>"$OUTPUT_DIR/dylib_trace_${TIMESTAMP}.txt"

echo "Program output: $OUTPUT_DIR/program_output_${TIMESTAMP}.txt"
echo "DYLD trace: $OUTPUT_DIR/dylib_trace_${TIMESTAMP}.txt"

# Quick summary
TOTAL=$(wc -l < "$OUTPUT_DIR/dylib_trace_${TIMESTAMP}.txt")
ANE_COUNT=$(grep -ci "ane\|neural" "$OUTPUT_DIR/dylib_trace_${TIMESTAMP}.txt" || true)
echo ""
echo "Total libraries loaded: $TOTAL"
echo "ANE/Neural related: $ANE_COUNT"

# Create a symlink to latest
ln -sf "dylib_trace_${TIMESTAMP}.txt" "$OUTPUT_DIR/dylib_trace_latest.txt"
ln -sf "program_output_${TIMESTAMP}.txt" "$OUTPUT_DIR/program_output_latest.txt"
