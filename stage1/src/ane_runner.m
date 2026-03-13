/*
 * ane_runner.m
 *
 * Loads a CoreML .mlpackage and runs inference, timing each phase.
 * Usage: ./ane_runner [path/to/model.mlpackage]
 */

#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>
#include <mach/mach_time.h>

static double machTimeToMs(uint64_t elapsed) {
    static mach_timebase_info_data_t info;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info(&info);
    });
    return (double)elapsed * info.numer / info.denom / 1e6;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *modelPath;
        if (argc > 1) {
            modelPath = [NSString stringWithUTF8String:argv[1]];
        } else {
            modelPath = @"stage1/model/minimal_ane.mlpackage";
        }

        NSURL *modelURL = [NSURL fileURLWithPath:modelPath];
        NSLog(@"Model path: %@", modelPath);

        // ── Compile ───────────────────────────────────────────────────────────
        NSLog(@"Compiling model...");
        NSError *error = nil;
        uint64_t t0 = mach_absolute_time();

        NSURL *compiledURL = [MLModel compileModelAtURL:modelURL error:&error];

        uint64_t t1 = mach_absolute_time();
        if (error || !compiledURL) {
            NSLog(@"ERROR: Compile failed: %@", error.localizedDescription);
            return 1;
        }
        NSLog(@"Compile time: %.2f ms", machTimeToMs(t1 - t0));
        NSLog(@"Compiled model: %@", compiledURL.path);

        // ── Load ──────────────────────────────────────────────────────────────
        NSLog(@"Loading model (computeUnits=All)...");
        MLModelConfiguration *config = [[MLModelConfiguration alloc] init];
        config.computeUnits = MLComputeUnitsAll;

        uint64_t t2 = mach_absolute_time();

        MLModel *model = [MLModel modelWithContentsOfURL:compiledURL
                                           configuration:config
                                                   error:&error];

        uint64_t t3 = mach_absolute_time();
        if (error || !model) {
            NSLog(@"ERROR: Load failed: %@", error.localizedDescription);
            return 1;
        }
        NSLog(@"Load time: %.2f ms", machTimeToMs(t3 - t2));

        // ── Build input ───────────────────────────────────────────────────────
        NSArray<NSNumber *> *shape = @[@1, @64];
        MLMultiArray *inputArray = [[MLMultiArray alloc]
                                    initWithShape:shape
                                    dataType:MLMultiArrayDataTypeFloat16
                                    error:&error];
        if (error || !inputArray) {
            NSLog(@"ERROR: Failed to create MLMultiArray: %@", error.localizedDescription);
            return 1;
        }

        // Fill with 1.0 (stored as Float16 bit pattern)
        uint16_t one_f16 = 0x3C00; // IEEE 754 half-precision 1.0
        uint16_t *ptr = (uint16_t *)inputArray.dataPointer;
        NSInteger count = inputArray.count;
        for (NSInteger i = 0; i < count; i++) {
            ptr[i] = one_f16;
        }

        NSDictionary<NSString *, MLMultiArray *> *featureDict = @{@"x": inputArray};
        MLDictionaryFeatureProvider *featureProvider =
            [[MLDictionaryFeatureProvider alloc] initWithDictionary:featureDict
                                                              error:&error];
        if (error || !featureProvider) {
            NSLog(@"ERROR: Failed to create feature provider: %@", error.localizedDescription);
            return 1;
        }

        // ── Inference ─────────────────────────────────────────────────────────
        NSLog(@"Running inference...");
        uint64_t t4 = mach_absolute_time();

        id<MLFeatureProvider> output = [model predictionFromFeatures:featureProvider
                                                               error:&error];

        uint64_t t5 = mach_absolute_time();
        if (error || !output) {
            NSLog(@"ERROR: Inference failed: %@", error.localizedDescription);
            return 1;
        }
        NSLog(@"Inference time: %.2f ms", machTimeToMs(t5 - t4));

        // ── Summary ───────────────────────────────────────────────────────────
        NSLog(@"SUCCESS");
        NSLog(@"  compile : %.2f ms", machTimeToMs(t1 - t0));
        NSLog(@"  load    : %.2f ms", machTimeToMs(t3 - t2));
        NSLog(@"  infer   : %.2f ms", machTimeToMs(t5 - t4));
        NSLog(@"  total   : %.2f ms", machTimeToMs(t5 - t0));

        NSArray<NSString *> *featureNames = output.featureNames.allObjects;
        NSLog(@"Output features: %@", featureNames);
    }
    return 0;
}
