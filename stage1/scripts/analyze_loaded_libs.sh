#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

INPUT="${1:-stage1/output/dylib_trace_latest.txt}"
RESULTS_DIR="stage1/results"
mkdir -p "$RESULTS_DIR"

if [ ! -f "$INPUT" ]; then
    echo "Error: No dylib trace found at $INPUT"
    echo "Run run_with_dylib_trace.sh first."
    exit 1
fi

echo "=== Analyzing loaded libraries ==="
echo "Input: $INPUT"

# Extract just the library paths (dyld prints "dyld[pid]: <dlopen|loading> path")
grep -oE '/[^ ]+\.(dylib|framework/[^ ]+)' "$INPUT" | sort -u > "$RESULTS_DIR/all_libs.txt"

# Category: ANE related
grep -iE 'ane|neural|appleneur' "$RESULTS_DIR/all_libs.txt" > "$RESULTS_DIR/ane_libs.txt" 2>/dev/null || true

# Category: ML related (CoreML, Espresso, MIL, etc.)
grep -iE 'coreml|espresso|mil|mlir|odie|bnns|mlcompute' "$RESULTS_DIR/all_libs.txt" > "$RESULTS_DIR/ml_libs.txt" 2>/dev/null || true

# Category: Hardware/IO (IOKit, Metal, etc.)
grep -iE 'iokit|ioaccel|metal|gpu|accelerat' "$RESULTS_DIR/all_libs.txt" > "$RESULTS_DIR/hw_io_libs.txt" 2>/dev/null || true

# Category: XPC / IPC
grep -iE 'xpc|libdispatch|mach' "$RESULTS_DIR/all_libs.txt" > "$RESULTS_DIR/ipc_libs.txt" 2>/dev/null || true

# Combine ANE candidates (ANE + ML + HW that might touch ANE)
cat "$RESULTS_DIR/ane_libs.txt" "$RESULTS_DIR/ml_libs.txt" "$RESULTS_DIR/hw_io_libs.txt" 2>/dev/null | sort -u > "$RESULTS_DIR/ane_candidates.txt"

echo ""
echo "=== Results ==="
echo "Total unique libraries: $(wc -l < "$RESULTS_DIR/all_libs.txt")"
echo "ANE related: $(wc -l < "$RESULTS_DIR/ane_libs.txt")"
echo "ML related: $(wc -l < "$RESULTS_DIR/ml_libs.txt")"
echo "HW/IO related: $(wc -l < "$RESULTS_DIR/hw_io_libs.txt")"
echo "IPC related: $(wc -l < "$RESULTS_DIR/ipc_libs.txt")"
echo "ANE candidates (combined): $(wc -l < "$RESULTS_DIR/ane_candidates.txt")"
echo ""
echo "=== ANE Candidate Frameworks ==="
cat "$RESULTS_DIR/ane_candidates.txt"
echo ""
echo "Results saved to $RESULTS_DIR/"
