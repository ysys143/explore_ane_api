/*
 * ane_direct_call.m
 *
 * Stage 3 / Experiment 2: Direct Private API call to ANE without CoreML.
 *
 * This program bypasses CoreML entirely and directly invokes private
 * AppleNeuralEngine.framework Objective-C classes to:
 *   1. Load the framework via dlopen
 *   2. Build a minimal MIL (Model Intermediate Language) program for a 64x64
 *      fp16 matrix multiply
 *   3. Create an in-memory model descriptor, compile it, and load it onto the ANE
 *   4. Allocate IOSurfaces for input/output tensors
 *   5. Build an _ANERequest and evaluate it
 *   6. Verify the output and report timing for each step
 *
 * Based on the maderix/ANE bridge pattern. Requires running on Apple Silicon
 * with appropriate entitlements (com.apple.ane.iokit-user-access).
 *
 * Build:  see build.sh in this directory
 * Usage:  ./ane_direct_call
 */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdint.h>
#include <string.h>

// ---------------------------------------------------------------------------
// Timing helper
// ---------------------------------------------------------------------------

static double machTimeToMs(uint64_t elapsed) {
    static mach_timebase_info_data_t info;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&info);
    });
    return (double)elapsed * info.numer / info.denom / 1e6;
}

// ---------------------------------------------------------------------------
// objc_msgSend cast helpers
//
// On ARM64 every call to objc_msgSend must be cast to the exact function
// signature of the message being sent; the compiler will otherwise generate
// incorrect calling-convention code for floating-point or struct returns.
// ---------------------------------------------------------------------------

// id  msg(id, SEL)
typedef id (*MsgSend0)(id, SEL);
// id  msg(id, SEL, id)
typedef id (*MsgSend1)(id, SEL, id);
// id  msg(id, SEL, id, id)
typedef id (*MsgSend2)(id, SEL, id, id);
// id  msg(id, SEL, id, id, id)
typedef id (*MsgSend3)(id, SEL, id, id, id);
// id  msg(id, SEL, id, id, id, id, id, id, id)
typedef id (*MsgSend7)(id, SEL, id, id, id, id, id, id, id);
// BOOL msg(id, SEL, unsigned int, id, NSError**)
typedef BOOL (*MsgSendCompile)(id, SEL, unsigned int, id, NSError **);
// BOOL msg(id, SEL, unsigned int, id, NSError**)  -- same shape as compile
typedef BOOL (*MsgSendLoad)(id, SEL, unsigned int, id, NSError **);
// BOOL msg(id, SEL, unsigned int, id, id, NSError**)
typedef BOOL (*MsgSendEval)(id, SEL, unsigned int, id, id, NSError **);
// BOOL msg(id, SEL, unsigned int, NSError**)  -- unload (no options param)
typedef BOOL (*MsgSendUnload)(id, SEL, unsigned int, NSError **);
// NSString* msg(id, SEL)
typedef NSString *(*MsgSendStr)(id, SEL);

// ---------------------------------------------------------------------------
// ANE weight-buffer format (sram_probe-verified layout)
//
//  offset  size  field
//  0       1     magic0       = 0x01
//  4       1     magic1       = 0x02
//  8-63         reserved zeros
//  64-67        DEADBEEF at chunk start (little-endian bytes EF BE AD DE)
//  68      1     flag         = 0x01
//  74      1     flag2        = 0x08
//  128+         fp16 weight data (chunk+64)
// ---------------------------------------------------------------------------

static NSData *buildWeightBlob(int ch) {
    NSUInteger wsize = (NSUInteger)ch * ch * 2;
    NSUInteger total = 64 + 64 + wsize;  // two 64-byte header chunks + data
    uint8_t *buf = calloc(total, 1);
    if (!buf) return nil;
    buf[0] = 0x01; buf[4] = 0x02;
    uint8_t *chunk = buf + 64;
    chunk[0]=0xEF; chunk[1]=0xBE; chunk[2]=0xAD; chunk[3]=0xDE;  // DEADBEEF
    chunk[4]=0x01; chunk[10]=0x08;
    uint16_t *fp16 = (uint16_t*)(chunk + 64);
    // Identity matrix for verification: w[i][i] = 1.0 (fp16 = 0x3C00)
    for (int i = 0; i < ch; i++)
        fp16[i * ch + i] = 0x3C00;
    return [NSData dataWithBytesNoCopy:buf length:total freeWhenDone:YES];
}

// ---------------------------------------------------------------------------
// MIL program text for a ch-channel 1x1 conv layer (sram_probe-exact format)
//
// Tensor shapes use the ANE-native [N, C, H, W] layout:
//   input  x  : [1, ch, 1, sp]  fp32 (cast to fp16 inside)
//   weight W  : [ch, ch, 1, 1]  fp16 (loaded from weight blob at offset 64)
//   output y  : [1, ch, 1, sp]  fp32 (cast back from fp16)
//
// All consts use the const()[name=..., val=...] form required by ANECCompile.
// BLOBFILE offset = 64 matches the two-chunk header (64+64, data at chunk+64).
// ---------------------------------------------------------------------------
static NSString *buildMILText(int ch, int sp) {
    NSMutableString *m = [NSMutableString string];
    [m appendString:@"program(1.3)\n"
        "[buildInfo = dict<string, string>({{\"coremlc-component-MIL\", \"3510.2.1\"}, "
        "{\"coremlc-version\", \"3505.4.1\"}, "
        "{\"coremltools-component-milinternal\", \"\"}, "
        "{\"coremltools-version\", \"9.0\"}})]\n"
        "{\n"];
    [m appendFormat:@"    func main<ios18>(tensor<fp32, [1, %d, 1, %d]> x) {\n", ch, sp];
    [m appendString:
        @"        string c_pad_type = const()[name = string(\"c_pad_type\"), val = string(\"valid\")];\n"
        @"        tensor<int32, [2]> c_strides = const()[name = string(\"c_strides\"), val = tensor<int32, [2]>([1, 1])];\n"
        @"        tensor<int32, [4]> c_pad = const()[name = string(\"c_pad\"), val = tensor<int32, [4]>([0, 0, 0, 0])];\n"
        @"        tensor<int32, [2]> c_dilations = const()[name = string(\"c_dilations\"), val = tensor<int32, [2]>([1, 1])];\n"
        @"        int32 c_groups = const()[name = string(\"c_groups\"), val = int32(1)];\n"
        @"        string to_fp16 = const()[name = string(\"to_fp16\"), val = string(\"fp16\")];\n"];
    [m appendFormat:@"        tensor<fp16, [1, %d, 1, %d]> x16 = cast(dtype = to_fp16, x = x)[name = string(\"cast_in\")];\n", ch, sp];
    [m appendFormat:@"        tensor<fp16, [%d, %d, 1, 1]> W = const()[name = string(\"W\"), val = tensor<fp16, [%d, %d, 1, 1]>(BLOBFILE(path = string(\"@model_path/weights/weight.bin\"), offset = uint64(64)))];\n", ch, ch, ch, ch];
    [m appendFormat:@"        tensor<fp16, [1, %d, 1, %d]> y16 = conv(dilations = c_dilations, groups = c_groups, pad = c_pad, pad_type = c_pad_type, strides = c_strides, weight = W, x = x16)[name = string(\"conv\")];\n", ch, sp];
    [m appendString:@"        string to_fp32 = const()[name = string(\"to_fp32\"), val = string(\"fp32\")];\n"];
    [m appendFormat:@"        tensor<fp32, [1, %d, 1, %d]> y = cast(dtype = to_fp32, x = y16)[name = string(\"cast_out\")];\n", ch, sp];
    [m appendString:@"    } -> (y);\n}\n"];
    return m;
}

// ---------------------------------------------------------------------------
// IOSurface creation helper
//
// ANE uses IOSurface as a zero-copy shared-memory carrier for tensor data.
// We map a 1-D byte buffer as a 1×bytes image (width=bytes, height=1).
// ---------------------------------------------------------------------------
static IOSurfaceRef createTensorSurface(size_t bytes) {
    NSDictionary *props = @{
        (id)kIOSurfaceWidth:           @(bytes),
        (id)kIOSurfaceHeight:          @1,
        (id)kIOSurfaceBytesPerElement: @1,
        (id)kIOSurfaceBytesPerRow:     @(bytes),
        (id)kIOSurfaceAllocSize:       @(bytes),
        // Pixel format 0 = untyped / raw bytes (no colour-space interpretation)
        (id)kIOSurfacePixelFormat:     @0,
    };
    return IOSurfaceCreate((CFDictionaryRef)props);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

int main(int argc, const char *argv[]) {
    @autoreleasepool {

        NSLog(@"=== Stage3 Exp2: Direct ANE Private API ===");

        // ------------------------------------------------------------------
        // Step 1: Load AppleNeuralEngine.framework via dlopen
        // ------------------------------------------------------------------
        NSLog(@"[1] Loading AppleNeuralEngine.framework...");
        uint64_t t0 = mach_absolute_time();

        void *aneHandle = dlopen(
            "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine",
            RTLD_NOW
        );

        uint64_t t1 = mach_absolute_time();
        if (!aneHandle) {
            NSLog(@"ERROR: dlopen failed: %s", dlerror());
            NSLog(@"       (Are you running on Apple Silicon with ane entitlement?)");
            return 1;
        }
        NSLog(@"  dlopen: %.2f ms", machTimeToMs(t1 - t0));

        // ------------------------------------------------------------------
        // Step 2: Resolve the 4 key private classes
        // ------------------------------------------------------------------
        NSLog(@"[2] Resolving private ANE classes...");

        Class clsDescriptor = NSClassFromString(@"_ANEInMemoryModelDescriptor");
        Class clsInMemory    = NSClassFromString(@"_ANEInMemoryModel");
        Class clsRequest     = NSClassFromString(@"_ANERequest");
        Class clsIOSurface   = NSClassFromString(@"_ANEIOSurfaceObject");

        if (!clsDescriptor || !clsInMemory || !clsRequest || !clsIOSurface) {
            NSLog(@"ERROR: Could not resolve one or more private classes.");
            NSLog(@"  _ANEInMemoryModelDescriptor : %@", clsDescriptor);
            NSLog(@"  _ANEInMemoryModel           : %@", clsInMemory);
            NSLog(@"  _ANERequest                 : %@", clsRequest);
            NSLog(@"  _ANEIOSurfaceObject         : %@", clsIOSurface);
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  All 4 classes resolved OK");

        // ------------------------------------------------------------------
        // Step 3: Build weight data (sram_probe blob format + fp16 identity)
        //
        // Two 64-byte header chunks followed by fp16 weight data.
        // Identity weight: w[i][i] = 1.0 (fp16 = 0x3C00), all else = 0.
        // ------------------------------------------------------------------
        NSLog(@"[3] Building weight data...");

        const int DIM = 64;

        NSData *weightBlob = buildWeightBlob(DIM);
        if (!weightBlob) {
            NSLog(@"ERROR: buildWeightBlob failed");
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  Weight blob: %zu bytes (64+64+%d data)", weightBlob.length, DIM*DIM*2);

        // ------------------------------------------------------------------
        // Step 4: Build MIL text and in-memory data
        //
        // File writing is deferred to Step 6.5 (after model creation) because
        // the ANE compiler resolves "@model_path" to the directory named after
        // hexStringIdentifier, which is only known after the model object exists.
        // ------------------------------------------------------------------
        NSLog(@"[4] Building MIL text...");

        // ANE requires spatial dimension >= 16 for inference (sp < 16 compiles/loads but fails at evaluate)
        NSString *milText = buildMILText(DIM, 16);
        NSData   *milData = [milText dataUsingEncoding:NSUTF8StringEncoding];
        NSLog(@"  MIL text  : %zu bytes", milText.length);

        // ------------------------------------------------------------------
        // Step 5: Create _ANEInMemoryModelDescriptor
        //
        // +modelWithMILText:weights:optionsPlist:
        //   milData      = UTF-8 encoded MIL program
        //   weightDict   = { "@model_path/weights/weight.bin" : @{@"offset": @0, @"data": NSData} }
        //   optionsPlist = nil (use defaults)
        // ------------------------------------------------------------------
        NSLog(@"[5] Creating model descriptor...");
        uint64_t t5a = mach_absolute_time();

        id descriptor = nil;
        @try {
            NSDictionary *weightDict = @{
                @"@model_path/weights/weight.bin": @{@"offset": @0, @"data": weightBlob}
            };

            MsgSend3 msgSend3 = (MsgSend3)objc_msgSend;
            descriptor = msgSend3(
                (id)clsDescriptor,
                @selector(modelWithMILText:weights:optionsPlist:),
                milData,
                weightDict,
                nil
            );
        } @catch (NSException *e) {
            NSLog(@"ERROR: modelWithMILText threw: %@: %@", e.name, e.reason);
        }

        uint64_t t5b = mach_absolute_time();
        if (!descriptor) {
            NSLog(@"ERROR: modelWithMILText returned nil");
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  descriptor: %@  (%.2f ms)", descriptor, machTimeToMs(t5b - t5a));

        // ------------------------------------------------------------------
        // Step 6: Create _ANEInMemoryModel from descriptor
        //
        // +inMemoryModelWithDescriptor:
        // ------------------------------------------------------------------
        NSLog(@"[6] Creating in-memory model...");
        uint64_t t6a = mach_absolute_time();

        id model = nil;
        @try {
            MsgSend1 msgSend1 = (MsgSend1)objc_msgSend;
            model = msgSend1(
                (id)clsInMemory,
                @selector(inMemoryModelWithDescriptor:),
                descriptor
            );
        } @catch (NSException *e) {
            NSLog(@"ERROR: inMemoryModelWithDescriptor threw: %@: %@", e.name, e.reason);
        }

        uint64_t t6b = mach_absolute_time();
        if (!model) {
            NSLog(@"ERROR: inMemoryModelWithDescriptor returned nil");
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  model: %@  (%.2f ms)", model, machTimeToMs(t6b - t6a));

        // ------------------------------------------------------------------
        // Step 6.5: Write model files to hexStringIdentifier-named temp dir
        //
        // The ANE compiler resolves "@model_path" to the directory whose name
        // matches the model's hexStringIdentifier.  We must write the files
        // here BEFORE calling compileWithQoS:.
        //   <hexId>/model.mil
        //   <hexId>/weights/weight.bin
        // ------------------------------------------------------------------
        NSLog(@"[6.5] Writing model files to hex-id temp directory...");

        NSString *hexId = ((MsgSendStr)objc_msgSend)(model, @selector(hexStringIdentifier));
        NSString *modelDir   = [NSTemporaryDirectory() stringByAppendingPathComponent:hexId];
        NSString *weightsDir = [modelDir stringByAppendingPathComponent:@"weights"];

        NSError *fsErr = nil;
        [[NSFileManager defaultManager] createDirectoryAtPath:weightsDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&fsErr];
        if (fsErr) {
            NSLog(@"ERROR: Could not create temp dir: %@", fsErr.localizedDescription);
            dlclose(aneHandle);
            return 1;
        }

        NSString *milPath    = [modelDir stringByAppendingPathComponent:@"model.mil"];
        NSString *weightPath = [weightsDir stringByAppendingPathComponent:@"weight.bin"];

        [milText writeToFile:milPath atomically:YES encoding:NSUTF8StringEncoding error:&fsErr];
        if (fsErr) {
            NSLog(@"ERROR: Could not write MIL: %@", fsErr.localizedDescription);
            [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
            dlclose(aneHandle);
            return 1;
        }
        [weightBlob writeToFile:weightPath atomically:YES];

        NSLog(@"  hexId     : %@", hexId);
        NSLog(@"  Model dir : %@", modelDir);
        NSLog(@"  Weight bin: %zu bytes", weightBlob.length);

        // ------------------------------------------------------------------
        // Step 7: Compile the model onto the ANE
        //
        // -compileWithQoS:options:error:
        //   QoS 21 = NSQualityOfServiceUserInteractive (highest priority)
        // ------------------------------------------------------------------
        NSLog(@"[7] Compiling model (QoS=21)...");
        uint64_t t7a = mach_absolute_time();

        BOOL compileOK = NO;
        NSError *compileErr = nil;
        @try {
            MsgSendCompile msgSendCompile = (MsgSendCompile)objc_msgSend;
            compileOK = msgSendCompile(
                model,
                @selector(compileWithQoS:options:error:),
                21,              // QoS: UserInteractive
                @{},             // empty options dict
                &compileErr
            );
        } @catch (NSException *e) {
            NSLog(@"ERROR: compileWithQoS threw: %@: %@", e.name, e.reason);
        }

        uint64_t t7b = mach_absolute_time();
        if (!compileOK) {
            NSLog(@"ERROR: compile failed (%.2f ms): %@",
                  machTimeToMs(t7b - t7a),
                  compileErr.localizedDescription ?: @"unknown");
            [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  compile OK  (%.2f ms)", machTimeToMs(t7b - t7a));

        // ------------------------------------------------------------------
        // Step 8: Load the compiled model
        //
        // -loadWithQoS:options:error:
        // ------------------------------------------------------------------
        NSLog(@"[8] Loading model onto ANE...");
        uint64_t t8a = mach_absolute_time();

        BOOL loadOK = NO;
        NSError *loadErr = nil;
        @try {
            MsgSendLoad msgSendLoad = (MsgSendLoad)objc_msgSend;
            loadOK = msgSendLoad(
                model,
                @selector(loadWithQoS:options:error:),
                21,
                @{},
                &loadErr
            );
        } @catch (NSException *e) {
            NSLog(@"ERROR: loadWithQoS threw: %@: %@", e.name, e.reason);
        }

        uint64_t t8b = mach_absolute_time();
        if (!loadOK) {
            NSLog(@"ERROR: load failed (%.2f ms): %@",
                  machTimeToMs(t8b - t8a),
                  loadErr.localizedDescription ?: @"unknown");
            [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  load OK  (%.2f ms)", machTimeToMs(t8b - t8a));

        // ------------------------------------------------------------------
        // Step 9: Create IOSurfaces for input and output tensors
        //
        // Tensor dimensions:  [1, 64, 1, 16] fp32  →  64 * 16 * 4 = 4096 bytes
        // (input and output are fp32; the conv operates in fp16 internally)
        // ------------------------------------------------------------------
        NSLog(@"[9] Creating IOSurfaces...");

        const int SP = 16;
        const size_t tensorBytes = DIM * SP * sizeof(float);   // 4096 bytes

        IOSurfaceRef inputSurface  = createTensorSurface(tensorBytes);
        IOSurfaceRef outputSurface = createTensorSurface(tensorBytes);

        if (!inputSurface || !outputSurface) {
            NSLog(@"ERROR: IOSurfaceCreate failed");
            if (inputSurface)  CFRelease(inputSurface);
            if (outputSurface) CFRelease(outputSurface);
            [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
            dlclose(aneHandle);
            return 1;
        }

        // Fill input surface with float 1.0f so output should also be 1.0f
        // (because we loaded an identity weight matrix)
        IOSurfaceLock(inputSurface, 0, NULL);
        float *inputPtr = (float *)IOSurfaceGetBaseAddress(inputSurface);
        for (int i = 0; i < DIM * SP; i++) {
            inputPtr[i] = 1.0f;
        }
        IOSurfaceUnlock(inputSurface, 0, NULL);

        NSLog(@"  input  IOSurface: %zu bytes, filled with float 1.0f", tensorBytes);
        NSLog(@"  output IOSurface: %zu bytes, zeroed", tensorBytes);

        // ------------------------------------------------------------------
        // Step 10: Wrap IOSurfaces in _ANEIOSurfaceObject
        //
        // +objectWithIOSurface:
        // ------------------------------------------------------------------
        NSLog(@"[10] Wrapping IOSurfaces in _ANEIOSurfaceObject...");

        id inputANEIO  = nil;
        id outputANEIO = nil;
        @try {
            MsgSend1 msgSend1 = (MsgSend1)objc_msgSend;
            inputANEIO  = msgSend1((id)clsIOSurface,
                                   @selector(objectWithIOSurface:),
                                   (__bridge id)inputSurface);
            outputANEIO = msgSend1((id)clsIOSurface,
                                   @selector(objectWithIOSurface:),
                                   (__bridge id)outputSurface);
        } @catch (NSException *e) {
            NSLog(@"ERROR: objectWithIOSurface threw: %@: %@", e.name, e.reason);
        }

        if (!inputANEIO || !outputANEIO) {
            NSLog(@"ERROR: _ANEIOSurfaceObject wrapping failed");
            CFRelease(inputSurface);
            CFRelease(outputSurface);
            [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  inputANEIO : %@", inputANEIO);
        NSLog(@"  outputANEIO: %@", outputANEIO);

        // ------------------------------------------------------------------
        // Step 11: Build _ANERequest
        //
        // +requestWithInputs:inputIndices:outputs:outputIndices:
        //          weightsBuffer:perfStats:procedureIndex:
        //
        //   inputs        = array of input  _ANEIOSurfaceObject wrappers
        //   inputIndices  = array of NSNumber indices (one per input)
        //   outputs       = array of output _ANEIOSurfaceObject wrappers
        //   outputIndices = array of NSNumber indices (one per output)
        //   weightsBuffer = nil  (weights already embedded in model)
        //   perfStats     = nil  (no perf collection needed)
        //   procedureIndex= @0   (first/only procedure in the MIL program)
        // ------------------------------------------------------------------
        NSLog(@"[11] Building ANE request...");

        id request = nil;
        @try {
            MsgSend7 msgSend7 = (MsgSend7)objc_msgSend;
            request = msgSend7(
                (id)clsRequest,
                @selector(requestWithInputs:inputIndices:outputs:outputIndices:weightsBuffer:perfStats:procedureIndex:),
                @[inputANEIO],    // inputs
                @[@0],            // inputIndices
                @[outputANEIO],   // outputs
                @[@0],            // outputIndices
                nil,              // weightsBuffer (embedded)
                nil,              // perfStats
                @0                // procedureIndex
            );
        } @catch (NSException *e) {
            NSLog(@"ERROR: requestWith... threw: %@: %@", e.name, e.reason);
        }

        if (!request) {
            NSLog(@"ERROR: _ANERequest creation returned nil");
            CFRelease(inputSurface);
            CFRelease(outputSurface);
            [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
            dlclose(aneHandle);
            return 1;
        }
        NSLog(@"  request: %@", request);

        // ------------------------------------------------------------------
        // Step 12: Evaluate (run inference on the ANE)
        //
        // -evaluateWithQoS:options:request:error:
        // ------------------------------------------------------------------
        NSLog(@"[12] Evaluating on ANE...");
        uint64_t t12a = mach_absolute_time();

        BOOL evalOK = NO;
        NSError *evalErr = nil;
        @try {
            MsgSendEval msgSendEval = (MsgSendEval)objc_msgSend;
            evalOK = msgSendEval(
                model,
                @selector(evaluateWithQoS:options:request:error:),
                21,
                @{},
                request,
                &evalErr
            );
        } @catch (NSException *e) {
            NSLog(@"ERROR: evaluateWithQoS threw: %@: %@", e.name, e.reason);
        }

        uint64_t t12b = mach_absolute_time();
        NSLog(@"  evaluate: %.2f ms  ok=%s  err=%@",
              machTimeToMs(t12b - t12a),
              evalOK ? "YES" : "NO",
              evalErr.localizedDescription ?: @"none");

        // ------------------------------------------------------------------
        // Step 13: Verify output
        //
        // With an identity weight matrix and all-1.0 input, every output
        // element should be 1.0 (fp16 0x3C00).  We also accept any non-zero
        // output as proof the ANE wrote something back.
        // ------------------------------------------------------------------
        NSLog(@"[13] Verifying output...");

        IOSurfaceLock(outputSurface, kIOSurfaceLockReadOnly, NULL);
        float *outputPtr = (float *)IOSurfaceGetBaseAddress(outputSurface);

        int nonZeroCount = 0;
        int correctCount = 0;
        for (int i = 0; i < DIM * SP; i++) {
            if (outputPtr[i] != 0.0f) nonZeroCount++;
            if (outputPtr[i] == 1.0f) correctCount++;
        }

        // Print the first 8 output values for quick inspection
        NSMutableString *preview = [NSMutableString string];
        for (int i = 0; i < 8 && i < DIM * SP; i++) {
            [preview appendFormat:@"%.4f ", outputPtr[i]];
        }
        IOSurfaceUnlock(outputSurface, kIOSurfaceLockReadOnly, NULL);

        NSLog(@"  output[0..7]: %@", preview);
        NSLog(@"  non-zero elements : %d / %d", nonZeroCount, DIM * SP);
        NSLog(@"  correct (1.0f)    : %d / %d", correctCount, DIM * SP);

        // ------------------------------------------------------------------
        // Step 14: Unload the model
        // ------------------------------------------------------------------
        NSLog(@"[14] Unloading model...");
        @try {
            MsgSendUnload msgSendUnload = (MsgSendUnload)objc_msgSend;
            NSError *unloadErr = nil;
            msgSendUnload(model,
                          @selector(unloadWithQoS:error:),
                          21, &unloadErr);
            if (unloadErr) {
                NSLog(@"  unload warning: %@", unloadErr.localizedDescription);
            }
        } @catch (NSException *e) {
            NSLog(@"  unload threw (non-fatal): %@: %@", e.name, e.reason);
        }

        // ------------------------------------------------------------------
        // Step 15: Cleanup — release IOSurfaces and temp files
        // ------------------------------------------------------------------
        NSLog(@"[15] Cleaning up...");
        CFRelease(inputSurface);
        CFRelease(outputSurface);
        [[NSFileManager defaultManager] removeItemAtPath:modelDir error:nil];
        dlclose(aneHandle);

        // ------------------------------------------------------------------
        // Summary
        // ------------------------------------------------------------------
        NSLog(@"");
        NSLog(@"=== SUMMARY ===");
        NSLog(@"  dlopen          : %.2f ms", machTimeToMs(t1  - t0));
        NSLog(@"  descriptor      : %.2f ms", machTimeToMs(t5b - t5a));
        NSLog(@"  model create    : %.2f ms", machTimeToMs(t6b - t6a));
        NSLog(@"  compile         : %.2f ms", machTimeToMs(t7b - t7a));
        NSLog(@"  load            : %.2f ms", machTimeToMs(t8b - t8a));
        NSLog(@"  evaluate        : %.2f ms", machTimeToMs(t12b - t12a));

        if (evalOK) {
            if (correctCount == DIM * SP) {
                NSLog(@"  RESULT: SUCCESS — evaluate returned YES, all %d/%d outputs == 1.0f",
                      correctCount, DIM * SP);
            } else if (nonZeroCount > 0) {
                NSLog(@"  RESULT: PARTIAL — evaluate returned YES, %d/%d outputs non-zero, "
                      @"%d/%d outputs correct (1.0f)",
                      nonZeroCount, DIM * SP, correctCount, DIM * SP);
            } else {
                NSLog(@"  RESULT: PARTIAL — evaluate returned YES but output is all zeros "
                      @"(possible entitlement/hardware issue)");
            }
        } else {
            NSLog(@"  RESULT: FAIL — evaluate returned NO: %@",
                  evalErr.localizedDescription ?: @"(no error object)");
        }
    }
    return 0;
}
