#!/bin/bash
# run_mps_trace.sh - Capture loaded dylib list during MPS operation execution.
#
# Stage 4 / Experiment 1: Runs MPS operations via mps_ops.py, then uses
# `vmmap` to enumerate all loaded dynamic libraries in the process.
#
# Note: DYLD_PRINT_LIBRARIES=1 is blocked by SIP for pyenv/Homebrew python.
# vmmap works regardless of SIP and captures the same information.
#
# Usage:
#   ./run_mps_trace.sh
#
# Output files (created under stage4/results/):
#   mps_dylib_trace_<ts>.txt      - All loaded library paths from vmmap
#   mps_program_output_<ts>.txt   - stdout from mps_ops.py

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve paths.
# Script lives at: <repo>/stage4/experiments/exp1_dylib_trace/run_mps_trace.sh
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

MPS_SCRIPT="$SCRIPT_DIR/mps_ops.py"
RESULTS_DIR="$REPO_ROOT/stage4/results"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

mkdir -p "$RESULTS_DIR"

# ---------------------------------------------------------------------------
# Pre-flight checks.
# ---------------------------------------------------------------------------
echo "=== MPS dylib Trace - Stage 4 Experiment 1 ==="
echo "Repo root  : $REPO_ROOT"
echo "MPS script : $MPS_SCRIPT"
echo "Results    : $RESULTS_DIR"
echo ""

if [ ! -f "$MPS_SCRIPT" ]; then
    echo "ERROR: mps_ops.py not found at $MPS_SCRIPT"
    exit 1
fi

if ! command -v python3 &>/dev/null; then
    echo "ERROR: python3 not found in PATH"
    exit 1
fi

# Quick check: does PyTorch have MPS?
python3 -c "import torch; assert torch.backends.mps.is_available(), 'MPS not available'" 2>/dev/null || {
    echo "ERROR: PyTorch MPS backend not available."
    echo "       Install PyTorch with MPS support: pip install torch"
    exit 1
}

echo "python3    : $(command -v python3)"
echo "python3 at : $(python3 -c 'import sys; print(sys.executable)')"
echo "torch ver  : $(python3 -c 'import torch; print(torch.__version__)')"
echo ""

# ---------------------------------------------------------------------------
# Run MPS ops and capture loaded libraries via vmmap.
#
# Strategy: a small Python wrapper runs mps_ops.py, then calls vmmap on its
# own PID to enumerate all loaded frameworks/dylibs.  This avoids SIP issues
# with DYLD_PRINT_LIBRARIES.
# ---------------------------------------------------------------------------
echo "=== Starting MPS trace (vmmap-based) ==="

TRACE_FILE="$RESULTS_DIR/mps_dylib_trace_${TIMESTAMP}.txt"
OUTPUT_FILE="$RESULTS_DIR/mps_program_output_${TIMESTAMP}.txt"

python3 -c "
import subprocess, sys, os

# Run the MPS ops script and capture its output
result = subprocess.run(
    [sys.executable, '$MPS_SCRIPT'],
    capture_output=True, text=True
)
# Write program output
with open('$OUTPUT_FILE', 'w') as f:
    f.write(result.stdout)
if result.returncode != 0:
    print('ERROR: mps_ops.py failed:', result.stderr, file=sys.stderr)
    sys.exit(1)

# Now capture loaded libraries via vmmap on the MPS ops process
# We need to run ops in-process and then vmmap ourselves
import torch
device = torch.device('mps')
a = torch.randn(512, 512, dtype=torch.float16, device=device)
b = torch.randn(512, 512, dtype=torch.float16, device=device)
c = a @ b
torch.mps.synchronize()

pid = os.getpid()
vmmap = subprocess.run(['vmmap', str(pid)], capture_output=True, text=True)

import re
libs = set()
for line in vmmap.stdout.splitlines():
    matches = re.findall(r'/[^ ]+\.(?:dylib|framework/[^ ]+)', line)
    libs.update(matches)

with open('$TRACE_FILE', 'w') as f:
    for lib in sorted(libs):
        f.write(lib + '\n')

print(f'Captured {len(libs)} unique libraries')
"

echo ""
echo "Program output: $OUTPUT_FILE"
echo "Library trace : $TRACE_FILE"

# ---------------------------------------------------------------------------
# Quick summary.
# ---------------------------------------------------------------------------
TOTAL=$(wc -l < "$TRACE_FILE" | tr -d ' ')
ANE_COUNT=$(grep -ciE "ane|neural|appleneur" "$TRACE_FILE" || true)
METAL_COUNT=$(grep -ciE "metal|mpsgraph|gpu" "$TRACE_FILE" || true)
ML_COUNT=$(grep -ciE "coreml|espresso|mlir|mlcompute" "$TRACE_FILE" || true)

echo ""
echo "=== Quick Summary ==="
echo "Total unique libraries : $TOTAL"
echo "ANE/Neural matches     : $ANE_COUNT"
echo "Metal/GPU matches      : $METAL_COUNT"
echo "CoreML/ML matches      : $ML_COUNT"

if [ "$ANE_COUNT" -gt 0 ]; then
    echo ""
    echo "*** ANE frameworks detected (loaded, not necessarily called) ***"
    grep -iE "ane|neural|appleneur" "$TRACE_FILE"
fi

# Create symlinks to latest
ln -sf "mps_dylib_trace_${TIMESTAMP}.txt" "$RESULTS_DIR/mps_dylib_trace.txt"
ln -sf "mps_program_output_${TIMESTAMP}.txt" "$RESULTS_DIR/mps_program_output.txt"

echo ""
echo "=== Done ==="
echo "Next: Run analyze_mps_libs.sh for detailed comparison with CoreML."
echo "Then: Run exp2 (lldb probe) to determine if ANE symbols are CALLED."
