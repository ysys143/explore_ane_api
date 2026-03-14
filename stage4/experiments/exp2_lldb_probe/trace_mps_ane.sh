#!/bin/bash
# trace_mps_ane.sh - Wrapper to run lldb-based ANE probe during MPS execution.
#
# Stage 4 / Experiment 2: Attaches lldb to a Python process running MPS
# operations and monitors for ANE symbol hits.  This provides definitive
# evidence of whether MPS operations trigger any ANE code paths.
#
# Pattern reused from stage3/experiments/exp1_lldb_trace/trace_ane_calls.sh.
#
# Usage:
#   ./trace_mps_ane.sh
#
# Output files (created under stage4/results/):
#   lldb_mps_ane_raw.txt      - Per-event log (if any ANE hits occur)
#   lldb_mps_ane_summary.txt  - Final verdict with hit counts

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve paths.
# Script lives at: <repo>/stage4/experiments/exp2_lldb_probe/trace_mps_ane.sh
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

PYTHON_SCRIPT="$SCRIPT_DIR/lldb_mps_ane.py"
MPS_OPS="$REPO_ROOT/stage4/experiments/exp1_dylib_trace/mps_ops.py"
RESULTS_DIR="$REPO_ROOT/stage4/results"
RAW_FILE="$RESULTS_DIR/lldb_mps_ane_raw.txt"
SUMMARY_FILE="$RESULTS_DIR/lldb_mps_ane_summary.txt"

# ---------------------------------------------------------------------------
# Pre-flight checks.
# ---------------------------------------------------------------------------
echo "=== MPS ANE Probe - Stage 4 Experiment 2 ==="
echo "Repo root     : $REPO_ROOT"
echo "lldb script   : $PYTHON_SCRIPT"
echo "MPS ops       : $MPS_OPS"
echo "Results dir   : $RESULTS_DIR"
echo ""

if [ ! -f "$PYTHON_SCRIPT" ]; then
    echo "ERROR: lldb_mps_ane.py not found at $PYTHON_SCRIPT"
    exit 1
fi

if [ ! -f "$MPS_OPS" ]; then
    echo "ERROR: mps_ops.py not found at $MPS_OPS"
    exit 1
fi

if ! command -v lldb &>/dev/null; then
    echo "ERROR: lldb not found in PATH. Install Xcode Command Line Tools:"
    echo "       xcode-select --install"
    exit 1
fi

if ! command -v python3 &>/dev/null; then
    echo "ERROR: python3 not found in PATH"
    exit 1
fi

# Resolve real python3 path (pyenv shims aren't valid executables for lldb)
PYTHON3_REAL=$(python3 -c "import sys; print(sys.executable)")

mkdir -p "$RESULTS_DIR"

echo "lldb          : $(command -v lldb)"
echo "lldb ver      : $(lldb --version 2>&1 | head -1)"
echo "python3 shim  : $(command -v python3)"
echo "python3 real  : $PYTHON3_REAL"
echo "torch ver     : $(python3 -c 'import torch; print(torch.__version__)' 2>/dev/null || echo 'N/A')"
echo ""

# ---------------------------------------------------------------------------
# Notes on this experiment.
# ---------------------------------------------------------------------------
echo "This experiment sets breakpoints on ANE core symbols and runs MPS"
echo "operations.  If ANY breakpoint fires, MPS touches ANE (unexpected)."
echo "If ZERO breakpoints fire, MPS is confirmed GPU-only (expected)."
echo ""
echo "Monitored ANE symbols:"
echo "  - ANEServicesDeviceOpen"
echo "  - ANEServicesProgramProcessRequestDirect"
echo "  - _ANEInMemoryModel evaluateWithQoS:..."
echo "  - (and more -- see lldb_mps_ane.py)"
echo ""

# ---------------------------------------------------------------------------
# Run lldb with the MPS operations script.
# ---------------------------------------------------------------------------
echo "=== Starting lldb ==="
lldb \
    -o "command script import $PYTHON_SCRIPT" \
    -o "run" \
    -o "quit" \
    -- "$PYTHON3_REAL" "$MPS_OPS"

LLDB_EXIT=$?

# ---------------------------------------------------------------------------
# Post-run: display results.
# ---------------------------------------------------------------------------
echo ""
echo "=== Post-run Results ==="

if [ -f "$RAW_FILE" ]; then
    RAW_EVENTS=$(grep -c "^=== EVENT" "$RAW_FILE" 2>/dev/null || echo 0)
    echo "[OK] Raw log     : $RAW_FILE"
    echo "     ANE events  : $RAW_EVENTS"
else
    echo "[INFO] Raw log not found (expected if zero ANE hits)"
fi

if [ -f "$SUMMARY_FILE" ]; then
    echo "[OK] Summary     : $SUMMARY_FILE"
    echo ""
    echo "--- Summary content ---"
    cat "$SUMMARY_FILE"
else
    echo "[MISSING] Summary not found: $SUMMARY_FILE"
    echo "          The stop-hook may not have fired."
fi

echo ""
echo "=== Done (lldb exit code: $LLDB_EXIT) ==="
