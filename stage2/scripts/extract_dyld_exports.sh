#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

OUTPUT_DIR="stage2/output"
mkdir -p "$OUTPUT_DIR"

# Target frameworks - these are in the dyld shared cache
# nm won't work on them, but dyld_info -exports will
FRAMEWORKS=(
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine"
    "/System/Library/PrivateFrameworks/ANECompiler.framework/ANECompiler"
    "/System/Library/PrivateFrameworks/ANEServices.framework/ANEServices"
    "/System/Library/PrivateFrameworks/Espresso.framework/Espresso"
    "/System/Library/PrivateFrameworks/NeuralNetworks.framework/NeuralNetworks"
    "/System/Library/PrivateFrameworks/MilAneflow.framework/MilAneflow"
    "/System/Library/PrivateFrameworks/CoreMLOdie.framework/CoreMLOdie"
)

echo "=== Extracting dyld shared cache exports ==="

for fw_path in "${FRAMEWORKS[@]}"; do
    fw_name=$(basename "$fw_path")
    echo ""
    echo "--- $fw_name ---"

    if ! dyld_info -exports "$fw_path" > "$OUTPUT_DIR/${fw_name}_exports_raw.txt" 2>/dev/null; then
        echo "  SKIP: Not found or not accessible"
        continue
    fi

    # Extract ObjC classes (symbols starting with _OBJC_CLASS_$_)
    grep '_OBJC_CLASS_\$_' "$OUTPUT_DIR/${fw_name}_exports_raw.txt" \
        | sed 's/.*_OBJC_CLASS_\$_//' \
        | sort -u > "$OUTPUT_DIR/${fw_name}_objc_classes.txt" 2>/dev/null || true

    # Extract C functions (symbols starting with _ but not OBJC metadata)
    grep -v '_OBJC_\|_objc_\|__block_\|_PROTOCOL_\|_IVAR_' "$OUTPUT_DIR/${fw_name}_exports_raw.txt" \
        | grep '^\s*0x' \
        | awk '{print $NF}' \
        | grep '^_[A-Z]' \
        | sort -u > "$OUTPUT_DIR/${fw_name}_c_functions.txt" 2>/dev/null || true

    class_count=$(wc -l < "$OUTPUT_DIR/${fw_name}_objc_classes.txt" 2>/dev/null || echo "0")
    func_count=$(wc -l < "$OUTPUT_DIR/${fw_name}_c_functions.txt" 2>/dev/null || echo "0")
    echo "  Classes: $class_count, C functions: $func_count"
done

echo ""
echo "=== Export extraction complete ==="
echo "Results in: $OUTPUT_DIR/"
