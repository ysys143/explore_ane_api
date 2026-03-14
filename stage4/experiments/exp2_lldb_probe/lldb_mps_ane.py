"""
lldb_mps_ane.py - Monitor ANE symbol hits during PyTorch MPS execution.

Stage 4 / Experiment 2: Attach lldb to a Python process running MPS operations
and set breakpoints on ANE core symbols.  If any breakpoint fires, MPS is
(unexpectedly) touching the ANE path.  If none fire, we confirm MPS is
GPU-only.

Reuses the non-halting breakpoint pattern from
stage3/experiments/exp1_lldb_trace/lldb_breakpoints.py.

Usage (via wrapper script):
    lldb -o "command script import lldb_mps_ane.py" -o "run" \
         -- python3 ../exp1_dylib_trace/mps_ops.py
"""

import lldb
import os
import time
import threading

# ---------------------------------------------------------------------------
# Output paths.
# Script lives at: <repo>/stage4/experiments/exp2_lldb_probe/
# ---------------------------------------------------------------------------
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.abspath(os.path.join(_SCRIPT_DIR, "../../.."))

_OUTPUT_DIR = os.path.join(_REPO_ROOT, "stage4", "results")
_RAW_FILE = os.path.join(_OUTPUT_DIR, "lldb_mps_ane_raw.txt")
_SUMMARY_FILE = os.path.join(_OUTPUT_DIR, "lldb_mps_ane_summary.txt")

# ---------------------------------------------------------------------------
# Global state.
# ---------------------------------------------------------------------------
_lock = threading.Lock()
_event_counter = 0
_events = []
_raw_fh = None

# ---------------------------------------------------------------------------
# ANE symbols to monitor.
# These are the same core symbols verified in Stage 3.
# If MPS triggers ANE, at least one of these MUST be called.
# ---------------------------------------------------------------------------
ANE_C_FUNCTIONS = [
    "ANEServicesDeviceOpen",
    "ANEServicesDeviceClose",
    "ANEServicesProgramCreate",
    "ANEServicesProgramPrepare",
    "ANEServicesProgramProcessRequestDirect",
    "ANEServicesLocateAndOpenHintedDevice",
]

ANE_OBJC_METHODS = [
    "-[_ANEInMemoryModel compileWithQoS:options:error:]",
    "-[_ANEInMemoryModel loadWithQoS:options:error:]",
    "-[_ANEInMemoryModel evaluateWithQoS:options:request:error:]",
    "-[_ANEClient initWithANEDeviceController:]",
]

ANE_MODULES = [
    "ANEServices",
    "AppleNeuralEngine",
    "ANECompilerService",
]


# ---------------------------------------------------------------------------
# Helpers (same pattern as stage3/lldb_breakpoints.py).
# ---------------------------------------------------------------------------
def _capture_registers(frame):
    regs = {}
    for i in range(8):
        name = "x{}".format(i)
        reg = frame.FindRegister(name)
        if reg and reg.IsValid():
            regs[name] = hex(reg.GetValueAsUnsigned())
        else:
            regs[name] = "N/A"
    return regs


def _capture_backtrace(thread, max_frames=10):
    frames = []
    for i in range(min(thread.GetNumFrames(), max_frames)):
        f = thread.GetFrameAtIndex(i)
        sym = f.GetSymbol()
        sym_name = sym.GetName() if sym and sym.IsValid() else "???"
        addr = f.GetPC()
        frames.append("  #{:2d}  0x{:016x}  {}".format(i, addr, sym_name))
    return frames


def _record_event(event_type, name, regs, backtrace_lines):
    global _event_counter, _events, _raw_fh

    with _lock:
        _event_counter += 1
        seq = _event_counter
        ts = time.monotonic()

        record = {
            "seq": seq,
            "ts": ts,
            "type": event_type,
            "name": name,
            "regs": regs,
            "backtrace": backtrace_lines,
        }
        _events.append(record)

        if _raw_fh:
            _raw_fh.write(
                "=== EVENT #{} ts={:.6f} [{}] {} ===\n".format(
                    seq, ts, event_type, name
                )
            )
            if regs:
                for rname, rval in regs.items():
                    _raw_fh.write("  {} = {}\n".format(rname, rval))
            for line in backtrace_lines:
                _raw_fh.write(line + "\n")
            _raw_fh.write("\n")
            _raw_fh.flush()


def _make_callback(func_name, event_type):
    def callback(frame, bp_loc, extra_args, internal_dict):
        thread = frame.GetThread()
        regs = _capture_registers(frame) if event_type == "C" else {}
        backtrace = _capture_backtrace(thread)
        _record_event(event_type, func_name, regs, backtrace)
        return False  # do not halt
    return callback


def _set_breakpoint(target, name, module_hint=None):
    if module_hint:
        bp = target.BreakpointCreateByName(name, module_hint)
    else:
        bp = target.BreakpointCreateByName(name)

    if not bp or not bp.IsValid():
        for mod in ANE_MODULES:
            bp = target.BreakpointCreateByName(name, mod)
            if bp and bp.IsValid() and bp.GetNumLocations() > 0:
                break

    return bp if (bp and bp.IsValid()) else None


# ---------------------------------------------------------------------------
# Setup.
# ---------------------------------------------------------------------------
def setup_breakpoints(debugger, result):
    global _raw_fh

    os.makedirs(_OUTPUT_DIR, exist_ok=True)

    _raw_fh = open(_RAW_FILE, "w", buffering=1)
    _raw_fh.write("# Stage 4 - MPS ANE probe - raw log\n")
    _raw_fh.write("# Started: {}\n".format(time.strftime("%Y-%m-%d %H:%M:%S")))
    _raw_fh.write("# Purpose: Detect if MPS operations trigger ANE symbols\n\n")

    target = debugger.GetSelectedTarget()
    if not target or not target.IsValid():
        result.SetError("No valid target selected.")
        return

    bp_count = 0

    result.AppendMessage("\n[Stage4] Setting ANE C function breakpoints...")
    for fname in ANE_C_FUNCTIONS:
        bp = _set_breakpoint(target, fname)
        if bp and bp.GetNumLocations() > 0:
            cb_name = "_bp_cb_{}".format(fname)
            cb = _make_callback(fname, "C")
            globals()[cb_name] = cb
            bp.SetScriptCallbackFunction("lldb_mps_ane.{}".format(cb_name))
            result.AppendMessage(
                "  [+] {} ({} locations)".format(fname, bp.GetNumLocations())
            )
            bp_count += 1
        else:
            result.AppendMessage("  [-] {} - NOT FOUND".format(fname))

    result.AppendMessage("\n[Stage4] Setting ANE ObjC method breakpoints...")
    for method in ANE_OBJC_METHODS:
        bp = _set_breakpoint(target, method)
        if bp and bp.GetNumLocations() > 0:
            cb_name = "_bp_cb_objc_{}".format(
                method.replace("[", "")
                .replace("]", "")
                .replace(":", "_")
                .replace(" ", "_")
                .replace("+", "cls_")
                .replace("-", "inst_")
            )
            cb = _make_callback(method, "ObjC")
            globals()[cb_name] = cb
            bp.SetScriptCallbackFunction("lldb_mps_ane.{}".format(cb_name))
            result.AppendMessage(
                "  [+] {} ({} locations)".format(method, bp.GetNumLocations())
            )
            bp_count += 1
        else:
            result.AppendMessage("  [-] {} - NOT FOUND".format(method))

    result.AppendMessage("\n[Stage4] Total active breakpoints: {}".format(bp_count))
    result.AppendMessage("[Stage4] Raw log -> {}\n".format(_RAW_FILE))


# ---------------------------------------------------------------------------
# Exit handler.
# ---------------------------------------------------------------------------
def handle_process_exit(debugger, result):
    global _raw_fh, _events

    if _raw_fh:
        _raw_fh.write("# Trace ended: {}\n".format(time.strftime("%Y-%m-%d %H:%M:%S")))
        _raw_fh.close()
        _raw_fh = None

    with _lock:
        events_snapshot = list(_events)

    os.makedirs(_OUTPUT_DIR, exist_ok=True)
    with open(_SUMMARY_FILE, "w") as fh:
        fh.write("# Stage 4 - MPS ANE Probe Summary\n")
        fh.write("# Generated: {}\n".format(time.strftime("%Y-%m-%d %H:%M:%S")))
        fh.write("# Total ANE symbol hits: {}\n\n".format(len(events_snapshot)))

        if len(events_snapshot) == 0:
            fh.write("## Result: H0 CONFIRMED\n\n")
            fh.write("No ANE symbols were triggered during MPS execution.\n")
            fh.write("PyTorch MPS uses the Metal/GPU path exclusively.\n")
            fh.write("ANE is NOT involved in any MPS operation.\n\n")
            fh.write("## Monitored Symbols (all zero hits)\n\n")
            for fname in ANE_C_FUNCTIONS:
                fh.write("  [0 hits] {}\n".format(fname))
            for method in ANE_OBJC_METHODS:
                fh.write("  [0 hits] {}\n".format(method))
        else:
            fh.write("## Result: H1 DETECTED - ANE symbols were triggered!\n\n")
            fh.write("UNEXPECTED: {} ANE symbol hits during MPS execution.\n\n".format(
                len(events_snapshot)
            ))
            fh.write("## Time-ordered call sequence\n\n")
            for ev in events_snapshot:
                fh.write("{:4d}  [{:>4s}]  {}\n".format(
                    ev["seq"], ev["type"], ev["name"]
                ))

            fh.write("\n## Events with register state\n\n")
            for ev in events_snapshot:
                if ev["type"] != "C":
                    continue
                fh.write("--- #{} {} ---\n".format(ev["seq"], ev["name"]))
                for rname, rval in ev["regs"].items():
                    fh.write("  {} = {}\n".format(rname, rval))
                fh.write("\n")

            fh.write("\n## Full backtraces\n\n")
            for ev in events_snapshot:
                fh.write("--- #{} [{}] {} ---\n".format(
                    ev["seq"], ev["type"], ev["name"]
                ))
                for line in ev["backtrace"]:
                    fh.write(line + "\n")
                fh.write("\n")

    result.AppendMessage(
        "\n[Stage4] Summary written -> {}".format(_SUMMARY_FILE)
    )
    result.AppendMessage(
        "[Stage4] ANE symbol hits: {}\n".format(len(events_snapshot))
    )


# ---------------------------------------------------------------------------
# Stop-hook class.
# ---------------------------------------------------------------------------
class MPSANEExitHook:
    def handle_stop(self, exe_ctx, stream):
        proc = exe_ctx.GetProcess()
        if proc and proc.GetState() == lldb.eStateExited:
            result = lldb.SBCommandReturnObject()
            handle_process_exit(exe_ctx.GetTarget().GetDebugger(), result)
            stream.Print(result.GetOutput())

    def get_short_help(self):
        return "Stage 4: Write MPS ANE probe summary on process exit."


# ---------------------------------------------------------------------------
# Module entry point.
# ---------------------------------------------------------------------------
def __lldb_init_module(debugger, internal_dict):
    result = lldb.SBCommandReturnObject()

    debugger.HandleCommand(
        "target stop-hook add -P lldb_mps_ane.MPSANEExitHook"
    )

    setup_breakpoints(debugger, result)

    output = result.GetOutput()
    if output:
        print(output)
    err = result.GetError()
    if err:
        print("[Stage4] Warnings during setup:\n" + err)

    print("[Stage4] lldb_mps_ane.py loaded. Use 'run' to start MPS ANE probe.")
    print("[Stage4] Raw output  : {}".format(_RAW_FILE))
    print("[Stage4] Summary     : {}".format(_SUMMARY_FILE))
