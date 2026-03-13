#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

OUTPUT_DIR="stage2/output"
mkdir -p "$OUTPUT_DIR"

# Check for class-dump
HAS_CLASSDUMP=false
if command -v class-dump &>/dev/null; then
    HAS_CLASSDUMP=true
else
    echo "WARNING: class-dump not installed. Using otool -oV fallback."
fi

BINARIES=(
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/XPCServices/ANECompilerService.xpc/Contents/MacOS/ANECompilerService"
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/XPCServices/ANEStorageMaintainer.xpc/Contents/MacOS/ANEStorageMaintainer"
)

echo "=== Running class-dump on XPC binaries ==="

for bin_path in "${BINARIES[@]}"; do
    bin_name=$(basename "$bin_path")
    echo ""
    echo "--- $bin_name ---"

    if [ ! -f "$bin_path" ]; then
        echo "  SKIP: Not found"
        continue
    fi

    if $HAS_CLASSDUMP; then
        echo "  Running class-dump..."
        if class-dump "$bin_path" > "$OUTPUT_DIR/${bin_name}_classdump.txt" 2>"$OUTPUT_DIR/${bin_name}_classdump_err.txt"; then
            lines=$(wc -l < "$OUTPUT_DIR/${bin_name}_classdump.txt")
            echo "  Success: $lines lines"
            continue
        else
            echo "  FAILED (arm64e pointer auth issue likely)"
            echo "  Error: $(head -3 "$OUTPUT_DIR/${bin_name}_classdump_err.txt")"
        fi
    fi

    # Fallback: otool -oV for ObjC metadata
    echo "  Running otool -oV fallback..."
    otool -oV "$bin_path" > "$OUTPUT_DIR/${bin_name}_otool_objc.txt" 2>/dev/null || true
    lines=$(wc -l < "$OUTPUT_DIR/${bin_name}_otool_objc.txt" 2>/dev/null || echo "0")
    echo "  otool -oV: $lines lines"
done

echo ""
echo "=== class-dump complete ==="
