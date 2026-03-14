"""
mps_ops.py - Execute representative MPS operations for dylib tracing.

Stage 4 / Experiment 1: Run typical GPU-accelerated PyTorch operations via
the MPS backend to capture which dynamic libraries are loaded.  The goal is
to determine whether any ANE-related frameworks (AppleNeuralEngine,
ANEServices, ANECompiler) appear in the process address space.

Operations chosen:
  - matmul   (ANE's strongest op -- if ANE were used anywhere, here)
  - conv2d   (another ANE-friendly workload)
  - softmax  (attention-pattern building block)
  - layer_norm (common in transformers)

Usage:
    python3 mps_ops.py            # normal run
    DYLD_PRINT_LIBRARIES=1 python3 mps_ops.py 2> trace.txt  # with dylib trace
"""

import torch
import sys

def check_mps():
    """Verify MPS availability and print device info."""
    if not torch.backends.mps.is_available():
        print("ERROR: MPS not available on this system.", file=sys.stderr)
        sys.exit(1)
    if not torch.backends.mps.is_built():
        print("ERROR: PyTorch was not built with MPS support.", file=sys.stderr)
        sys.exit(1)
    print(f"PyTorch version: {torch.__version__}")
    print(f"MPS available: {torch.backends.mps.is_available()}")
    print(f"MPS built: {torch.backends.mps.is_built()}")
    print()


def run_matmul(device):
    """matmul -- ANE's strongest operation if it were involved."""
    print("[op] matmul 1024x1024 fp16 ...", end=" ")
    a = torch.randn(1024, 1024, dtype=torch.float16, device=device)
    b = torch.randn(1024, 1024, dtype=torch.float16, device=device)
    c = a @ b
    torch.mps.synchronize()
    print(f"done  (output shape: {c.shape})")


def run_conv2d(device):
    """conv2d -- another ANE-friendly workload."""
    print("[op] conv2d 1x64x32x32 fp16 ...", end=" ")
    x = torch.randn(1, 64, 32, 32, dtype=torch.float16, device=device)
    w = torch.randn(64, 64, 3, 3, dtype=torch.float16, device=device)
    y = torch.nn.functional.conv2d(x, w, padding=1)
    torch.mps.synchronize()
    print(f"done  (output shape: {y.shape})")


def run_softmax(device):
    """softmax -- attention pattern building block."""
    print("[op] softmax 1024x1024 fp16 ...", end=" ")
    a = torch.randn(1024, 1024, dtype=torch.float16, device=device)
    z = torch.softmax(a, dim=-1)
    torch.mps.synchronize()
    print(f"done  (output shape: {z.shape})")


def run_layer_norm(device):
    """layer_norm -- common in transformer architectures."""
    print("[op] layer_norm 32x128x512 fp32 ...", end=" ")
    x = torch.randn(32, 128, 512, dtype=torch.float32, device=device)
    ln = torch.nn.LayerNorm(512).to(device)
    y = ln(x)
    torch.mps.synchronize()
    print(f"done  (output shape: {y.shape})")


def main():
    check_mps()

    device = torch.device("mps")
    print(f"Device: {device}")
    print("=" * 50)

    run_matmul(device)
    run_conv2d(device)
    run_softmax(device)
    run_layer_norm(device)

    print("=" * 50)
    print("All MPS ops completed successfully.")


if __name__ == "__main__":
    main()
