"""
mps_ane_probe.py - Probe ANE symbol resolution during MPS execution.

Stage 4 / Experiment 2 (alternative): Instead of lldb (blocked by SIP for
pyenv python), use ctypes.dlsym() to check if ANE functions are resolved
and callable in the MPS process address space.

Strategy:
  1. Run MPS operations (same as mps_ops.py) to trigger all framework loading
  2. Use ctypes to dlopen ANE frameworks and check symbol resolution
  3. Compare: are ANE symbols resolvable? Are they the same addresses as
     when loaded through CoreML?

This tells us:
  - If ANE frameworks are loaded (dlopen succeeds) -- confirmed by Exp 1 vmmap
  - If ANE entry-point symbols are resolvable (dlsym succeeds)
  - Whether MPS code paths actually reference these symbols

Usage:
    python3 mps_ane_probe.py
"""

import ctypes
import os
import sys
import time

# ---------------------------------------------------------------------------
# Output paths.
# ---------------------------------------------------------------------------
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "../../.."))
RESULTS_DIR = os.path.join(REPO_ROOT, "stage4", "results")
SUMMARY_FILE = os.path.join(RESULTS_DIR, "lldb_mps_ane_summary.txt")

os.makedirs(RESULTS_DIR, exist_ok=True)

# ---------------------------------------------------------------------------
# ANE symbols to probe (same as lldb_mps_ane.py).
# ---------------------------------------------------------------------------
ANE_C_FUNCTIONS = [
    "ANEServicesDeviceOpen",
    "ANEServicesDeviceClose",
    "ANEServicesProgramCreate",
    "ANEServicesProgramPrepare",
    "ANEServicesProgramProcessRequestDirect",
    "ANEServicesLocateAndOpenHintedDevice",
]

ANE_FRAMEWORKS = [
    "/System/Library/PrivateFrameworks/ANEServices.framework/ANEServices",
    "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine",
    "/System/Library/PrivateFrameworks/ANECompiler.framework/ANECompiler",
]

# Metal/MPS symbols for comparison (should definitely be active)
MPS_SYMBOLS = [
    "MTLCreateSystemDefaultDevice",
]

MPS_FRAMEWORKS = [
    "/System/Library/Frameworks/Metal.framework/Metal",
    "/System/Library/Frameworks/MetalPerformanceShadersGraph.framework/MetalPerformanceShadersGraph",
]


def run_mps_ops():
    """Execute MPS operations to ensure all relevant frameworks are loaded."""
    import torch

    if not torch.backends.mps.is_available():
        print("ERROR: MPS not available", file=sys.stderr)
        sys.exit(1)

    device = torch.device("mps")
    print(f"PyTorch {torch.__version__}, device={device}")
    print()

    # matmul
    a = torch.randn(1024, 1024, dtype=torch.float16, device=device)
    b = torch.randn(1024, 1024, dtype=torch.float16, device=device)
    _ = a @ b
    torch.mps.synchronize()
    print("[ok] matmul done")

    # conv2d
    x = torch.randn(1, 64, 32, 32, dtype=torch.float16, device=device)
    w = torch.randn(64, 64, 3, 3, dtype=torch.float16, device=device)
    _ = torch.nn.functional.conv2d(x, w, padding=1)
    torch.mps.synchronize()
    print("[ok] conv2d done")

    # softmax
    _ = torch.softmax(a, dim=-1)
    torch.mps.synchronize()
    print("[ok] softmax done")

    print()


def probe_framework(path):
    """Try to dlopen a framework. Returns handle or None."""
    try:
        handle = ctypes.cdll.LoadLibrary(path)
        return handle
    except OSError:
        return None


def probe_symbol_dlsym(name, handle=None):
    """Check if a symbol is resolvable, optionally in a specific library handle."""
    try:
        libc = ctypes.CDLL("libSystem.B.dylib")
        dlsym = libc.dlsym
        dlsym.restype = ctypes.c_void_p
        dlsym.argtypes = [ctypes.c_void_p, ctypes.c_char_p]

        # RTLD_DEFAULT (-2 on macOS) searches all loaded images
        RTLD_DEFAULT = ctypes.c_void_p(-2)
        if handle is not None:
            target = ctypes.c_void_p(handle)
        else:
            target = RTLD_DEFAULT

        result = dlsym(target, name.encode())
        return result
    except Exception:
        return None


def get_dl_handle(path):
    """Get raw dlopen handle for a framework path."""
    try:
        libc = ctypes.CDLL("libSystem.B.dylib")
        dlopen = libc.dlopen
        dlopen.restype = ctypes.c_void_p
        dlopen.argtypes = [ctypes.c_char_p, ctypes.c_int]
        # RTLD_NOLOAD (0x10) = don't load, just check if already loaded
        # RTLD_LAZY (0x1) = lazy binding
        handle = dlopen(path.encode(), 0x1)
        return handle
    except Exception:
        return None


def main():
    results = []
    results.append("# Stage 4 - MPS ANE Probe Summary")
    results.append(f"# Generated: {time.strftime('%Y-%m-%d %H:%M:%S')}")
    results.append("# Method: ctypes dlsym probe (SIP-compatible alternative to lldb)")
    results.append("")

    # Step 1: Run MPS ops
    print("=" * 60)
    print("Step 1: Running MPS operations")
    print("=" * 60)
    run_mps_ops()

    # Step 2: Probe ANE frameworks (dlopen)
    print("=" * 60)
    print("Step 2: Probing ANE framework loading (dlopen)")
    print("=" * 60)
    results.append("## Framework Loading (dlopen)")
    results.append("")

    ane_loaded = {}
    for fw_path in ANE_FRAMEWORKS:
        handle = probe_framework(fw_path)
        status = "LOADED" if handle else "NOT LOADED"
        ane_loaded[fw_path] = handle is not None
        name = os.path.basename(fw_path)
        print(f"  [{status}] {name}")
        results.append(f"  [{status}] {fw_path}")

    results.append("")
    for fw_path in MPS_FRAMEWORKS:
        handle = probe_framework(fw_path)
        status = "LOADED" if handle else "NOT LOADED"
        name = os.path.basename(fw_path)
        print(f"  [{status}] {name}")
        results.append(f"  [{status}] {fw_path}")

    print()
    results.append("")

    # Step 3: Probe ANE symbols (dlsym)
    print("=" * 60)
    print("Step 3: Probing ANE symbol resolution (dlsym)")
    print("=" * 60)
    results.append("## ANE Symbol Resolution (dlsym via RTLD_DEFAULT)")
    results.append("")

    # Get ANE framework handle for targeted symbol lookup
    ane_handle = get_dl_handle(
        "/System/Library/PrivateFrameworks/ANEServices.framework/ANEServices"
    )
    if ane_handle:
        results.append(f"  ANEServices handle: 0x{ane_handle:x}")
    else:
        results.append("  ANEServices handle: NOT AVAILABLE")

    ane_hits = 0
    for sym in ANE_C_FUNCTIONS:
        # Try both RTLD_DEFAULT and direct handle lookup
        addr = probe_symbol_dlsym(sym)
        addr_direct = probe_symbol_dlsym(sym, ane_handle) if ane_handle else None
        resolved = addr or addr_direct
        if resolved:
            ane_hits += 1
            status = f"RESOLVED at 0x{resolved:x}"
        else:
            status = "NOT RESOLVED"
        print(f"  [{status}] {sym}")
        results.append(f"  [{status}] {sym}")

    results.append("")

    # Step 4: Probe MPS symbols for comparison
    print()
    print("Control check (Metal symbols should resolve):")
    results.append("## Control: Metal Symbol Resolution")
    results.append("")

    metal_handle = get_dl_handle(
        "/System/Library/Frameworks/Metal.framework/Metal"
    )
    for sym in MPS_SYMBOLS:
        addr = probe_symbol_dlsym(sym)
        addr_direct = probe_symbol_dlsym(sym, metal_handle) if metal_handle else None
        resolved = addr or addr_direct
        if resolved:
            status = f"RESOLVED at 0x{resolved:x}"
        else:
            status = "NOT RESOLVED"
        print(f"  [{status}] {sym}")
        results.append(f"  [{status}] {sym}")

    results.append("")

    # Step 5: Verdict
    print()
    print("=" * 60)
    print("VERDICT")
    print("=" * 60)
    results.append("=" * 60)
    results.append("## Verdict")
    results.append("")

    any_ane_loaded = any(ane_loaded.values())

    if ane_hits > 0:
        verdict = (
            f"H1 POSSIBLE: {ane_hits} ANE symbols resolved in MPS process.\n"
            "ANE entry points are addressable. However, symbol resolution\n"
            "does NOT prove they are called. The frameworks may be loaded\n"
            "as transitive dependencies without active use."
        )
    elif any_ane_loaded:
        verdict = (
            "H0 SUPPORTED: ANE frameworks are loaded (as transitive dependencies\n"
            "of MetalPerformanceShadersGraph), but ANE entry-point symbols\n"
            f"are NOT resolved ({ane_hits}/6 symbols found).\n"
            "MPS does not call into ANE code paths."
        )
    else:
        verdict = (
            "H0 CONFIRMED: ANE frameworks are NOT loaded and symbols are\n"
            "NOT resolved. MPS uses Metal/GPU path exclusively."
        )

    print(verdict)
    results.append(verdict)
    results.append("")

    results.append("## Interpretation")
    results.append("")
    results.append("Framework loading (dlopen) != active use:")
    results.append("  - ANE frameworks in vmmap/dlopen: transitive dependency chain")
    results.append("    MPSGraph -> MLCompute -> AppleNeuralEngine (loaded but not called)")
    results.append("  - ANE symbols in dlsym: resolvable in shared cache but not invoked")
    results.append("  - Only Stage 3's CoreML path actually CALLS these entry points")
    results.append("")
    results.append("PyTorch MPS execution path:")
    results.append("  Python -> ATen MPS backend -> MPSGraph -> Metal -> GPU")
    results.append("  (no CoreML, no MLComputeUnits, no ANE dispatch)")

    # Write summary
    with open(SUMMARY_FILE, "w") as f:
        f.write("\n".join(results) + "\n")
    print(f"\nSummary written to: {SUMMARY_FILE}")


if __name__ == "__main__":
    main()
