#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

LOG_FILE="logs/stage2_extraction_$(date +%Y%m%d_%H%M%S).log"
mkdir -p logs

echo "=== Stage 2: Symbol Extraction Pipeline ===" | tee "$LOG_FILE"
echo "Started: $(date)" | tee -a "$LOG_FILE"
echo "" | tee -a "$LOG_FILE"

run_step() {
    local step_num="$1"
    local step_name="$2"
    local script="$3"

    echo "--- Step $step_num: $step_name ---" | tee -a "$LOG_FILE"
    echo "Script: $script" | tee -a "$LOG_FILE"

    if bash "$script" 2>&1 | tee -a "$LOG_FILE"; then
        echo "Step $step_num: SUCCESS" | tee -a "$LOG_FILE"
    else
        echo "Step $step_num: FAILED (continuing)" | tee -a "$LOG_FILE"
    fi
    echo "" | tee -a "$LOG_FILE"
}

# Step 2.1: Extract dyld shared cache exports
run_step "2.1" "dyld exports extraction" "stage2/scripts/extract_dyld_exports.sh"

# Step 2.2: Analyze XPC binaries
run_step "2.2" "XPC binary analysis" "stage2/scripts/extract_otool_info.sh"

# Step 2.3: Extract strings
run_step "2.3" "String table extraction" "stage2/scripts/extract_strings.sh"

# Step 2.4: class-dump
run_step "2.4" "class-dump" "stage2/scripts/classdump_xpc.sh"

# Step 2.5: Build and run runtime dump (if needed)
echo "--- Step 2.5: Runtime dump ---" | tee -a "$LOG_FILE"
echo "Building runtime_dump..." | tee -a "$LOG_FILE"
if clang -fobjc-arc -framework Foundation \
    -isysroot "$(xcrun --show-sdk-path)" -lobjc \
    stage2/scripts/runtime_dump.m -o stage2/runtime_dump 2>&1 | tee -a "$LOG_FILE"; then
    echo "Running runtime_dump..." | tee -a "$LOG_FILE"
    ./stage2/runtime_dump > stage2/output/runtime_dump_output.txt 2>&1 | tee -a "$LOG_FILE" || true
    echo "Step 2.5: SUCCESS" | tee -a "$LOG_FILE"
else
    echo "Step 2.5: BUILD FAILED" | tee -a "$LOG_FILE"
fi
echo "" | tee -a "$LOG_FILE"

# Step 2.6: Categorize symbols
echo "--- Step 2.6: Symbol categorization ---" | tee -a "$LOG_FILE"
python3 stage2/scripts/categorize_symbols.py 2>&1 | tee -a "$LOG_FILE" || true
echo "" | tee -a "$LOG_FILE"

echo "=== Stage 2 Complete ===" | tee -a "$LOG_FILE"
echo "Finished: $(date)" | tee -a "$LOG_FILE"
echo "Log: $LOG_FILE"
