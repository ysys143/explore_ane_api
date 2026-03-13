#!/bin/bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$(dirname "$PROJECT_DIR")"

OUTPUT_DIR="stage2/output"
mkdir -p "$OUTPUT_DIR"

# XPC service binaries - these are real files, not in shared cache
XPC_BINARIES=(
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/XPCServices/ANECompilerService.xpc/Contents/MacOS/ANECompilerService"
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/XPCServices/ANEStorageMaintainer.xpc/Contents/MacOS/ANEStorageMaintainer"
)

echo "=== Analyzing XPC Service Binaries ==="

for bin_path in "${XPC_BINARIES[@]}"; do
    bin_name=$(basename "$bin_path")
    echo ""
    echo "--- $bin_name ---"

    if [ ! -f "$bin_path" ]; then
        echo "  SKIP: Not found at $bin_path"
        continue
    fi

    echo "  Size: $(ls -lh "$bin_path" | awk '{print $5}')"
    echo "  Type: $(file "$bin_path")"

    # Linked libraries
    echo "  Extracting linked libraries..."
    otool -L "$bin_path" > "$OUTPUT_DIR/${bin_name}_linked_libs.txt" 2>/dev/null || true

    # Load commands
    echo "  Extracting load commands..."
    otool -l "$bin_path" > "$OUTPUT_DIR/${bin_name}_load_commands.txt" 2>/dev/null || true

    # Exported symbols (these are real binaries, nm works)
    echo "  Extracting exported symbols..."
    nm -gU "$bin_path" > "$OUTPUT_DIR/${bin_name}_exports.txt" 2>/dev/null || true

    # Imported symbols (undefined/external)
    echo "  Extracting imported symbols..."
    nm -u "$bin_path" > "$OUTPUT_DIR/${bin_name}_imports.txt" 2>/dev/null || true

    export_count=$(wc -l < "$OUTPUT_DIR/${bin_name}_exports.txt" 2>/dev/null || echo "0")
    import_count=$(wc -l < "$OUTPUT_DIR/${bin_name}_imports.txt" 2>/dev/null || echo "0")
    echo "  Exports: $export_count, Imports: $import_count"
done

echo ""
echo "=== XPC binary analysis complete ==="
