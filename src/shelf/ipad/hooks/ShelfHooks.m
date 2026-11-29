// ShelfHooks — injected into appstored / itunesstored / installd by Dopamine (ElleKit).
// 1. App Store buy requests claim a newer iOS, so apps that need iOS 16+ are offered.
// 2. installd's minimum-OS checks always pass, so those apps install.
//
// installd's check has had different names across iOS versions, so instead of guessing one,
// every MIBundle method that decides "is this OS new enough" is caught. If MIBundle isn't
// loaded yet when we start, we wait for it with a dyld image callback.
// Everything we do is written to /var/tmp/shelfhooks.log (shown in Settings > Shelf > View Log).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <mach-o/dyld.h>

static NSString *gSpoof = @"99.0";
static NSString *gProc;

static void HLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void HLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[%@ %d] %@\n", gProc, getpid(), m];
    FILE *f = fopen("/var/tmp/shelfhooks.log", "a");
    if (f) { fputs(line.UTF8String, f); fclose(f); }
    NSLog(@"[ShelfHooks] %@", m);
}

static NSString *SpoofVersion(void) {
    NSDictionary *p = [NSDictionary dictionaryWithContentsOfFile:@"/var/jb/var/mobile/Library/Shelf/hooks.plist"];
    NSString *v = p[@"spoofVersion"];
    return [v isKindOfClass:NSString.class] && v.length ? v : @"99.0";
}

#pragma mark - appstored / itunesstored

static IMP gOrigSetHeader;
static void Shelf_setValue(NSMutableURLRequest *self, SEL _cmd, NSString *value, NSString *field) {
    if (value && [field caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame &&
        [self.URL.absoluteString containsString:@"/buyProduct"]) {
        value = [value stringByReplacingOccurrencesOfString:@"iOS/[0-9.]+"
                                                 withString:[@"iOS/" stringByAppendingString:gSpoof]
                                                    options:NSRegularExpressionSearch
                                                      range:NSMakeRange(0, value.length)];
        static dispatch_once_t once; dispatch_once(&once, ^{ HLog(@"buy request spoofed to iOS %@", gSpoof); });
    }
    ((void (*)(id, SEL, NSString *, NSString *))gOrigSetHeader)(self, _cmd, value, field);
}

#pragma mark - installd

// Any OS-applicability check: say yes. Extra arguments (version strings, NSError **) are ignored,
// which is safe on arm64; we leave *error untouched because we return YES.
static BOOL Shelf_yes(id self, SEL _cmd) {
    static int logged = 0;
    if (logged++ < 20) HLog(@"allowed -%@", NSStringFromSelector(_cmd));
    return YES;
}

static BOOL IsOSCheck(NSString *sel) {
    NSString *s = sel.lowercaseString;
    if (![s hasPrefix:@"is"] && ![s hasPrefix:@"_is"]) return NO;
    // e.g. isApplicableToCurrentOSVersionWithError:, isApplicableToOSVersion:error:,
    //      _isMinimumOSVersion:applicableToOSVersion:requiredOS:error:, isApplicableToCurrentDeviceFamilyWithError: is NOT touched
    return ([s containsString:@"applicabletocurrentosversion"] ||
            [s containsString:@"applicabletoosversion"] ||
            [s containsString:@"minimumosversion"]) && [s hasSuffix:@"error:"];
}

static BOOL gInstalldHooked;

static void HookInstalldClass(Class cls) {
    unsigned n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        const char *types = method_getTypeEncoding(ms[i]);
        BOOL returnsBool = types && (types[0] == 'B' || types[0] == 'c');
        if (IsOSCheck(name) && returnsBool) {
            method_setImplementation(ms[i], (IMP)Shelf_yes);
            HLog(@"hooked %@ -%@", NSStringFromClass(cls), name);
            gInstalldHooked = YES;
        }
    }
    free(ms);
}

static void TryHookInstalld(void) {
    if (gInstalldHooked) return;
    for (NSString *name in @[ @"MIBundle", @"MIExecutableBundle", @"MIAppBundle" ]) {
        Class c = NSClassFromString(name);
        if (c) HookInstalldClass(c);
    }
}

static void ImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (!gInstalldHooked) TryHookInstalld();
}

#pragma mark -

__attribute__((constructor)) static void ShelfHooksInit(void) {
    @autoreleasepool {
        gProc = NSProcessInfo.processInfo.processName;
        gSpoof = SpoofVersion();
        if ([gProc isEqualToString:@"installd"]) {
            TryHookInstalld();
            if (!gInstalldHooked) {
                HLog(@"MIBundle not loaded yet, waiting for it");
                _dyld_register_func_for_add_image(ImageAdded); // fires for already-loaded images too
            }
            HLog(@"active (OS checks %@)", gInstalldHooked ? @"hooked" : @"pending");
        } else {
            Method m = class_getInstanceMethod(NSMutableURLRequest.class, @selector(setValue:forHTTPHeaderField:));
            if (m) gOrigSetHeader = method_setImplementation(m, (IMP)Shelf_setValue);
            HLog(@"active (buy spoof iOS %@)", gSpoof);
        }
    }
}
