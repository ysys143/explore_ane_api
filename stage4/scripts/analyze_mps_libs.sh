#!/bin/bash
# analyze_mps_libs.sh - Categorize dylibs loaded during MPS execution.
#
# Stage 4: Reuses the pattern from stage1/scripts/analyze_loaded_libs.sh
# to categorize libraries loaded during PyTorch MPS execution and compare
# against the CoreML ANE trace from Stage 1.
#
# Usage:
#   ./analyze_mps_libs.sh [dylib_trace_file]
#
# Default input: stage4/results/mps_dylib_trace.txt
# Comparison:    stage1/output/dylib_trace_latest.txt

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

INPUT="${1:-$REPO_ROOT/stage4/results/mps_dylib_trace.txt}"
RESULTS_DIR="$REPO_ROOT/stage4/results"
STAGE1_TRACE="$REPO_ROOT/stage1/output/dylib_trace_latest.txt"

mkdir -p "$RESULTS_DIR"

if [ ! -f "$INPUT" ]; then
    echo "Error: No dylib trace found at $INPUT"
    echo "Run run_mps_trace.sh first."
    exit 1
fi

echo "=== Analyzing MPS loaded libraries ==="
echo "Input: $INPUT"
echo ""

# ---------------------------------------------------------------------------
# Extract unique library paths from dyld trace output.
# ---------------------------------------------------------------------------
grep -oE '/[^ ]+\.(dylib|framework/[^ ]+)' "$INPUT" | sort -u > "$RESULTS_DIR/mps_all_libs.txt"

# ---------------------------------------------------------------------------
# Category: ANE related
# ---------------------------------------------------------------------------
grep -iE 'ane|neural|appleneur' "$RESULTS_DIR/mps_all_libs.txt" \
    > "$RESULTS_DIR/mps_ane_libs.txt" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Category: ML related (CoreML, Espresso, MIL, etc.)
# ---------------------------------------------------------------------------
grep -iE 'coreml|espresso|mil|mlir|odie|bnns|mlcompute' "$RESULTS_DIR/mps_all_libs.txt" \
    > "$RESULTS_DIR/mps_ml_libs.txt" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Category: Metal / GPU related
# ---------------------------------------------------------------------------
grep -iE 'metal|mpsgraph|gpu|ioaccel' "$RESULTS_DIR/mps_all_libs.txt" \
    > "$RESULTS_DIR/mps_gpu_libs.txt" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Category: Hardware/IO (IOKit, Accelerate, etc.)
# ---------------------------------------------------------------------------
grep -iE 'iokit|accelerat' "$RESULTS_DIR/mps_all_libs.txt" \
    > "$RESULTS_DIR/mps_hw_io_libs.txt" 2>/dev/null || true

# ---------------------------------------------------------------------------
# ANE candidates = ANE + ML + GPU frameworks
# ---------------------------------------------------------------------------
cat "$RESULTS_DIR/mps_ane_libs.txt" \
    "$RESULTS_DIR/mps_ml_libs.txt" \
    "$RESULTS_DIR/mps_gpu_libs.txt" 2>/dev/null \
    | sort -u > "$RESULTS_DIR/mps_ane_candidates.txt"

# ---------------------------------------------------------------------------
# Print MPS analysis summary.
# ---------------------------------------------------------------------------
echo "=== MPS Library Analysis Results ==="
echo "Total unique libraries  : $(wc -l < "$RESULTS_DIR/mps_all_libs.txt" | tr -d ' ')"
echo "ANE related             : $(wc -l < "$RESULTS_DIR/mps_ane_libs.txt" | tr -d ' ')"
echo "ML related (CoreML etc) : $(wc -l < "$RESULTS_DIR/mps_ml_libs.txt" | tr -d ' ')"
echo "Metal/GPU related       : $(wc -l < "$RESULTS_DIR/mps_gpu_libs.txt" | tr -d ' ')"
echo "HW/IO related           : $(wc -l < "$RESULTS_DIR/mps_hw_io_libs.txt" | tr -d ' ')"
echo "ANE candidates (merged) : $(wc -l < "$RESULTS_DIR/mps_ane_candidates.txt" | tr -d ' ')"
echo ""

echo "=== ANE-specific Frameworks (MPS) ==="
if [ -s "$RESULTS_DIR/mps_ane_libs.txt" ]; then
    cat "$RESULTS_DIR/mps_ane_libs.txt"
    echo ""
    echo "*** WARNING: ANE frameworks detected in MPS execution! ***"
else
    echo "(none found)"
    echo ""
    echo ">>> RESULT: No ANE frameworks loaded during MPS execution."
fi
echo ""

echo "=== Metal/GPU Frameworks (MPS) ==="
cat "$RESULTS_DIR/mps_gpu_libs.txt" 2>/dev/null || echo "(none)"
echo ""

# ---------------------------------------------------------------------------
# Comparison with Stage 1 CoreML trace (if available).
# ---------------------------------------------------------------------------
if [ -f "$STAGE1_TRACE" ]; then
    echo "==========================================="
    echo "=== Comparison: MPS vs CoreML (Stage 1) ==="
    echo "==========================================="

    # Extract Stage 1 libs
    STAGE1_LIBS=$(mktemp)
    grep -oE '/[^ ]+\.(dylib|framework/[^ ]+)' "$STAGE1_TRACE" | sort -u > "$STAGE1_LIBS"
    STAGE1_ANE=$(grep -iE 'ane|neural|appleneur' "$STAGE1_LIBS" 2>/dev/null || true)

    echo ""
    echo "CoreML (Stage 1) ANE frameworks:"
    if [ -n "$STAGE1_ANE" ]; then
        echo "$STAGE1_ANE"
    else
        echo "  (none)"
    fi
    echo ""
    echo "MPS (Stage 4) ANE frameworks:"
    if [ -s "$RESULTS_DIR/mps_ane_libs.txt" ]; then
        cat "$RESULTS_DIR/mps_ane_libs.txt"
    else
        echo "  (none)"
    fi
    echo ""

    # Libraries in CoreML but NOT in MPS
    echo "--- Libraries in CoreML but NOT in MPS ---"
    comm -23 "$STAGE1_LIBS" "$RESULTS_DIR/mps_all_libs.txt" | head -30
    echo ""

    # Libraries in MPS but NOT in CoreML
    echo "--- Libraries in MPS but NOT in CoreML ---"
    comm -13 "$STAGE1_LIBS" "$RESULTS_DIR/mps_all_libs.txt" | head -30
    echo ""

    rm -f "$STAGE1_LIBS"

    # Write comparison to results file
    {
        echo "# MPS vs CoreML ANE Comparison"
        echo "# Generated: $(date '+%Y-%m-%d %H:%M:%S')"
        echo ""
        echo "## CoreML (Stage 1) - ANE Frameworks Loaded"
        if [ -n "$STAGE1_ANE" ]; then
            echo "$STAGE1_ANE"
        else
            echo "(none)"
        fi
        echo ""
        echo "## PyTorch MPS (Stage 4) - ANE Frameworks Loaded"
        if [ -s "$RESULTS_DIR/mps_ane_libs.txt" ]; then
            cat "$RESULTS_DIR/mps_ane_libs.txt"
        else
            echo "(none)"
        fi
        echo ""
        echo "## Conclusion"
        if [ -s "$RESULTS_DIR/mps_ane_libs.txt" ]; then
            echo "UNEXPECTED: ANE frameworks were loaded during MPS execution."
            echo "Further investigation with lldb (Exp 2) is warranted."
        else
            echo "EXPECTED: MPS execution does NOT load ANE frameworks."
            echo "MPS uses Metal/GPU path exclusively (Metal, MPSGraph)."
            echo "ANE access requires CoreML with MLComputeUnitsAll."
        fi
    } > "$RESULTS_DIR/mps_vs_coreml_compare.txt"

    echo "Comparison saved to: $RESULTS_DIR/mps_vs_coreml_compare.txt"
else
    echo "(Stage 1 trace not found at $STAGE1_TRACE -- skipping comparison)"
fi

echo ""
echo "All results saved to $RESULTS_DIR/"
