/*
 * iosurface_observer.m
 *
 * Stage 3 / Experiment 4: IOSurface data flow observation for ANE tensor layout verification.
 *
 * Goal: Independently verify that maderix/ANE uses the layout pattern
 *   width=bytes, height=1, bytesPerElement=1, bytesPerRow=bytes, pixelFormat=0
 * by (a) creating surfaces directly, (b) verifying write/read semantics,
 * (c) wrapping them with _ANEIOSurfaceObject, and (d) intercepting surfaces
 * during a live CoreML inference via method swizzling.
 *
 * Build:
 *   clang -fobjc-arc -framework Foundation -framework IOSurface -framework CoreML \
 *       -isysroot "$(xcrun --show-sdk-path)" \
 *       -lobjc \
 *       stage3/experiments/exp4_iosurface/iosurface_observer.m \
 *       -o stage3/experiments/exp4_iosurface/iosurface_observer
 *
 * Run from repo root:
 *   ./stage3/experiments/exp4_iosurface/iosurface_observer
 */

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <CoreML/CoreML.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <mach/vm_page_size.h>

// ---------------------------------------------------------------------------
// Global output accumulator — written to stdout AND to a results file.
// ---------------------------------------------------------------------------
static NSMutableString *gOutput = nil;

static void emit(NSString *fmt, ...) NS_FORMAT_FUNCTION(1,2);
static void emit(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    printf("%s\n", [line UTF8String]);
    [gOutput appendString:line];
    [gOutput appendString:@"\n"];
}

// ---------------------------------------------------------------------------
// Swizzle observation state — populated during Part 4.
// ---------------------------------------------------------------------------
static NSMutableArray<NSDictionary *> *gObservedSurfaces = nil;

// ---------------------------------------------------------------------------
// Helper: dump all IOSurface properties for a given surface ref.
// Returns a dictionary of property key->value strings for later summary use.
// ---------------------------------------------------------------------------
static NSDictionary<NSString *, NSString *> *dumpSurface(IOSurfaceRef surf,
                                                          NSString *label) {
    if (!surf) {
        emit(@"  [%@] NULL surface", label);
        return @{};
    }

    size_t width      = IOSurfaceGetWidth(surf);
    size_t height     = IOSurfaceGetHeight(surf);
    size_t bpe        = IOSurfaceGetBytesPerElement(surf);
    size_t bpr        = IOSurfaceGetBytesPerRow(surf);
    size_t allocSize  = IOSurfaceGetAllocSize(surf);
    OSType pixFmt     = IOSurfaceGetPixelFormat(surf);
    size_t planeCount = IOSurfaceGetPlaneCount(surf);
    uint32_t surfID   = IOSurfaceGetID(surf);
    uint32_t seed     = IOSurfaceGetSeed(surf);

    // Lock briefly just to read the base address.
    IOSurfaceLock(surf, kIOSurfaceLockReadOnly, NULL);
    void *base = IOSurfaceGetBaseAddress(surf);
    IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, NULL);

    // Alignment: check how many low bits are zero.
    uintptr_t addr = (uintptr_t)base;
    NSString *alignStr;
    if (addr == 0) {
        alignStr = @"NULL";
    } else {
        // Find largest power-of-2 that divides the address.
        size_t alignment = 1;
        while ((addr & alignment) == 0 && alignment < (1 << 24)) {
            alignment <<= 1;
        }
        alignment >>= 1; // last power that was clean
        if (alignment == 0) alignment = 1;
        alignStr = [NSString stringWithFormat:@"%zu bytes", alignment];
    }

    emit(@"  Surface '%@' (id=%u, seed=%u):", label, surfID, seed);
    emit(@"    Width:           %zu", width);
    emit(@"    Height:          %zu", height);
    emit(@"    BytesPerElement: %zu", bpe);
    emit(@"    BytesPerRow:     %zu", bpr);
    emit(@"    AllocSize:       %zu", allocSize);
    emit(@"    PixelFormat:     0x%08X (%u)", (unsigned)pixFmt, (unsigned)pixFmt);
    emit(@"    PlaneCount:      %zu", planeCount);
    emit(@"    BaseAddress:     %p (alignment: %@)", base, alignStr);

    // Dump per-plane info if any planes exist.
    for (size_t p = 0; p < planeCount; p++) {
        size_t pw    = IOSurfaceGetWidthOfPlane(surf, p);
        size_t ph    = IOSurfaceGetHeightOfPlane(surf, p);
        size_t pbpe  = IOSurfaceGetBytesPerElementOfPlane(surf, p);
        size_t pbpr  = IOSurfaceGetBytesPerRowOfPlane(surf, p);
        // IOSurfaceGetOffsetOfPlane is not in the public SDK headers;
        // plane size is derived from bpr * height instead.
        size_t psize = pbpr * ph;
        emit(@"    Plane %zu: w=%zu h=%zu bpe=%zu bpr=%zu size≈%zu",
             p, pw, ph, pbpe, pbpr, psize);
    }

    return @{
        @"width":     [@(width) stringValue],
        @"height":    [@(height) stringValue],
        @"bpe":       [@(bpe) stringValue],
        @"bpr":       [@(bpr) stringValue],
        @"allocSize": [@(allocSize) stringValue],
        @"pixFmt":    [@(pixFmt) stringValue],
        @"alignment": alignStr,
    };
}

// ---------------------------------------------------------------------------
// Helper: create a surface using exactly maderix's pattern.
// width=bytes, height=1, bpe=1, bpr=bytes, allocSize=bytes, pixelFormat=0
// ---------------------------------------------------------------------------
static IOSurfaceRef createMaderixSurface(size_t bytes) {
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (id)kIOSurfaceWidth:          @(bytes),
        (id)kIOSurfaceHeight:         @1,
        (id)kIOSurfaceBytesPerElement:@1,
        (id)kIOSurfaceBytesPerRow:    @(bytes),
        (id)kIOSurfaceAllocSize:      @(bytes),
        (id)kIOSurfacePixelFormat:    @0
    });
}

// ---------------------------------------------------------------------------
// PART 1: Direct IOSurface creation — verify maderix layout is preserved.
// Test sizes cover common ANE tensor byte-footprints (fp16 elements × 2).
// ---------------------------------------------------------------------------
static void part1_directCreation(void) {
    emit(@"");
    emit(@"--- Part 1: Direct Creation ---");

    // Sizes: 128  = 64 fp16 elements
    //        8192 = 4096 fp16
    //       16384 = 8192 fp16
    //       65536 = 32768 fp16
    size_t testSizes[] = {128, 8192, 16384, 65536};
    size_t nSizes = sizeof(testSizes) / sizeof(testSizes[0]);

    BOOL allMatch = YES;

    for (size_t i = 0; i < nSizes; i++) {
        size_t bytes = testSizes[i];
        emit(@"");
        emit(@"Surface (%zu bytes = %zu fp16 elements):", bytes, bytes / 2);

        IOSurfaceRef surf = createMaderixSurface(bytes);
        if (!surf) {
            emit(@"  ERROR: IOSurfaceCreate returned NULL for %zu bytes", bytes);
            allMatch = NO;
            continue;
        }

        NSDictionary *props = dumpSurface(surf, [NSString stringWithFormat:@"%zu B", bytes]);

        // Verify that IOSurface preserved the maderix layout exactly.
        BOOL widthOK   = IOSurfaceGetWidth(surf)          == bytes;
        BOOL heightOK  = IOSurfaceGetHeight(surf)         == 1;
        BOOL bpeOK     = IOSurfaceGetBytesPerElement(surf)== 1;
        BOOL bprOK     = IOSurfaceGetBytesPerRow(surf)    == bytes;
        BOOL pixFmtOK  = IOSurfaceGetPixelFormat(surf)    == 0;

        emit(@"  Layout match: width=%@ height=%@ bpe=%@ bpr=%@ pixFmt=%@",
             widthOK  ? @"YES" : @"NO",
             heightOK ? @"YES" : @"NO",
             bpeOK    ? @"YES" : @"NO",
             bprOK    ? @"YES" : @"NO",
             pixFmtOK ? @"YES" : @"NO");

        if (!(widthOK && heightOK && bpeOK && bprOK && pixFmtOK)) {
            allMatch = NO;
        }
        (void)props; // used for debug; also captured in dumpSurface output above

        CFRelease(surf);
    }

    emit(@"");
    emit(@"Part 1 result: maderix layout preserved = %@", allMatch ? @"YES" : @"NO");
}

// ---------------------------------------------------------------------------
// PART 2: Write / Read verification.
// Write known fp16 values (1.0 = 0x3C00) into an IOSurface, then read back.
// Also checks that the base address is page-aligned.
// ---------------------------------------------------------------------------
static void part2_writeReadVerification(void) {
    emit(@"");
    emit(@"--- Part 2: Write/Read Verification ---");

    const size_t N_ELEMENTS = 64;
    const size_t BYTES      = N_ELEMENTS * 2; // fp16 = 2 bytes/element
    const uint16_t FP16_ONE = 0x3C00;         // IEEE 754 half-precision 1.0

    IOSurfaceRef surf = createMaderixSurface(BYTES);
    if (!surf) {
        emit(@"  ERROR: Could not create surface (%zu bytes)", BYTES);
        return;
    }

    // ── Write phase ──────────────────────────────────────────────────────────
    emit(@"Write %zu fp16 values (1.0 = 0x%04X) into surface...", N_ELEMENTS, FP16_ONE);
    {
        uint32_t seed = 0;
        IOSurfaceLock(surf, 0, &seed);
        uint16_t *ptr = (uint16_t *)IOSurfaceGetBaseAddress(surf);
        for (size_t i = 0; i < N_ELEMENTS; i++) {
            ptr[i] = FP16_ONE;
        }
        IOSurfaceUnlock(surf, 0, &seed);
        emit(@"  Seed after write lock: %u", seed);
    }

    // ── Read-back phase ──────────────────────────────────────────────────────
    emit(@"Read back after lock/unlock cycle...");
    {
        uint32_t seed = 0;
        IOSurfaceLock(surf, kIOSurfaceLockReadOnly, &seed);
        void *base = IOSurfaceGetBaseAddress(surf);
        uint16_t *ptr = (uint16_t *)base;

        size_t mismatches = 0;
        for (size_t i = 0; i < N_ELEMENTS; i++) {
            if (ptr[i] != FP16_ONE) {
                mismatches++;
                if (mismatches <= 4) { // Print first few mismatches only
                    emit(@"  MISMATCH at [%zu]: got 0x%04X, expected 0x%04X",
                         i, ptr[i], FP16_ONE);
                }
            }
        }

        // Check page alignment.
        uintptr_t addr = (uintptr_t)base;
        vm_size_t pageSize = vm_page_size; // system page size (usually 16384 on Apple Silicon)
        BOOL pageAligned = (addr % pageSize) == 0;

        IOSurfaceUnlock(surf, kIOSurfaceLockReadOnly, &seed);

        emit(@"  Read back: %@",
             mismatches == 0 ? @"OK (all match)" :
             [NSString stringWithFormat:@"FAIL (%zu mismatches)", mismatches]);
        emit(@"  Memory alignment: page-aligned = %@ (addr=%p, pageSize=%zu)",
             pageAligned ? @"YES" : @"NO", (void *)addr, (size_t)pageSize);
    }

    CFRelease(surf);
}

// ---------------------------------------------------------------------------
// PART 3: _ANEIOSurfaceObject wrapping + ObjC runtime introspection.
// ---------------------------------------------------------------------------
static void part3_aneIOSurfaceObject(void) {
    emit(@"");
    emit(@"--- Part 3: ANEIOSurfaceObject ---");

    // Load the private framework.
    const char *fwPath =
        "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine";
    void *handle = dlopen(fwPath, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        emit(@"  ERROR: dlopen AppleNeuralEngine failed: %s", dlerror());
        return;
    }
    emit(@"  Loaded AppleNeuralEngine.framework");

    Class cls = NSClassFromString(@"_ANEIOSurfaceObject");
    if (!cls) {
        emit(@"  ERROR: _ANEIOSurfaceObject class not found");
        return;
    }
    emit(@"  Resolved class: %s", class_getName(cls));

    // ── List all instance methods ─────────────────────────────────────────
    emit(@"  Instance methods:");
    {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            const char *typeEnc = method_getTypeEncoding(methods[i]);
            emit(@"    - %s  (%s)", sel_getName(sel), typeEnc ? typeEnc : "?");
        }
        free(methods);
        if (count == 0) emit(@"    (none found)");
    }

    // ── List all class methods ────────────────────────────────────────────
    emit(@"  Class methods:");
    {
        unsigned int count = 0;
        Class metaCls = object_getClass((id)cls);
        Method *methods = class_copyMethodList(metaCls, &count);
        for (unsigned int i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            const char *typeEnc = method_getTypeEncoding(methods[i]);
            emit(@"    + %s  (%s)", sel_getName(sel), typeEnc ? typeEnc : "?");
        }
        free(methods);
        if (count == 0) emit(@"    (none found)");
    }

    // ── List declared properties ─────────────────────────────────────────
    emit(@"  Properties:");
    {
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            const char *name = property_getName(props[i]);
            const char *attrs = property_getAttributes(props[i]);
            emit(@"    %s  [%s]", name, attrs ? attrs : "?");
        }
        free(props);
        if (count == 0) emit(@"    (none found)");
    }

    // ── Wrap an actual IOSurface ──────────────────────────────────────────
    const size_t BYTES = 128; // 64 fp16 elements
    IOSurfaceRef rawSurf = createMaderixSurface(BYTES);
    if (!rawSurf) {
        emit(@"  ERROR: Could not create test IOSurface");
        return;
    }

    SEL wrapSel = @selector(objectWithIOSurface:);
    if (![cls respondsToSelector:wrapSel]) {
        emit(@"  ERROR: _ANEIOSurfaceObject does not respond to +objectWithIOSurface:");
        CFRelease(rawSurf);
        return;
    }

    id wrapped = ((id(*)(Class, SEL, IOSurfaceRef))objc_msgSend)(cls, wrapSel, rawSurf);
    if (!wrapped) {
        emit(@"  ERROR: +objectWithIOSurface: returned nil");
        CFRelease(rawSurf);
        return;
    }
    emit(@"  Wrapped object: %s @ %p", object_getClassName(wrapped), (void *)(__bridge void *)wrapped);

    // Attempt to read property values via KVC. Failures are non-fatal.
    emit(@"  Property values (via valueForKey:):");
    {
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *key = [NSString stringWithUTF8String:property_getName(props[i])];
            @try {
                id val = [wrapped valueForKey:key];
                emit(@"    %@ = %@", key, val);
            } @catch (NSException *ex) {
                emit(@"    %@ = <exception: %@>", key, ex.reason);
            }
        }
        free(props);
        if (count == 0) emit(@"    (no properties to query)");
    }

    // Verify the wrapped object still refers to the same surface dimensions
    // by extracting the IOSurface back if a getter exists.
    SEL getSurf = NSSelectorFromString(@"ioSurface");
    if ([wrapped respondsToSelector:getSurf]) {
        IOSurfaceRef recovered = (IOSurfaceRef)((CFTypeRef(*)(id, SEL))objc_msgSend)(wrapped, getSurf);
        if (recovered) {
            emit(@"  Recovered IOSurface from wrapper — properties:");
            dumpSurface(recovered, @"recovered");
            BOOL same = (IOSurfaceGetWidth(recovered) == BYTES &&
                         IOSurfaceGetHeight(recovered) == 1);
            emit(@"  Matches original layout: %@", same ? @"YES" : @"NO");
        }
    }

    CFRelease(rawSurf);
}

// ---------------------------------------------------------------------------
// Swizzled replacement for +[_ANEIOSurfaceObject objectWithIOSurface:].
// Records properties of every IOSurface passed through.
// The original IMP is stored here and called through to preserve behavior.
// ---------------------------------------------------------------------------
static IMP gOriginalObjectWithIOSurface = NULL;

static id swizzled_objectWithIOSurface(id self, SEL _cmd, IOSurfaceRef surf) {
    // Log the intercepted surface.
    if (surf && gObservedSurfaces) {
        size_t w  = IOSurfaceGetWidth(surf);
        size_t h  = IOSurfaceGetHeight(surf);
        size_t bpe= IOSurfaceGetBytesPerElement(surf);
        size_t bpr= IOSurfaceGetBytesPerRow(surf);
        size_t sz = IOSurfaceGetAllocSize(surf);
        OSType px = IOSurfaceGetPixelFormat(surf);
        uint32_t sid = IOSurfaceGetID(surf);

        @synchronized(gObservedSurfaces) {
            [gObservedSurfaces addObject:@{
                @"id":    @(sid),
                @"width": @(w),
                @"height":@(h),
                @"bpe":   @(bpe),
                @"bpr":   @(bpr),
                @"size":  @(sz),
                @"pixFmt":@(px),
            }];
        }
    }

    // Call the original implementation.
    return ((id(*)(id, SEL, IOSurfaceRef))gOriginalObjectWithIOSurface)(self, _cmd, surf);
}

// ---------------------------------------------------------------------------
// PART 4: CoreML inference with method swizzling to observe IOSurface flow.
// ---------------------------------------------------------------------------
static void part4_coreMLIntegration(void) {
    emit(@"");
    emit(@"--- Part 4: CoreML Integration ---");

    // ── Set up swizzle ───────────────────────────────────────────────────
    // Ensure AppleNeuralEngine is loaded (may already be from Part 3).
    dlopen("/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine",
           RTLD_NOW | RTLD_LOCAL);

    Class aneCls = NSClassFromString(@"_ANEIOSurfaceObject");
    if (!aneCls) {
        emit(@"  WARNING: _ANEIOSurfaceObject not found — skipping swizzle");
    } else {
        SEL targetSel = @selector(objectWithIOSurface:);
        // class method lives on the metaclass
        Method originalMethod = class_getClassMethod(aneCls, targetSel);
        if (!originalMethod) {
            emit(@"  WARNING: +objectWithIOSurface: method not found on _ANEIOSurfaceObject");
        } else {
            gOriginalObjectWithIOSurface = method_getImplementation(originalMethod);
            // Replace with our logging wrapper.
            method_setImplementation(originalMethod, (IMP)swizzled_objectWithIOSurface);
            emit(@"  Swizzle installed on +[_ANEIOSurfaceObject objectWithIOSurface:]");
        }
    }

    // ── Initialize observation list ──────────────────────────────────────
    gObservedSurfaces = [NSMutableArray array];

    // ── CoreML inference ─────────────────────────────────────────────────
    NSString *modelPath = @"stage1/model/minimal_ane.mlpackage";
    NSURL *modelURL = [NSURL fileURLWithPath:modelPath];

    // Check the model exists first.
    if (![[NSFileManager defaultManager] fileExistsAtPath:modelPath]) {
        emit(@"  WARNING: model not found at '%@' — skipping CoreML inference", modelPath);
        emit(@"  (Run from repo root, or adjust modelPath in source)");
        goto done_swizzle;
    }

    emit(@"  Compiling model: %@", modelPath);
    @autoreleasepool {
        NSError *error = nil;

        NSURL *compiledURL = [MLModel compileModelAtURL:modelURL error:&error];
        if (!compiledURL || error) {
            emit(@"  ERROR: Compile failed: %@", error.localizedDescription);
            goto done_swizzle;
        }
        emit(@"  Compiled to: %@", compiledURL.path);

        MLModelConfiguration *cfg = [[MLModelConfiguration alloc] init];
        cfg.computeUnits = MLComputeUnitsAll; // force ANE usage
        MLModel *model = [MLModel modelWithContentsOfURL:compiledURL
                                           configuration:cfg
                                                   error:&error];
        if (!model || error) {
            emit(@"  ERROR: Load failed: %@", error.localizedDescription);
            goto done_swizzle;
        }
        emit(@"  Model loaded (computeUnits=All)");

        // Build input: shape [1, 64], fp16, all 1.0
        NSArray<NSNumber *> *shape = @[@1, @64];
        MLMultiArray *inputArr = [[MLMultiArray alloc]
                                  initWithShape:shape
                                  dataType:MLMultiArrayDataTypeFloat16
                                  error:&error];
        if (!inputArr || error) {
            emit(@"  ERROR: MLMultiArray alloc failed: %@", error.localizedDescription);
            goto done_swizzle;
        }
        uint16_t *p = (uint16_t *)inputArr.dataPointer;
        for (NSInteger i = 0; i < inputArr.count; i++) p[i] = 0x3C00; // fp16 1.0

        MLDictionaryFeatureProvider *fp =
            [[MLDictionaryFeatureProvider alloc] initWithDictionary:@{@"x": inputArr}
                                                              error:&error];
        if (!fp || error) {
            emit(@"  ERROR: FeatureProvider failed: %@", error.localizedDescription);
            goto done_swizzle;
        }

        emit(@"  Running inference...");
        id<MLFeatureProvider> output = [model predictionFromFeatures:fp error:&error];
        if (!output || error) {
            emit(@"  ERROR: Inference failed: %@", error.localizedDescription);
            goto done_swizzle;
        }
        emit(@"  Inference succeeded");
    }

done_swizzle:
    // ── Restore original IMP to avoid leaking the swizzle ────────────────
    if (aneCls && gOriginalObjectWithIOSurface) {
        SEL targetSel = @selector(objectWithIOSurface:);
        Method m = class_getClassMethod(aneCls, targetSel);
        if (m) {
            method_setImplementation(m, gOriginalObjectWithIOSurface);
            emit(@"  Swizzle restored");
        }
    }

    // ── Report observed surfaces ─────────────────────────────────────────
    NSUInteger count = gObservedSurfaces.count;
    emit(@"");
    emit(@"  IOSurfaces observed during CoreML inference: %lu", (unsigned long)count);

    if (count == 0) {
        emit(@"  (No surfaces intercepted — CoreML may not use _ANEIOSurfaceObject "
             @"on this OS version, or the model ran on CPU/GPU)");
    } else {
        for (NSUInteger i = 0; i < count; i++) {
            NSDictionary *s = gObservedSurfaces[i];
            emit(@"  Surface %lu: id=%@ size=%@ width=%@ height=%@ "
                 @"bpe=%@ bpr=%@ pixFmt=%@",
                 (unsigned long)(i + 1),
                 s[@"id"], s[@"size"], s[@"width"], s[@"height"],
                 s[@"bpe"], s[@"bpr"], s[@"pixFmt"]);
        }
    }
}

// ---------------------------------------------------------------------------
// Summary: cross-check observations against the expected maderix layout.
// ---------------------------------------------------------------------------
static void printSummary(void) {
    emit(@"");
    emit(@"--- Summary ---");

    // Determine if maderix layout was confirmed from Part 4 observations.
    NSString *layoutVerdict = @"NOT TESTED (no surfaces intercepted)";
    if (gObservedSurfaces.count > 0) {
        BOOL allMatch = YES;
        for (NSDictionary *s in gObservedSurfaces) {
            size_t w  = [s[@"width"]  unsignedLongValue];
            size_t h  = [s[@"height"] unsignedLongValue];
            size_t bpe= [s[@"bpe"]   unsignedLongValue];
            OSType px = (OSType)[s[@"pixFmt"] unsignedLongValue];
            size_t sz = [s[@"size"]  unsignedLongValue];
            // maderix pattern: width==allocSize, height==1, bpe==1, pixFmt==0
            if (!(w == sz && h == 1 && bpe == 1 && px == 0)) {
                allMatch = NO;
                break;
            }
        }
        layoutVerdict = allMatch ? @"CONFIRMED" : @"DIFFERS";
    }

    emit(@"maderix layout (width=bytes, height=1, bpe=1, pixFmt=0): %@", layoutVerdict);
    emit(@"System page size: %u bytes", (unsigned)vm_page_size);
    emit(@"Surfaces observed during CoreML inference: %lu",
         (unsigned long)gObservedSurfaces.count);
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        gOutput = [NSMutableString string];
        gObservedSurfaces = [NSMutableArray array];

        emit(@"=== IOSurface Data Flow Analysis ===");
        emit(@"Date: %@", [NSDate date]);
        emit(@"System page size: %u bytes", (unsigned)vm_page_size);

        part1_directCreation();
        part2_writeReadVerification();
        part3_aneIOSurfaceObject();
        part4_coreMLIntegration();
        printSummary();

        // ── Write results to file ─────────────────────────────────────────
        NSString *outPath = @"stage3/results/iosurface_layout.txt";
        NSError *writeError = nil;
        BOOL ok = [gOutput writeToFile:outPath
                            atomically:YES
                              encoding:NSUTF8StringEncoding
                                 error:&writeError];
        if (ok) {
            printf("\nResults written to %s\n", [outPath UTF8String]);
        } else {
            fprintf(stderr, "WARNING: Could not write results to %s: %s\n",
                    [outPath UTF8String],
                    [writeError.localizedDescription UTF8String]);
        }
    }
    return 0;
}
