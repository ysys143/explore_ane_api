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

echo "=== dtruss System Call Trace ==="
echo "NOTE: Requires sudo. XPC service processes are traced separately."
echo "Runner: $RUNNER"
echo "Model: $MODEL"

# -f follows child processes
# Capture dtruss output (stderr) and program output (stdout)
sudo dtruss -f "./$RUNNER" "$MODEL" \
    1>"$OUTPUT_DIR/dtruss_program_${TIMESTAMP}.txt" \
    2>"$OUTPUT_DIR/dtruss_trace_${TIMESTAMP}.txt"

echo "Program output: $OUTPUT_DIR/dtruss_program_${TIMESTAMP}.txt"
echo "dtruss trace: $OUTPUT_DIR/dtruss_trace_${TIMESTAMP}.txt"

# Filter interesting syscalls
echo ""
echo "=== Interesting syscalls ==="
echo "open/open_nocancel calls:"
grep -c "open" "$OUTPUT_DIR/dtruss_trace_${TIMESTAMP}.txt" || echo "0"
echo "ioctl calls:"
grep -c "ioctl" "$OUTPUT_DIR/dtruss_trace_${TIMESTAMP}.txt" || echo "0"
echo "mmap calls:"
grep -c "mmap" "$OUTPUT_DIR/dtruss_trace_${TIMESTAMP}.txt" || echo "0"

ln -sf "dtruss_trace_${TIMESTAMP}.txt" "$OUTPUT_DIR/dtruss_trace_latest.txt"
