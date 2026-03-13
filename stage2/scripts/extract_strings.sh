#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

OUTPUT_DIR="stage2/output"
mkdir -p "$OUTPUT_DIR"

# XPC binaries to extract strings from
BINARIES=(
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/XPCServices/ANECompilerService.xpc/Contents/MacOS/ANECompilerService"
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/XPCServices/ANEStorageMaintainer.xpc/Contents/MacOS/ANEStorageMaintainer"
)

echo "=== Extracting strings from binaries ==="

for bin_path in "${BINARIES[@]}"; do
    bin_name=$(basename "$bin_path")
    echo ""
    echo "--- $bin_name ---"

    if [ ! -f "$bin_path" ]; then
        echo "  SKIP: Not found"
        continue
    fi

    # Full strings dump
    strings "$bin_path" > "$OUTPUT_DIR/${bin_name}_strings_all.txt" 2>/dev/null || true

    # Filter: ANE keywords
    grep -iE 'ane|neural|npu|h1[135]' "$OUTPUT_DIR/${bin_name}_strings_all.txt" \
        > "$OUTPUT_DIR/${bin_name}_strings_ane.txt" 2>/dev/null || true

    # Filter: IOKit / device keywords
    grep -iE 'iokit|IOService|IOConnect|IORegistry|device|driver' "$OUTPUT_DIR/${bin_name}_strings_all.txt" \
        > "$OUTPUT_DIR/${bin_name}_strings_iokit.txt" 2>/dev/null || true

    # Filter: Configuration keys (kANEF prefix, etc.)
    grep -E '^k[A-Z]|^ANE[A-Z]|Key$|Config' "$OUTPUT_DIR/${bin_name}_strings_all.txt" \
        > "$OUTPUT_DIR/${bin_name}_strings_config.txt" 2>/dev/null || true

    # Filter: Error messages
    grep -iE 'error|fail|invalid|cannot|unable' "$OUTPUT_DIR/${bin_name}_strings_all.txt" \
        > "$OUTPUT_DIR/${bin_name}_strings_errors.txt" 2>/dev/null || true

    total=$(wc -l < "$OUTPUT_DIR/${bin_name}_strings_all.txt" 2>/dev/null || echo "0")
    ane=$(wc -l < "$OUTPUT_DIR/${bin_name}_strings_ane.txt" 2>/dev/null || echo "0")
    iokit=$(wc -l < "$OUTPUT_DIR/${bin_name}_strings_iokit.txt" 2>/dev/null || echo "0")
    config=$(wc -l < "$OUTPUT_DIR/${bin_name}_strings_config.txt" 2>/dev/null || echo "0")
    echo "  Total: $total, ANE: $ane, IOKit: $iokit, Config: $config"
done

# Also try to find metallib files related to ANE
echo ""
echo "=== Searching for ANE metallib files ==="
find /System/Library/PrivateFrameworks/AppleNeuralEngine.framework -name "*.metallib" 2>/dev/null | while read -r metallib; do
    echo "Found: $metallib"
    ml_name=$(basename "$metallib")
    strings "$metallib" > "$OUTPUT_DIR/${ml_name}_strings.txt" 2>/dev/null || true
    echo "  Strings: $(wc -l < "$OUTPUT_DIR/${ml_name}_strings.txt")"
done

echo ""
echo "=== String extraction complete ==="
