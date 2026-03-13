"""
lldb_breakpoints.py - Dynamic tracing of ANE API calls via lldb Python API.

Stage 3 / Experiment 1: Intercept ANEServices C functions and ObjC methods at
runtime to record the complete call chain that CoreML uses when driving the
Apple Neural Engine.

Usage (via wrapper script):
    lldb -o "command script import .../lldb_breakpoints.py" -o "run" \
         -- stage1/ane_runner stage1/model/minimal_ane.mlpackage

Entry point: __lldb_init_module() is called automatically by lldb after import.
"""

import lldb
import os
import time
import threading

# ---------------------------------------------------------------------------
# Output paths - resolved relative to this script's location so the script
# works regardless of cwd.
# ---------------------------------------------------------------------------
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.abspath(os.path.join(_SCRIPT_DIR, "..", "..", "..", ".."))

# Adjust repo root: script lives at stage3/experiments/exp1_lldb_trace/
_REPO_ROOT = os.path.abspath(os.path.join(_SCRIPT_DIR, "../../.."))

_OUTPUT_DIR = os.path.join(_REPO_ROOT, "stage3", "output")
_RESULTS_DIR = os.path.join(_REPO_ROOT, "stage3", "results")
_RAW_FILE = os.path.join(_OUTPUT_DIR, "call_trace_raw.txt")
_SUMMARY_FILE = os.path.join(_RESULTS_DIR, "call_trace.txt")

# ---------------------------------------------------------------------------
# Global state - protected by a lock because lldb callbacks may be called from
# multiple threads.
# ---------------------------------------------------------------------------
_lock = threading.Lock()
_event_counter = 0  # monotonic ordering counter
_events = []  # list of dict records, appended per callback hit
_raw_fh = None  # file handle for the raw log

# ---------------------------------------------------------------------------
# ANEServices C functions to intercept.
# These live in the ANEServices private framework / dyld shared cache.
# ---------------------------------------------------------------------------
ANE_C_FUNCTIONS = [
    "ANEServicesDeviceOpen",
    "ANEServicesDeviceClose",
    "ANEServicesProgramCreate",
    "ANEServicesProgramPrepare",
    "ANEServicesProgramInputsReady",
    "ANEServicesProgramProcessRequestDirect",
    "ANEServicesProgramDestroy",
    "ANEServicesLocateAndOpenHintedDevice",
    "ZinComputeProgramMakeInitInfo",
]

# ---------------------------------------------------------------------------
# ObjC methods to intercept.
# These are in the ANEKit / AppleNeuralEngine private frameworks.
# ---------------------------------------------------------------------------
ANE_OBJC_METHODS = [
    "-[_ANEInMemoryModelDescriptor modelWithMILText:weights:optionsPlist:]",
    "-[_ANEInMemoryModel compileWithQoS:options:error:]",
    "-[_ANEInMemoryModel loadWithQoS:options:error:]",
    "-[_ANEInMemoryModel evaluateWithQoS:options:request:error:]",
    "+[_ANEIOSurfaceObject objectWithIOSurface:]",
    "-[_ANEClient initWithANEDeviceController:]",
    "-[_ANEDeviceController configureWithInfo:]",
]

# Shared library name hints - lldb searches these when resolving symbols that
# live in the dyld shared cache rather than in the process image directly.
ANE_MODULES = [
    "ANEServices",
    "AppleNeuralEngine",
    "ANECompilerService",
]


# ---------------------------------------------------------------------------
# Helper: capture ARM64 argument registers x0-x7 from a frame.
# ---------------------------------------------------------------------------
def _capture_registers(frame):
    """Return a dict of x0..x7 register values (as hex strings) from frame."""
    regs = {}
    for i in range(8):
        name = "x{}".format(i)
        reg = frame.FindRegister(name)
        if reg and reg.IsValid():
            regs[name] = hex(reg.GetValueAsUnsigned())
        else:
            regs[name] = "N/A"
    return regs


# ---------------------------------------------------------------------------
# Helper: collect backtrace strings from a thread (up to max_frames frames).
# ---------------------------------------------------------------------------
def _capture_backtrace(thread, max_frames=10):
    """Return a list of strings describing the first max_frames stack frames."""
    frames = []
    for i in range(min(thread.GetNumFrames(), max_frames)):
        f = thread.GetFrameAtIndex(i)
        sym = f.GetSymbol()
        sym_name = sym.GetName() if sym and sym.IsValid() else "???"
        addr = f.GetPC()
        frames.append("  #{:2d}  0x{:016x}  {}".format(i, addr, sym_name))
    return frames


# ---------------------------------------------------------------------------
# Helper: write one event to the raw log file and append to _events list.
# ---------------------------------------------------------------------------
def _record_event(event_type, name, regs, backtrace_lines):
    """Thread-safe record of one breakpoint hit."""
    global _event_counter, _events, _raw_fh

    with _lock:
        _event_counter += 1
        seq = _event_counter
        ts = time.monotonic()

        record = {
            "seq": seq,
            "ts": ts,
            "type": event_type,  # "C" or "ObjC"
            "name": name,
            "regs": regs,
            "backtrace": backtrace_lines,
        }
        _events.append(record)

        # Write immediately so we have partial output if the process crashes.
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


# ---------------------------------------------------------------------------
# Generic breakpoint callback factory.
#
# lldb calls the callback with the signature:
#   callback(frame, bp_location, extra_args, internal_dict) -> bool
#
# Returning False means "do not stop" - let execution continue.
# ---------------------------------------------------------------------------
def _make_callback(func_name, event_type):
    """Return a closure that logs a hit for func_name and resumes execution."""

    def callback(frame, bp_loc, extra_args, internal_dict):
        thread = frame.GetThread()
        regs = _capture_registers(frame) if event_type == "C" else {}
        backtrace = _capture_backtrace(thread)
        _record_event(event_type, func_name, regs, backtrace)
        return False  # do not halt execution

    return callback


# ---------------------------------------------------------------------------
# Set a single breakpoint by symbol name, optionally restricting to a module.
# Returns the SBBreakpoint or None on failure.
# ---------------------------------------------------------------------------
def _set_breakpoint(target, name, module_hint=None):
    """Create a named breakpoint, with optional shared-library hint."""
    if module_hint:
        bp = target.BreakpointCreateByName(name, module_hint)
    else:
        bp = target.BreakpointCreateByName(name)

    if not bp or not bp.IsValid():
        # Fall back: try each known ANE module as hint.
        for mod in ANE_MODULES:
            bp = target.BreakpointCreateByName(name, mod)
            if bp and bp.IsValid() and bp.GetNumLocations() > 0:
                break

    return bp if (bp and bp.IsValid()) else None


# ---------------------------------------------------------------------------
# Main setup function - called by __lldb_init_module.
# ---------------------------------------------------------------------------
def setup_breakpoints(debugger, result):
    """
    Create all breakpoints and attach Python callbacks.
    Called once after the script is imported into an lldb session.
    """
    global _raw_fh

    # Ensure output directories exist.
    os.makedirs(_OUTPUT_DIR, exist_ok=True)
    os.makedirs(_RESULTS_DIR, exist_ok=True)

    # Open the raw log file for writing (unbuffered text mode).
    _raw_fh = open(_RAW_FILE, "w", buffering=1)
    _raw_fh.write("# ANE call trace - raw log\n")
    _raw_fh.write("# Started: {}\n\n".format(time.strftime("%Y-%m-%d %H:%M:%S")))

    target = debugger.GetSelectedTarget()
    if not target or not target.IsValid():
        result.SetError("No valid target selected. Launch the process first.")
        return

    bp_count = 0

    # ------------------------------------------------------------------
    # 1. Breakpoints on ANEServices C functions.
    # ------------------------------------------------------------------
    result.AppendMessage("\n[ANE] Setting C function breakpoints...")
    for fname in ANE_C_FUNCTIONS:
        bp = _set_breakpoint(target, fname)
        if bp and bp.GetNumLocations() > 0:
            # Attach a Python callback by name; lldb resolves it in the script.
            cb_name = "_bp_cb_{}".format(fname)
            # Register the callback in the global namespace so lldb can find it.
            cb = _make_callback(fname, "C")
            globals()[cb_name] = cb
            bp.SetScriptCallbackFunction("lldb_breakpoints.{}".format(cb_name))
            result.AppendMessage(
                "  [+] {} ({} locations)".format(fname, bp.GetNumLocations())
            )
            bp_count += 1
        else:
            result.AppendMessage(
                "  [-] {} - NOT FOUND (symbol may not be loaded yet)".format(fname)
            )

    # ------------------------------------------------------------------
    # 2. Breakpoints on ObjC methods.
    # ------------------------------------------------------------------
    result.AppendMessage("\n[ANE] Setting ObjC method breakpoints...")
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
            bp.SetScriptCallbackFunction("lldb_breakpoints.{}".format(cb_name))
            result.AppendMessage(
                "  [+] {} ({} locations)".format(method, bp.GetNumLocations())
            )
            bp_count += 1
        else:
            result.AppendMessage("  [-] {} - NOT FOUND".format(method))

    result.AppendMessage("\n[ANE] Total active breakpoints: {}\n".format(bp_count))
    result.AppendMessage("[ANE] Raw log -> {}\n".format(_RAW_FILE))


# ---------------------------------------------------------------------------
# Process-exit handler: write the ordered summary when the target finishes.
# ---------------------------------------------------------------------------
def handle_process_exit(debugger, result):
    """
    Called (via a stop-hook or manually) when the process exits.
    Writes the time-ordered call sequence summary.
    """
    global _raw_fh, _events

    # Close the raw log.
    if _raw_fh:
        _raw_fh.write("# Trace ended: {}\n".format(time.strftime("%Y-%m-%d %H:%M:%S")))
        _raw_fh.close()
        _raw_fh = None

    # Write the summary file.
    with _lock:
        events_snapshot = list(_events)

    os.makedirs(_RESULTS_DIR, exist_ok=True)
    with open(_SUMMARY_FILE, "w") as fh:
        fh.write("# ANE Call Trace - Summary\n")
        fh.write("# Generated: {}\n".format(time.strftime("%Y-%m-%d %H:%M:%S")))
        fh.write("# Total events: {}\n\n".format(len(events_snapshot)))

        fh.write("## Time-ordered call sequence\n\n")
        for ev in events_snapshot:
            fh.write("{:4d}  [{:>4s}]  {}\n".format(ev["seq"], ev["type"], ev["name"]))

        fh.write("\n## Events with register state (C functions only)\n\n")
        for ev in events_snapshot:
            if ev["type"] != "C":
                continue
            fh.write("--- #{} {} ---\n".format(ev["seq"], ev["name"]))
            for rname, rval in ev["regs"].items():
                fh.write("  {} = {}\n".format(rname, rval))
            fh.write("\n")

        fh.write("\n## Full backtraces\n\n")
        for ev in events_snapshot:
            fh.write("--- #{} [{}] {} ---\n".format(ev["seq"], ev["type"], ev["name"]))
            for line in ev["backtrace"]:
                fh.write(line + "\n")
            fh.write("\n")

    result.AppendMessage("\n[ANE] Summary written -> {}\n".format(_SUMMARY_FILE))


# ---------------------------------------------------------------------------
# lldb stop-hook command: write summary on every stop (catches normal exit).
# ---------------------------------------------------------------------------
class ANEExitHook:
    """
    lldb target stop-hook class.
    Invoked by lldb each time the process stops (including at exit).
    """

    def handle_stop(self, exe_ctx, stream):
        proc = exe_ctx.GetProcess()
        if proc and proc.GetState() == lldb.eStateExited:
            # Build a fake SBCommandReturnObject so handle_process_exit can log.
            result = lldb.SBCommandReturnObject()
            handle_process_exit(exe_ctx.GetTarget().GetDebugger(), result)
            stream.Print(result.GetOutput())

    def get_short_help(self):
        return "ANE call trace: write summary on process exit."


# ---------------------------------------------------------------------------
# Module entry point - called automatically by lldb after
#   command script import lldb_breakpoints.py
# ---------------------------------------------------------------------------
def __lldb_init_module(debugger, internal_dict):
    """
    Entry point invoked by lldb.  Sets up all breakpoints and registers
    an exit hook so the summary is written when the process terminates.
    """
    result = lldb.SBCommandReturnObject()

    # Register the stop-hook so we can catch process exit automatically.
    debugger.HandleCommand("target stop-hook add -P lldb_breakpoints.ANEExitHook")

    # Set up all breakpoints.
    setup_breakpoints(debugger, result)

    # Print setup messages to the lldb console.
    output = result.GetOutput()
    if output:
        print(output)
    err = result.GetError()
    if err:
        print("[ANE] Warnings during setup:\n" + err)

    print("[ANE] lldb_breakpoints.py loaded. Use 'run' to start tracing.")
    print("[ANE] Raw output  : {}".format(_RAW_FILE))
    print("[ANE] Summary     : {}".format(_SUMMARY_FILE))
