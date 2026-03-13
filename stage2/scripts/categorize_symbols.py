#!/usr/bin/env python3
"""Categorize extracted symbols into functional groups."""

import re
import sys
from collections import defaultdict
from pathlib import Path

# Symbol category patterns
CATEGORIES = {
    "Device/Hardware": [
        r"(?i)device",
        r"(?i)hardware",
        r"(?i)iokit",
        r"(?i)ioconnect",
        r"(?i)ioservice",
        r"(?i)iomatch",
        r"(?i)driver",
        r"H1[135]",
        r"(?i)npu",
        r"(?i)chip",
    ],
    "Compiler": [
        r"(?i)compil",
        r"(?i)mlir",
        r"(?i)mil",
        r"(?i)lower",
        r"(?i)transform",
        r"(?i)optimize",
        r"(?i)codegen",
        r"(?i)IR\b",
        r"(?i)graph",
    ],
    "Runtime/Execution": [
        r"(?i)execut",
        r"(?i)infer",
        r"(?i)predict",
        r"(?i)evaluat",
        r"(?i)dispatch",
        r"(?i)submit",
        r"(?i)enqueue",
        r"(?i)run\b",
        r"(?i)schedule",
        r"(?i)request",
    ],
    "Model": [
        r"(?i)model",
        r"(?i)network",
        r"(?i)layer",
        r"(?i)tensor",
        r"(?i)weight",
        r"(?i)operand",
        r"(?i)operation",
        r"(?i)conv",
        r"(?i)matmul",
        r"(?i)pool",
    ],
    "Communication/XPC": [
        r"(?i)xpc",
        r"(?i)connection",
        r"(?i)service",
        r"(?i)client",
        r"(?i)server",
        r"(?i)message",
        r"(?i)proxy",
        r"(?i)endpoint",
    ],
    "Memory/Data": [
        r"(?i)buffer",
        r"(?i)memory",
        r"(?i)alloc",
        r"(?i)mmap",
        r"(?i)shared",
        r"(?i)surface",
        r"(?i)iosurface",
        r"(?i)dma",
        r"(?i)cache",
    ],
}


def categorize_symbol(symbol: str) -> list[str]:
    """Return all categories that match this symbol."""
    matches = []
    for category, patterns in CATEGORIES.items():
        for pattern in patterns:
            if re.search(pattern, symbol):
                matches.append(category)
                break
    return matches if matches else ["Other"]


def load_symbols(filepath: Path) -> list[str]:
    """Load symbols from a file, one per line."""
    if not filepath.exists():
        return []
    with open(filepath) as f:
        return [line.strip() for line in f if line.strip()]


def main():
    output_dir = Path("stage2/output")
    results_dir = Path("stage2/results")
    results_dir.mkdir(parents=True, exist_ok=True)

    if not output_dir.exists():
        print("Error: stage2/output/ not found. Run extraction scripts first.")
        sys.exit(1)

    # Collect all symbols by framework
    framework_symbols: dict[str, list[str]] = {}

    for f in sorted(output_dir.iterdir()):
        if f.name.endswith("_objc_classes.txt"):
            fw = f.name.replace("_objc_classes.txt", "")
            symbols = load_symbols(f)
            framework_symbols.setdefault(fw, []).extend(symbols)
        elif f.name.endswith("_c_functions.txt"):
            fw = f.name.replace("_c_functions.txt", "")
            symbols = load_symbols(f)
            framework_symbols.setdefault(fw, []).extend(symbols)
        elif f.name.endswith("_exports.txt"):
            fw = f.name.replace("_exports.txt", "")
            symbols = load_symbols(f)
            framework_symbols.setdefault(fw, []).extend(symbols)

    if not framework_symbols:
        print("No symbol files found in stage2/output/")
        sys.exit(1)

    # Categorize all symbols
    all_categorized: dict[str, dict[str, list[str]]] = {}  # fw -> category -> symbols
    hardware_candidates: list[str] = []

    with open(results_dir / "symbol_categories.txt", "w") as cat_file:
        for fw, symbols in sorted(framework_symbols.items()):
            cat_file.write(f"\n{'=' * 60}\n")
            cat_file.write(f"Framework: {fw}\n")
            cat_file.write(f"Total symbols: {len(symbols)}\n")
            cat_file.write(f"{'=' * 60}\n")

            fw_categories: dict[str, list[str]] = defaultdict(list)

            for symbol in symbols:
                categories = categorize_symbol(symbol)
                for cat in categories:
                    fw_categories[cat].append(symbol)

            all_categorized[fw] = dict(fw_categories)

            for cat, syms in sorted(fw_categories.items()):
                cat_file.write(f"\n  [{cat}] ({len(syms)} symbols)\n")
                for s in sorted(syms)[:20]:  # Limit output
                    cat_file.write(f"    {s}\n")
                if len(syms) > 20:
                    cat_file.write(f"    ... and {len(syms) - 20} more\n")

            # Collect hardware candidates
            for s in fw_categories.get("Device/Hardware", []):
                hardware_candidates.append(f"{fw}::{s}")
            for s in fw_categories.get("Runtime/Execution", []):
                if re.search(r"(?i)(device|hardware|submit|dispatch)", s):
                    hardware_candidates.append(f"{fw}::{s}")

    # Write hardware candidates
    with open(results_dir / "hardware_candidates.txt", "w") as hc_file:
        hc_file.write("# Hardware Access Candidate Symbols\n")
        hc_file.write("# Format: Framework::SymbolName\n")
        hc_file.write(f"# Total: {len(hardware_candidates)}\n\n")
        for c in sorted(set(hardware_candidates)):
            hc_file.write(f"{c}\n")

    # Summary
    print("\n=== Symbol Categorization Summary ===\n")
    print(
        f"{'Framework':<30} {'Total':>6} {'HW':>4} {'Comp':>4} {'RT':>4} {'Model':>5} {'XPC':>4} {'Mem':>4} {'Other':>5}"
    )
    print("-" * 95)

    for fw, cats in sorted(all_categorized.items()):
        total = sum(len(v) for v in cats.values())
        hw = len(cats.get("Device/Hardware", []))
        comp = len(cats.get("Compiler", []))
        rt = len(cats.get("Runtime/Execution", []))
        model = len(cats.get("Model", []))
        xpc = len(cats.get("Communication/XPC", []))
        mem = len(cats.get("Memory/Data", []))
        other = len(cats.get("Other", []))
        print(
            f"{fw:<30} {total:>6} {hw:>4} {comp:>4} {rt:>4} {model:>5} {xpc:>4} {mem:>4} {other:>5}"
        )

    print(f"\nHardware candidates: {len(set(hardware_candidates))}")
    print(f"Results saved to: {results_dir}/")


if __name__ == "__main__":
    main()
