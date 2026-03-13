"""
Generate a minimal CoreML model optimized for ANE execution.

ANE routing requires tensor size >= 64, so we use a 64x64 matmul.
"""

import os
import sys

try:
    import coremltools as ct
    import coremltools.converters.mil as mil
    from coremltools.converters.mil import Builder as mb
    import numpy as np
except ImportError as e:
    print(f"ERROR: Missing dependency: {e}")
    print("Install with: pip install coremltools numpy")
    sys.exit(1)

OUTPUT_PATH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "minimal_ane.mlpackage"
)

INPUT_DIM = 64
WEIGHT_SHAPE = (INPUT_DIM, INPUT_DIM)


def build_model():
    """Build a minimal matmul model using MIL builder."""
    weight_data = np.random.randn(*WEIGHT_SHAPE).astype(np.float16)

    @mb.program(
        input_specs=[
            mb.TensorSpec(shape=(1, INPUT_DIM), dtype=mil.input_types.types.fp16),
        ]
    )
    def prog(x):
        weight = mb.const(val=weight_data, name="weight")
        out = mb.matmul(x=x, y=weight, name="output")
        return out

    return prog


def main():
    print(f"coremltools version: {ct.__version__}")
    print(f"Building MIL program (input: [1, {INPUT_DIM}], weight: {WEIGHT_SHAPE})...")

    try:
        prog = build_model()
        print("MIL program built successfully.")
    except Exception as e:
        print(f"ERROR: Failed to build MIL program: {e}")
        sys.exit(1)

    print("Converting to mlprogram with FLOAT16 precision...")
    try:
        model = ct.convert(
            prog,
            convert_to="mlprogram",
            compute_precision=ct.precision.FLOAT16,
        )
        print("Conversion successful.")
    except Exception as e:
        print(f"ERROR: Conversion failed: {e}")
        sys.exit(1)

    print(f"Saving to: {OUTPUT_PATH}")
    try:
        model.save(OUTPUT_PATH)
        print(f"SUCCESS: Model saved to {OUTPUT_PATH}")
    except Exception as e:
        print(f"ERROR: Failed to save model: {e}")
        sys.exit(1)

    # Verify the package was written
    if os.path.exists(OUTPUT_PATH):
        size_kb = (
            sum(
                os.path.getsize(os.path.join(dp, f))
                for dp, _, filenames in os.walk(OUTPUT_PATH)
                for f in filenames
            )
            // 1024
        )
        print(f"Package size: ~{size_kb} KB")
    else:
        print("WARNING: Output path not found after save.")


if __name__ == "__main__":
    main()
