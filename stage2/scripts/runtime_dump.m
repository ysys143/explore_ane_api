// runtime_dump.m - ObjC runtime metadata extraction
// Build: clang -fobjc-arc -framework Foundation -isysroot $(xcrun --show-sdk-path) -lobjc stage2/scripts/runtime_dump.m -o stage2/runtime_dump
// Usage: ./runtime_dump [framework_path ...]
// Default: loads ANE-related private frameworks

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

void dumpClassInfo(Class cls) {
    const char *className = class_getName(cls);
    printf("\n@interface %s", className);

    // Superclass
    Class superclass = class_getSuperclass(cls);
    if (superclass) {
        printf(" : %s", class_getName(superclass));
    }
    printf("\n");

    // Instance methods
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(cls, &methodCount);
    if (methodCount > 0) {
        printf("// Instance methods (%u)\n", methodCount);
        for (unsigned int i = 0; i < methodCount; i++) {
            SEL sel = method_getName(methods[i]);
            const char *typeEncoding = method_getTypeEncoding(methods[i]);
            printf("- (%s) %s\n", typeEncoding ?: "?", sel_getName(sel));
        }
    }
    free(methods);

    // Class methods
    Class metaClass = object_getClass((id)cls);
    methods = class_copyMethodList(metaClass, &methodCount);
    if (methodCount > 0) {
        printf("// Class methods (%u)\n", methodCount);
        for (unsigned int i = 0; i < methodCount; i++) {
            SEL sel = method_getName(methods[i]);
            const char *typeEncoding = method_getTypeEncoding(methods[i]);
            printf("+ (%s) %s\n", typeEncoding ?: "?", sel_getName(sel));
        }
    }
    free(methods);

    // Properties
    unsigned int propCount = 0;
    objc_property_t *props = class_copyPropertyList(cls, &propCount);
    if (propCount > 0) {
        printf("// Properties (%u)\n", propCount);
        for (unsigned int i = 0; i < propCount; i++) {
            const char *name = property_getName(props[i]);
            const char *attrs = property_getAttributes(props[i]);
            printf("@property %s; // %s\n", name, attrs ?: "");
        }
    }
    free(props);

    // Protocols
    unsigned int protoCount = 0;
    Protocol * __unsafe_unretained *protocols = class_copyProtocolList(cls, &protoCount);
    if (protoCount > 0) {
        printf("// Protocols (%u)\n", protoCount);
        for (unsigned int i = 0; i < protoCount; i++) {
            printf("// <protocol> %s\n", protocol_getName(protocols[i]));
        }
    }
    free(protocols);

    printf("@end\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // Default frameworks to load
        NSArray *defaultFrameworks = @[
            @"/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine",
            @"/System/Library/PrivateFrameworks/ANECompiler.framework/ANECompiler",
            @"/System/Library/PrivateFrameworks/ANEServices.framework/ANEServices",
            @"/System/Library/PrivateFrameworks/Espresso.framework/Espresso",
        ];

        NSMutableArray *frameworks = [NSMutableArray array];
        if (argc > 1) {
            for (int i = 1; i < argc; i++) {
                [frameworks addObject:[NSString stringWithUTF8String:argv[i]]];
            }
        } else {
            [frameworks addObjectsFromArray:defaultFrameworks];
        }

        // Load each framework
        for (NSString *fwPath in frameworks) {
            fprintf(stderr, "Loading: %s\n", [fwPath UTF8String]);
            void *handle = dlopen([fwPath UTF8String], RTLD_NOW);
            if (!handle) {
                fprintf(stderr, "  FAILED: %s\n", dlerror());
                continue;
            }
            fprintf(stderr, "  OK\n");
        }

        // Dump all loaded classes
        printf("// ==========================================\n");
        printf("// ObjC Runtime Dump\n");
        printf("// ==========================================\n\n");

        unsigned int classCount = 0;
        Class *classes = objc_copyClassList(&classCount);

        // Filter for ANE-related classes
        NSArray *prefixes = @[@"ANE", @"_ANE", @"Espresso", @"ML", @"MIL"];
        int dumpedCount = 0;

        for (unsigned int i = 0; i < classCount; i++) {
            NSString *name = [NSString stringWithUTF8String:class_getName(classes[i])];
            for (NSString *prefix in prefixes) {
                if ([name hasPrefix:prefix]) {
                    dumpClassInfo(classes[i]);
                    dumpedCount++;
                    break;
                }
            }
        }

        free(classes);
        fprintf(stderr, "\nDumped %d ANE-related classes out of %u total\n", dumpedCount, classCount);
    }
    return 0;
}
