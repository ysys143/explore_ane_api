#!/bin/bash
# trace_ane_calls.sh - Wrapper to run lldb-based ANE call tracing.
#
# Stage 3 / Experiment 1: Dynamically traces ANEServices C functions and
# ObjC methods by loading lldb_breakpoints.py into an lldb session and
# running stage1/ane_runner against the minimal ANE model.
#
# Usage:
#   ./trace_ane_calls.sh [model_path]
#
# Arguments:
#   model_path  Optional path to the .mlpackage to run. Defaults to
#               stage1/model/minimal_ane.mlpackage relative to repo root.
#
# Output files (created under stage3/):
#   stage3/output/call_trace_raw.txt   - Per-event log with registers + backtrace
#   stage3/results/call_trace.txt      - Time-ordered call sequence summary

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve paths.  The script lives at:
#   <repo>/stage3/experiments/exp1_lldb_trace/trace_ane_calls.sh
# so REPO_ROOT is three levels up.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

PYTHON_SCRIPT="$SCRIPT_DIR/lldb_breakpoints.py"
RUNNER="$REPO_ROOT/stage1/ane_runner"
DEFAULT_MODEL="$REPO_ROOT/stage1/model/minimal_ane.mlpackage"
MODEL="${1:-$DEFAULT_MODEL}"

OUTPUT_DIR="$REPO_ROOT/stage3/output"
RESULTS_DIR="$REPO_ROOT/stage3/results"
RAW_FILE="$OUTPUT_DIR/call_trace_raw.txt"
SUMMARY_FILE="$RESULTS_DIR/call_trace.txt"

# ---------------------------------------------------------------------------
# Pre-flight checks.
# ---------------------------------------------------------------------------
echo "=== ANE Call Trace - Stage 3 Experiment 1 ==="
echo "Repo root  : $REPO_ROOT"
echo "Runner     : $RUNNER"
echo "Model      : $MODEL"
echo "Script     : $PYTHON_SCRIPT"
echo ""

if [ ! -f "$RUNNER" ]; then
    echo "ERROR: ane_runner not found at $RUNNER"
    echo "       Build it first: cd stage1 && ./scripts/build.sh"
    exit 1
fi

if [ ! -d "$MODEL" ] && [ ! -f "$MODEL" ]; then
    echo "ERROR: Model not found at $MODEL"
    exit 1
fi

if [ ! -f "$PYTHON_SCRIPT" ]; then
    echo "ERROR: lldb_breakpoints.py not found at $PYTHON_SCRIPT"
    exit 1
fi

# Ensure output directories exist (the Python script also does this, but
# creating them here gives cleaner error messages if permissions are wrong).
mkdir -p "$OUTPUT_DIR" "$RESULTS_DIR"

# ---------------------------------------------------------------------------
# Check that lldb is available.
# ---------------------------------------------------------------------------
if ! command -v lldb &>/dev/null; then
    echo "ERROR: lldb not found in PATH. Install Xcode Command Line Tools:"
    echo "       xcode-select --install"
    exit 1
fi

echo "lldb       : $(command -v lldb)"
echo "lldb ver   : $(lldb --version 2>&1 | head -1)"
echo ""

# ---------------------------------------------------------------------------
# Note on SIP / codesigning.
# On Apple Silicon Macs, attaching lldb to a process that calls into
# AppleNeuralEngine.framework may require SIP to be partially disabled or the
# binary to have the com.apple.security.cs.debuggable entitlement.
# If breakpoints show 0 locations, re-sign ane_runner:
#   codesign -s - --entitlements stage1/ane_runner.entitlements \
#             -f stage1/ane_runner
# ---------------------------------------------------------------------------
echo "NOTE: Some ANE symbols live in the dyld shared cache. If breakpoints"
echo "      show 0 locations, the symbol resolved correctly but the framework"
echo "      may not be loaded until the process starts.  The script handles"
echo "      this by setting breakpoints before 'run'; lldb resolves them on"
echo "      first library load."
echo ""

# ---------------------------------------------------------------------------
# Run lldb.
#
# -o flags are executed in order:
#   1. Import the Python tracing script (sets breakpoints + exit hook).
#   2. Run the process with the model path as argument.
#   3. After the process exits, quit lldb.
# ---------------------------------------------------------------------------
echo "=== Starting lldb ==="
lldb \
    -o "command script import $PYTHON_SCRIPT" \
    -o "run" \
    -o "quit" \
    -- "$RUNNER" "$MODEL"

LLDB_EXIT=$?

# ---------------------------------------------------------------------------
# Post-run: check whether output files were generated.
# ---------------------------------------------------------------------------
echo ""
echo "=== Post-run check ==="

if [ -f "$RAW_FILE" ]; then
    RAW_LINES=$(wc -l < "$RAW_FILE" | tr -d ' ')
    RAW_EVENTS=$(grep -c "^=== EVENT" "$RAW_FILE" 2>/dev/null || echo 0)
    echo "[OK] Raw log     : $RAW_FILE"
    echo "     Lines: $RAW_LINES  |  Events captured: $RAW_EVENTS"
else
    echo "[MISSING] Raw log not found: $RAW_FILE"
    echo "          The Python script may have failed during setup."
fi

if [ -f "$SUMMARY_FILE" ]; then
    SUMMARY_EVENTS=$(grep -c "^\s*[0-9]" "$SUMMARY_FILE" 2>/dev/null || echo 0)
    echo "[OK] Summary     : $SUMMARY_FILE"
    echo "     Calls in sequence: $SUMMARY_EVENTS"
    echo ""
    echo "--- Call sequence preview (first 20 lines) ---"
    head -30 "$SUMMARY_FILE" || true
else
    echo "[MISSING] Summary not found: $SUMMARY_FILE"
    echo "          Process may have exited before the stop-hook fired."
    echo "          Check raw log for partial data."
fi

echo ""
echo "=== Done (lldb exit code: $LLDB_EXIT) ==="
