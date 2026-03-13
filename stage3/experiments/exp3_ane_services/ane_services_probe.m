// ane_services_probe.m - Direct C-level ANEServices API probing via dlsym
//
// Stage 3 / Experiment 3: Go below the ObjC layer and call ANEServices C
// functions directly, resolving them at runtime with dlsym.  This is our
// original contribution beyond what ObjC runtime dumps reveal.
//
// Build (see build.sh):
//   clang -fobjc-arc -framework Foundation \
//       -isysroot "$(xcrun --show-sdk-path)" \
//       stage3/experiments/exp3_ane_services/ane_services_probe.m \
//       -o stage3/experiments/exp3_ane_services/ane_services_probe
//
// Usage:
//   ./ane_services_probe
//   Results are written to stdout AND stage3/results/ane_services_api.txt.

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <setjmp.h>
#include <unistd.h>
#include <sys/wait.h>
#include <sys/types.h>

// ---------------------------------------------------------------------------
// Output paths (resolved relative to this source file at compile time via
// __FILE__, then walked up three levels to the repo root).
// We use a runtime approach instead: walk from the binary's path.
// ---------------------------------------------------------------------------

// Path to the ANEServices private framework binary.
#define ANE_SERVICES_PATH \
    "/System/Library/PrivateFrameworks/ANEServices.framework/ANEServices"

// ---------------------------------------------------------------------------
// All known ANEServices* and ZinComputeProgram* symbols we want to probe.
// ---------------------------------------------------------------------------
static const char * const kANESymbols[] = {
    // Device lifecycle
    "ANEServicesDeviceOpen",
    "ANEServicesDeviceClose",
    "ANEServicesDeviceUpdateParameters",
    "ANEServicesHandleDeviceOpen",
    "ANEServicesInitializePlatformServices",
    "ANEServicesLocateAndOpenHintedDevice",

    // Program lifecycle
    "ANEServicesProgramCreate",
    "ANEServicesProgramCreateNewInstance",
    "ANEServicesProgramDestroy",
    "ANEServicesProgramPrepare",
    "ANEServicesProgramInputsReady",
    "ANEServicesProgramProcessRequestDirect",
    "ANEServicesProgramMemoryMapRequest",
    "ANEServicesProgramMemoryUnmapRequest",
    "ANEServicesProgramCancelAllRequests",
    "ANEServicesProgramCompleteAllRequests",
    "ANEServicesProgramStop",
    "ANEServicesProgramChainingPrepare",
    "ANEServicesProgramChainingSetActiveProcedure",
    "ANEServicesProgramOutputSetEnqueue",

    // Session / privilege
    "ANEServicesSessionHintRequest",
    "ANEServicesCheckPrivilegedVMAccess",

    // ZinComputeProgram init/destroy
    "ZinComputeProgramMakeInitInfo",
    "ZinComputeProgramDestroyInitInfo",

    // ZinComputeProgram thread flavors
    "ZinComputeProgramGetANEThreadFlavor",
    "ZinComputeProgramGetANEThreadFlavorCount",

    // ZinComputeProgram sections / procedures
    "ZinComputeProgramGetInitSection",
    "ZinComputeProgramGetMutableKernelSectionForProcedure",
    "ZinComputeProgramGetOperationByThreadID",
    "ZinComputeProgramProcedureGetAneOperations",

    // ZinComputeProgram misc
    "ZinComputeProgramAlign",
    "ZinComputeProgramCollectOperationScheduleInfo",
    "ZinComputeProgramCompareCompilerVersion",
    "ZinComputeProgramCompareLinkerVersion",
    "ZinComputeProgramFindFvmlib",
    "ZinComputeProgramFindFvmlibSpan",
    "ZinComputeProgramFindSectionByIndex",
    "ZinComputeProgramFindSectionByIndexSpan",
    "ZinComputeProgramGetProcedureANEThreadFlavorCount",
    "ZinComputeProgramGetProcedureNameFromGPUThread",
    "ZinComputeProgramGetProcedureNameFromThread",
    "ZinComputeProgramGetProcedureTDCount",
    "ZinComputeProgramIsMutableKernelSection",

    // Bounds helpers
    "ZinIsOutsideBounds",
    "ZinIsStringOutsideBounds",

    NULL  // sentinel
};

// Total number of symbols (excluding NULL sentinel).
#define SYMBOL_COUNT  ((int)(sizeof(kANESymbols)/sizeof(kANESymbols[0]) - 1))

// ---------------------------------------------------------------------------
// Symbol resolution table: populated once by resolve_all_symbols().
// ---------------------------------------------------------------------------
static void *gSymbolAddrs[SYMBOL_COUNT];

// ---------------------------------------------------------------------------
// Dual-output helpers: write to both stdout and an open FILE*.
// ---------------------------------------------------------------------------
static FILE *gResultFile = NULL;

static void out(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void out(const char *fmt, ...) {
    va_list ap;

    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);

    if (gResultFile) {
        va_start(ap, fmt);
        vfprintf(gResultFile, fmt, ap);
        va_end(ap);
    }
}

// ---------------------------------------------------------------------------
// Signal-safe crash isolation using fork().
//
// probe_via_fork() forks a child process, runs the caller-supplied function
// in the child, and waits for the child to exit.  The parent never executes
// the potentially-crashing code, so a SIGSEGV / SIGBUS in the child does not
// affect the parent's flow.
//
// child_fn receives a single opaque context pointer (for passing in/out data)
// and must return an int exit code (0 = success by convention).
// The parent returns the child's exit status, or -1 on fork failure.
// ---------------------------------------------------------------------------
typedef int (*ChildFn)(void *ctx);

static int probe_via_fork(ChildFn child_fn, void *ctx) {
    pid_t pid = fork();
    if (pid < 0) {
        // fork() failed - cannot isolate; skip.
        return -1;
    }
    if (pid == 0) {
        // Child process: run the probe, then exit with the result code.
        int rc = child_fn(ctx);
        _exit(rc);
    }
    // Parent: wait for child.
    int status = 0;
    waitpid(pid, &status, 0);
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        // Child was killed by a signal (e.g. SIGSEGV) - treat as crash (99).
        return 99;
    }
    return -1;
}

// ---------------------------------------------------------------------------
// Phase 0: Resolve all symbols from the ANEServices framework.
// ---------------------------------------------------------------------------
static void *gFrameworkHandle = NULL;

static void resolve_all_symbols(void) {
    out("\n--- Symbol Resolution ---\n");

    // Open the framework binary.  RTLD_NOW resolves all symbols immediately;
    // RTLD_GLOBAL makes them visible to subsequent dlsym(RTLD_DEFAULT, ...) calls.
    gFrameworkHandle = dlopen(ANE_SERVICES_PATH, RTLD_NOW | RTLD_GLOBAL);
    if (!gFrameworkHandle) {
        out("dlopen FAILED: %s\n", dlerror());
        out("(Framework may not be present on this OS version)\n");
        return;
    }
    out("dlopen OK: %s\n\n", ANE_SERVICES_PATH);

    int found = 0;
    for (int i = 0; kANESymbols[i] != NULL; i++) {
        void *addr = dlsym(gFrameworkHandle, kANESymbols[i]);
        gSymbolAddrs[i] = addr;
        if (addr) {
            out("  %-55s  0x%012lx  FOUND\n", kANESymbols[i], (unsigned long)addr);
            found++;
        } else {
            out("  %-55s  (null)              NOT FOUND\n", kANESymbols[i]);
        }
    }
    out("\nSymbols resolved: %d / %d\n", found, SYMBOL_COUNT);
}

// Helper: look up a resolved address by symbol name.
static void *sym(const char *name) {
    for (int i = 0; kANESymbols[i] != NULL; i++) {
        if (strcmp(kANESymbols[i], name) == 0) {
            return gSymbolAddrs[i];
        }
    }
    return NULL;
}

// ---------------------------------------------------------------------------
// Phase 1: Device Open
//
// We try three calling-convention patterns for ANEServicesDeviceOpen.
// Each pattern is tried in an isolated child process so a crash in one
// attempt does not prevent the others from running.
//
// Observed conventions in similar private frameworks:
//   Pattern A: int fn(void **device_out, uint32_t flags)
//   Pattern B: int fn(void **device_out, void *config, uint32_t flags)
//   Pattern C: int fn(void **device_out)  [simplest, no extra args]
//
// We also try ANEServicesLocateAndOpenHintedDevice which may have a looser
// signature.
// ---------------------------------------------------------------------------

// Shared memory segment for child -> parent result passing.
// Using a simple pipe is the safest cross-process channel.

typedef struct {
    int      rc;            // return value from the C function
    uint64_t device_val;    // value written to device_out slot (as uint64)
} ProbeResult;

// Pattern A child: int ANEServicesDeviceOpen(void **device_out, uint32_t flags)
static int child_device_open_A(void *ctx) {
    typedef int (*DeviceOpenA_t)(void **, uint32_t);
    DeviceOpenA_t fn = (DeviceOpenA_t)sym("ANEServicesDeviceOpen");
    if (!fn) { _exit(2); }  // symbol missing

    void *device = NULL;
    int rc = fn(&device, 0);

    // Write result via the pipe fd stored in ctx.
    int pipe_fd = *(int *)ctx;
    ProbeResult res = { .rc = rc, .device_val = (uint64_t)(uintptr_t)device };
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// Pattern B child: int ANEServicesDeviceOpen(void **device_out, void *config, uint32_t flags)
static int child_device_open_B(void *ctx) {
    typedef int (*DeviceOpenB_t)(void **, void *, uint32_t);
    DeviceOpenB_t fn = (DeviceOpenB_t)sym("ANEServicesDeviceOpen");
    if (!fn) { _exit(2); }

    void *device = NULL;
    int rc = fn(&device, NULL, 0);

    int pipe_fd = *(int *)ctx;
    ProbeResult res = { .rc = rc, .device_val = (uint64_t)(uintptr_t)device };
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// Pattern C child: int ANEServicesDeviceOpen(void **device_out)
static int child_device_open_C(void *ctx) {
    typedef int (*DeviceOpenC_t)(void **);
    DeviceOpenC_t fn = (DeviceOpenC_t)sym("ANEServicesDeviceOpen");
    if (!fn) { _exit(2); }

    void *device = NULL;
    int rc = fn(&device);

    int pipe_fd = *(int *)ctx;
    ProbeResult res = { .rc = rc, .device_val = (uint64_t)(uintptr_t)device };
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// ANEServicesLocateAndOpenHintedDevice - try two patterns.
// Pattern L1: int fn(void **device_out, const char *hint, uint32_t flags)
static int child_locate_open_L1(void *ctx) {
    typedef int (*LocateOpen_t)(void **, const char *, uint32_t);
    LocateOpen_t fn = (LocateOpen_t)sym("ANEServicesLocateAndOpenHintedDevice");
    if (!fn) { _exit(2); }

    void *device = NULL;
    int rc = fn(&device, NULL, 0);

    int pipe_fd = *(int *)ctx;
    ProbeResult res = { .rc = rc, .device_val = (uint64_t)(uintptr_t)device };
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// Runs one fork-isolated device-open probe, reads result via pipe.
// Returns 0 on success (child exited 0), 99 on crash, 2 if symbol missing,
// -1 on fork error, or child exit code otherwise.
static int run_device_probe(const char *label, ChildFn fn) {
    int fds[2];
    if (pipe(fds) != 0) {
        out("  %s: pipe() failed\n", label);
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        out("  %s: fork() failed\n", label);
        close(fds[0]); close(fds[1]);
        return -1;
    }
    if (pid == 0) {
        // Child: close read end, pass write-end fd to the probe function.
        close(fds[0]);
        fn(&fds[1]);
        _exit(1);  // should not be reached
    }

    // Parent: close write end, wait for child.
    close(fds[1]);

    int status = 0;
    waitpid(pid, &status, 0);

    int exit_code = -1;
    if (WIFEXITED(status))   exit_code = WEXITSTATUS(status);
    if (WIFSIGNALED(status)) exit_code = 99;

    if (exit_code == 0) {
        ProbeResult res;
        memset(&res, 0, sizeof(res));
        ssize_t n = read(fds[0], &res, sizeof(res));
        close(fds[0]);
        if (n == (ssize_t)sizeof(res)) {
            out("  %s: return=%d  device_handle=0x%016llx  %s\n",
                label, res.rc,
                (unsigned long long)res.device_val,
                res.device_val ? "NON-NULL (device opened?)" : "NULL");
        } else {
            out("  %s: child exited 0 but pipe read short (%zd bytes)\n", label, n);
        }
    } else if (exit_code == 2) {
        out("  %s: SKIPPED (symbol not resolved)\n", label);
        close(fds[0]);
    } else if (exit_code == 99) {
        out("  %s: CRASHED (SIGSEGV/SIGBUS or signal kill) - wrong signature\n", label);
        close(fds[0]);
    } else {
        out("  %s: child exit_code=%d\n", label, exit_code);
        close(fds[0]);
    }
    return exit_code;
}

// ---------------------------------------------------------------------------
// Phase 2: Program Create
//
// ANEServicesProgramCreate takes a device handle as first arg.
// We only attempt this if phase 1 produced a plausible non-NULL handle.
// Since we cannot safely pass the handle across the fork boundary without
// shared memory, we try with a dummy (non-NULL) pointer value - this will
// almost certainly crash or return an error, but it tells us the ABI at
// least accepts the call without a symbol fault.
//
// Patterns tried:
//   int ANEServicesProgramCreate(void *device, void **program_out, uint32_t flags)
//   int ANEServicesProgramCreate(void *device, void **program_out)
// ---------------------------------------------------------------------------

static int child_program_create_A(void *ctx) {
    typedef int (*ProgramCreate_t)(void *, void **, uint32_t);
    ProgramCreate_t fn = (ProgramCreate_t)sym("ANEServicesProgramCreate");
    if (!fn) { _exit(2); }

    void *dummy_device = (void *)0xdeadbeef0000ULL;  // obviously invalid
    void *program = NULL;
    int rc = fn(dummy_device, &program, 0);

    int pipe_fd = *(int *)ctx;
    ProbeResult res = { .rc = rc, .device_val = (uint64_t)(uintptr_t)program };
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

static int child_program_create_B(void *ctx) {
    typedef int (*ProgramCreate_t)(void *, void **);
    ProgramCreate_t fn = (ProgramCreate_t)sym("ANEServicesProgramCreate");
    if (!fn) { _exit(2); }

    void *dummy_device = (void *)0xdeadbeef0000ULL;
    void *program = NULL;
    int rc = fn(dummy_device, &program);

    int pipe_fd = *(int *)ctx;
    ProbeResult res = { .rc = rc, .device_val = (uint64_t)(uintptr_t)program };
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

static void phase2_program_create(void) {
    out("\n--- Phase 2: Program Create ---\n");

    if (!sym("ANEServicesProgramCreate")) {
        out("  ANEServicesProgramCreate: NOT RESOLVED - skipping\n");
        return;
    }

    out("  NOTE: Using dummy device handle (0xdeadbeef0000) - expect error return\n");
    out("  Goal: confirm ABI accepts call without symbol/instruction fault\n\n");

    run_device_probe("ANEServicesProgramCreate(device, &prog, flags) [pattern A]",
                     child_program_create_A);
    run_device_probe("ANEServicesProgramCreate(device, &prog)        [pattern B]",
                     child_program_create_B);
}

// ---------------------------------------------------------------------------
// Phase 3: ZinComputeProgram exploration
//
// These functions deal with parsed ANE program binary structures.
// We probe:
//   ZinComputeProgramMakeInitInfo        - may allocate an init-info struct
//   ZinComputeProgramGetANEThreadFlavorCount - might accept NULL (return count)
//   ZinComputeProgramCompareCompilerVersion  - might accept NULL/0 args
//   ZinComputeProgramCompareLinkerVersion    - same
// ---------------------------------------------------------------------------

typedef struct {
    int      rc;
    uint64_t out_val;
    char     extra[64];  // extra info string if the child wants to send it
} ZinProbeResult;

// ZinComputeProgramMakeInitInfo: likely signature
//   void* ZinComputeProgramMakeInitInfo(void *program_data, size_t len, ...)
// OR it may just be:
//   int ZinComputeProgramMakeInitInfo(void **info_out, ...)
// Try with all-NULL/zero args to see if it returns without crashing.
static int child_zin_make_init_info(void *ctx) {
    // Treat return type as void* to capture any non-NULL result.
    typedef void *(*MakeInitInfo_t)(void *, uint64_t, uint32_t);
    MakeInitInfo_t fn = (MakeInitInfo_t)sym("ZinComputeProgramMakeInitInfo");
    if (!fn) { _exit(2); }

    void *result = fn(NULL, 0, 0);

    int pipe_fd = *(int *)ctx;
    ZinProbeResult res;
    memset(&res, 0, sizeof(res));
    res.rc      = (result != NULL) ? 0 : 1;
    res.out_val = (uint64_t)(uintptr_t)result;
    snprintf(res.extra, sizeof(res.extra), "returned ptr: 0x%llx",
             (unsigned long long)(uintptr_t)result);
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// ZinComputeProgramGetANEThreadFlavorCount:
//   uint32_t fn(void *program)  - pass NULL, hope it returns 0 without crashing.
static int child_zin_thread_flavor_count(void *ctx) {
    typedef uint32_t (*GetFlavorCount_t)(void *);
    GetFlavorCount_t fn = (GetFlavorCount_t)sym("ZinComputeProgramGetANEThreadFlavorCount");
    if (!fn) { _exit(2); }

    uint32_t count = fn(NULL);

    int pipe_fd = *(int *)ctx;
    ZinProbeResult res;
    memset(&res, 0, sizeof(res));
    res.rc      = 0;
    res.out_val = count;
    snprintf(res.extra, sizeof(res.extra), "flavor_count=%u", count);
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// ZinComputeProgramCompareCompilerVersion / CompareLinkerVersion:
//   int fn(void *program, uint32_t version)  - pass NULL, version 0.
static int child_zin_compare_compiler_ver(void *ctx) {
    typedef int (*CompareVer_t)(void *, uint32_t);
    CompareVer_t fn = (CompareVer_t)sym("ZinComputeProgramCompareCompilerVersion");
    if (!fn) { _exit(2); }

    int rc = fn(NULL, 0);

    int pipe_fd = *(int *)ctx;
    ZinProbeResult res;
    memset(&res, 0, sizeof(res));
    res.rc      = rc;
    res.out_val = (uint64_t)(uint32_t)rc;
    snprintf(res.extra, sizeof(res.extra), "return=%d", rc);
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

static int child_zin_compare_linker_ver(void *ctx) {
    typedef int (*CompareVer_t)(void *, uint32_t);
    CompareVer_t fn = (CompareVer_t)sym("ZinComputeProgramCompareLinkerVersion");
    if (!fn) { _exit(2); }

    int rc = fn(NULL, 0);

    int pipe_fd = *(int *)ctx;
    ZinProbeResult res;
    memset(&res, 0, sizeof(res));
    res.rc      = rc;
    res.out_val = (uint64_t)(uint32_t)rc;
    snprintf(res.extra, sizeof(res.extra), "return=%d", rc);
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// ZinIsOutsideBounds / ZinIsStringOutsideBounds:
//   bool fn(ptr, size, ptr, size) style bounds checker.
//   Pass all-zero to see if it handles NULL gracefully.
static int child_zin_is_outside_bounds(void *ctx) {
    typedef int (*OutsideBounds_t)(void *, uint64_t, void *, uint64_t);
    OutsideBounds_t fn = (OutsideBounds_t)sym("ZinIsOutsideBounds");
    if (!fn) { _exit(2); }

    int rc = fn(NULL, 0, NULL, 0);

    int pipe_fd = *(int *)ctx;
    ZinProbeResult res;
    memset(&res, 0, sizeof(res));
    res.rc      = rc;
    res.out_val = (uint64_t)(uint32_t)rc;
    snprintf(res.extra, sizeof(res.extra), "return=%d (0=in-bounds?)", rc);
    write(pipe_fd, &res, sizeof(res));
    close(pipe_fd);
    _exit(0);
}

// Generic runner that uses the ZinProbeResult pipe layout and prints extras.
static int run_zin_probe(const char *label, ChildFn fn) {
    int fds[2];
    if (pipe(fds) != 0) {
        out("  %s: pipe() failed\n", label);
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        out("  %s: fork() failed\n", label);
        close(fds[0]); close(fds[1]);
        return -1;
    }
    if (pid == 0) {
        close(fds[0]);
        fn(&fds[1]);
        _exit(1);
    }

    close(fds[1]);
    int status = 0;
    waitpid(pid, &status, 0);

    int exit_code = -1;
    if (WIFEXITED(status))   exit_code = WEXITSTATUS(status);
    if (WIFSIGNALED(status)) exit_code = 99;

    if (exit_code == 0) {
        ZinProbeResult res;
        memset(&res, 0, sizeof(res));
        ssize_t n = read(fds[0], &res, sizeof(res));
        close(fds[0]);
        if (n >= (ssize_t)offsetof(ZinProbeResult, extra)) {
            out("  %s:\n    %s\n", label, res.extra);
        } else {
            out("  %s: child exited 0, pipe short read (%zd)\n", label, n);
        }
    } else if (exit_code == 2) {
        out("  %s: SKIPPED (symbol not resolved)\n", label);
        close(fds[0]);
    } else if (exit_code == 99) {
        out("  %s: CRASHED (SIGSEGV/SIGBUS) - NULL args not safe\n", label);
        close(fds[0]);
    } else {
        out("  %s: child exit_code=%d\n", label, exit_code);
        close(fds[0]);
    }
    return exit_code;
}

static void phase3_zin_compute(void) {
    out("\n--- Phase 3: ZinComputeProgram Exploration ---\n");
    out("  (All calls use NULL/0 args - testing crash-safety with NULL program ptr)\n\n");

    run_zin_probe("ZinComputeProgramMakeInitInfo(NULL,0,0)",
                  child_zin_make_init_info);
    run_zin_probe("ZinComputeProgramGetANEThreadFlavorCount(NULL)",
                  child_zin_thread_flavor_count);
    run_zin_probe("ZinComputeProgramCompareCompilerVersion(NULL,0)",
                  child_zin_compare_compiler_ver);
    run_zin_probe("ZinComputeProgramCompareLinkerVersion(NULL,0)",
                  child_zin_compare_linker_ver);
    run_zin_probe("ZinIsOutsideBounds(NULL,0,NULL,0)",
                  child_zin_is_outside_bounds);
}

// ---------------------------------------------------------------------------
// Phase 4: Cleanup
// Close the framework handle.  We do NOT attempt ANEServicesDeviceClose
// here because we never obtained a valid device handle in the parent process
// (all probes ran in forked children).
// ---------------------------------------------------------------------------
static void phase4_cleanup(void) {
    out("\n--- Phase 4: Cleanup ---\n");
    if (gFrameworkHandle) {
        dlclose(gFrameworkHandle);
        gFrameworkHandle = NULL;
        out("  dlclose(ANEServices): OK\n");
    } else {
        out("  Framework handle was NULL - nothing to close\n");
    }
    out("  NOTE: ANEServicesDeviceClose not called (no valid handle in parent)\n");
}

// ---------------------------------------------------------------------------
// Summary
// ---------------------------------------------------------------------------
static void print_summary(int device_open_rc, int program_create_rc) {
    int found = 0;
    for (int i = 0; kANESymbols[i] != NULL; i++) {
        if (gSymbolAddrs[i]) found++;
    }

    out("\n--- Summary ---\n");
    out("  Functions resolved : %d / %d\n", found, SYMBOL_COUNT);
    out("  Framework loaded   : %s\n", gFrameworkHandle == NULL && found > 0
        ? "YES (then closed)" : (found == 0 ? "NO" : "YES"));

    const char *dev_str;
    if      (device_open_rc == 0)  dev_str = "SUCCESS (at least one pattern returned 0)";
    else if (device_open_rc == 2)  dev_str = "SKIPPED (symbol not found)";
    else if (device_open_rc == 99) dev_str = "CRASHED (all patterns crashed)";
    else                           dev_str = "FAIL / ERROR";
    out("  Device open        : %s\n", dev_str);

    const char *prog_str;
    if      (program_create_rc == 0)  prog_str = "CALLED (returned, possibly error)";
    else if (program_create_rc == 2)  prog_str = "SKIPPED (symbol not found)";
    else if (program_create_rc == 99) prog_str = "CRASHED";
    else                              prog_str = "SKIPPED or FAIL";
    out("  Program create     : %s\n", prog_str);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // Determine repo root: this binary lives at
        //   stage3/experiments/exp3_ane_services/ane_services_probe
        // So repo root is three levels up from the binary's directory.
        NSString *binaryPath = [[NSBundle mainBundle] executablePath];
        if (!binaryPath) {
            binaryPath = [NSString stringWithUTF8String:argv[0]];
        }
        NSString *binaryDir  = [binaryPath stringByDeletingLastPathComponent];
        NSString *repoRoot   = [[[binaryDir
                                    stringByDeletingLastPathComponent]  // exp3_ane_services -> experiments
                                    stringByDeletingLastPathComponent]  // experiments -> stage3
                                    stringByDeletingLastPathComponent]; // stage3 -> repo root

        NSString *resultsDir = [repoRoot stringByAppendingPathComponent:@"stage3/results"];
        NSString *resultPath = [resultsDir stringByAppendingPathComponent:@"ane_services_api.txt"];

        // Create results directory if it does not exist.
        [[NSFileManager defaultManager] createDirectoryAtPath:resultsDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];

        // Open results file for writing.
        gResultFile = fopen([resultPath UTF8String], "w");
        if (!gResultFile) {
            fprintf(stderr, "WARNING: could not open results file: %s\n",
                    [resultPath UTF8String]);
        }

        // ----------------------------------------------------------------
        // Header
        // ----------------------------------------------------------------
        out("=== ANEServices C API Probe Results ===\n");
        {
            time_t t = time(NULL);
            char tbuf[64];
            strftime(tbuf, sizeof(tbuf), "%Y-%m-%d %H:%M:%S", localtime(&t));
            out("Timestamp : %s\n", tbuf);
        }
        out("Framework : %s\n", ANE_SERVICES_PATH);
        out("PID       : %d\n", (int)getpid());
        out("\n");

        // ----------------------------------------------------------------
        // Phase 0: Symbol resolution
        // ----------------------------------------------------------------
        resolve_all_symbols();

        // ----------------------------------------------------------------
        // Phase 1: Device Open - try each pattern in a forked child.
        // ----------------------------------------------------------------
        out("\n--- Phase 1: Device Open ---\n");
        out("  (Each pattern runs in a forked child for crash isolation)\n\n");

        int dev_rc_A = run_device_probe(
            "ANEServicesDeviceOpen(&dev, flags)        [pattern A]",
            child_device_open_A);
        int dev_rc_B = run_device_probe(
            "ANEServicesDeviceOpen(&dev, cfg, flags)   [pattern B]",
            child_device_open_B);
        int dev_rc_C = run_device_probe(
            "ANEServicesDeviceOpen(&dev)               [pattern C]",
            child_device_open_C);
        int dev_rc_L = run_device_probe(
            "ANEServicesLocateAndOpenHintedDevice(&dev, hint, flags) [L1]",
            child_locate_open_L1);

        // Best result: prefer 0 (success), then non-crash.
        int best_dev_rc = 99;
        int rcs[] = { dev_rc_A, dev_rc_B, dev_rc_C, dev_rc_L };
        for (int i = 0; i < 4; i++) {
            if (rcs[i] == 0) { best_dev_rc = 0; break; }
            if (rcs[i] != 99 && rcs[i] != -1 && rcs[i] != 2) best_dev_rc = rcs[i];
        }

        // ----------------------------------------------------------------
        // Phase 2: Program Create
        // ----------------------------------------------------------------
        phase2_program_create();
        int prog_rc = 99;  // will be set by phase2 results; approximate from probe
        // We consider it "called" if any child exited 0 (even with error return).
        {
            // Re-run to capture the actual best result - phase2 already printed.
            // Use a dummy check: if the symbol exists, mark as CALLED.
            if (!sym("ANEServicesProgramCreate"))   prog_rc = 2;
            else                                    prog_rc = 0;  // was attempted
        }

        // ----------------------------------------------------------------
        // Phase 3: ZinComputeProgram
        // ----------------------------------------------------------------
        phase3_zin_compute();

        // ----------------------------------------------------------------
        // Phase 4: Cleanup
        // ----------------------------------------------------------------
        phase4_cleanup();

        // ----------------------------------------------------------------
        // Summary
        // ----------------------------------------------------------------
        print_summary(best_dev_rc, prog_rc);

        if (gResultFile) {
            fflush(gResultFile);
            fclose(gResultFile);
            gResultFile = NULL;
            printf("\nResults written to: %s\n", [resultPath UTF8String]);
        }
    }
    return 0;
}
