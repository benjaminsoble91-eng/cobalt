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

// Any OS-applicability check: say yes — EXCEPT for Apple Watch app bundles. Those keep the real
// check; if we said yes, installd on iOS 15 tries to validate a newer-format watch app it doesn't
// understand ("WatchKit 2.0 app ... does not have a WKWatchKitApp key", error 92) and rejects
// the whole install. With the real answer it just skips the watch part, like AppStoreTroller does.
//
// One forwarder serves every check: they all take only pointer/integer args (version strings,
// an integer, NSError **), so passing four argument registers through to the original is safe
// on arm64 whatever the real arity is.
static NSMutableDictionary<NSString *, NSValue *> *gOrigOS;   // "Class -sel" -> original IMP

static BOOL IsWatchBundle(id bundle) {
    @try {
        if ([bundle respondsToSelector:@selector(isWatchApp)] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(bundle, @selector(isWatchApp))) return YES;
        id url = [bundle respondsToSelector:@selector(bundleURL)] ? [bundle valueForKey:@"bundleURL"] : nil;
        NSString *path = [url isKindOfClass:NSURL.class] ? [url path] : nil;
        if ([path containsString:@"/Watch/"] || [path hasSuffix:@"/Watch"]) return YES;
    } @catch (__unused id e) {}
    return NO;
}

static NSString *BundlePath(id bundle) {
    @try {
        id url = [bundle respondsToSelector:@selector(bundleURL)] ? [bundle valueForKey:@"bundleURL"] : nil;
        return [url isKindOfClass:NSURL.class] ? [url path] : nil;
    } @catch (__unused id e) { return nil; }
}

// iOS 15 can't install a newer-format Apple Watch app (it has no watchOS 10 to compare against),
// and an iPad can't use one anyway. When installd checks the main app in its temporary staging
// copy, take the Watch folder out of that copy before installd ever looks at it.
static void StripWatchFromStaging(id bundle) {
    NSString *p = BundlePath(bundle);
    if (![p containsString:@"installd.staging"] || ![p hasSuffix:@".app"] ||
        ![p.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:@"Payload"]) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in @[ @"Watch", @"com.apple.WatchPlaceholder" ]) {
        NSString *w = [p stringByAppendingPathComponent:dir];
        if (![fm fileExistsAtPath:w]) continue;
        NSError *e = nil;
        BOOL ok = [fm removeItemAtPath:w error:&e];
        HLog(@"%@ %@ from %@%@", ok ? @"removed" : @"couldn't remove", dir, p.lastPathComponent, ok ? @"" : [@": " stringByAppendingString:e.localizedDescription]);
    }
}

static BOOL Shelf_osCheck(id self, SEL _cmd, void *a, void *b, void *c, void *d) {
    if (!IsWatchBundle(self)) StripWatchFromStaging(self);
    if (IsWatchBundle(self)) {
        IMP orig = NULL;
        for (Class k = object_getClass(self); k && !orig; k = class_getSuperclass(k))
            orig = [gOrigOS[[NSString stringWithFormat:@"%@ -%@", NSStringFromClass(k), NSStringFromSelector(_cmd)]] pointerValue];
        static int wl = 0;
        if (wl++ < 10) HLog(@"watch bundle: real -%@", NSStringFromSelector(_cmd));
        if (orig) return ((BOOL (*)(id, SEL, void *, void *, void *, void *))orig)(self, _cmd, a, b, c, d);
    }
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
            if (!gOrigOS) gOrigOS = [NSMutableDictionary dictionary];
            IMP orig = method_setImplementation(ms[i], (IMP)Shelf_osCheck);
            gOrigOS[[NSString stringWithFormat:@"%@ -%@", NSStringFromClass(cls), name]] = [NSValue valueWithPointer:(void *)orig];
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

#pragma mark - diagnostics: who rejects an install?

// Logs install/store errors with the method that created them, so a block we don't catch yet
// shows up in View Log with its exact name.
static IMP gOrigErrInit;
static id Shelf_errInit(NSError *self, SEL _cmd, NSString *domain, NSInteger code, NSDictionary *info) {
    static int count = 0;
    if (count < 40 && domain && ([domain containsString:@"MIInstaller"] || [domain containsString:@"ASD"] ||
                                 [domain containsString:@"SSError"] || [domain containsString:@"Install"])) {
        count++;
        NSString *desc = info[NSLocalizedDescriptionKey] ?: info[@"NSLocalizedFailureReason"] ?: @"";
        NSArray *stack = [NSThread callStackSymbols];
        NSMutableArray *frames = [NSMutableArray array];
        for (NSUInteger i = 1; i < stack.count && frames.count < 6; i++) {
            NSString *f = stack[i];
            NSRange r = [f rangeOfString:@"[" ];
            [frames addObject:r.location != NSNotFound ? [f substringFromIndex:r.location] : [f substringFromIndex:MIN((NSUInteger)52, f.length)]];
        }
        HLog(@"error %@ %ld: %@\n    via %@", domain, (long)code, desc, [frames componentsJoinedByString:@"\n    via "]);
    }
    return ((id (*)(id, SEL, NSString *, NSInteger, NSDictionary *))gOrigErrInit)(self, _cmd, domain, code, info);
}

static void ListVersionMethods(void) {
    for (NSString *name in @[ @"MIBundle", @"MIExecutableBundle", @"MIAppBundle", @"MIInstallableBundle" ]) {
        Class c = NSClassFromString(name); if (!c) continue;
        unsigned n = 0; Method *ms = class_copyMethodList(c, &n);
        NSMutableArray *hits = [NSMutableArray array];
        for (unsigned i = 0; i < n; i++) {
            NSString *sel = NSStringFromSelector(method_getName(ms[i]));
            if ([sel rangeOfString:@"OSVersion" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [sel rangeOfString:@"Applicable" options:NSCaseInsensitiveSearch].location != NSNotFound) [hits addObject:sel];
        }
        free(ms);
        if (hits.count) HLog(@"%@ version methods: %@", name, [hits componentsJoinedByString:@", "]);
        // also note watch-related methods, in case the Watch app needs handling elsewhere
        ms = class_copyMethodList(c, &n); NSMutableArray *w = [NSMutableArray array];
        for (unsigned i = 0; i < n; i++) {
            NSString *sel = NSStringFromSelector(method_getName(ms[i]));
            if ([sel rangeOfString:@"watch" options:NSCaseInsensitiveSearch].location != NSNotFound) [w addObject:sel];
        }
        free(ms);
        if (w.count) HLog(@"%@ watch methods: %@", name, [w componentsJoinedByString:@", "]);
    }
}

#pragma mark -

__attribute__((constructor)) static void ShelfHooksInit(void) {
    @autoreleasepool {
        gProc = NSProcessInfo.processInfo.processName;
        gSpoof = SpoofVersion();
        Method em = class_getInstanceMethod(NSError.class, @selector(initWithDomain:code:userInfo:));
        if (em) gOrigErrInit = method_setImplementation(em, (IMP)Shelf_errInit);
        if ([gProc isEqualToString:@"installd"]) {
            TryHookInstalld();
            if (!gInstalldHooked) {
                HLog(@"MIBundle not loaded yet, waiting for it");
                _dyld_register_func_for_add_image(ImageAdded); // fires for already-loaded images too
            }
            HLog(@"active (OS checks %@)", gInstalldHooked ? @"hooked" : @"pending");
            ListVersionMethods();
        } else {
            Method m = class_getInstanceMethod(NSMutableURLRequest.class, @selector(setValue:forHTTPHeaderField:));
            if (m) gOrigSetHeader = method_setImplementation(m, (IMP)Shelf_setValue);
            HLog(@"active (buy spoof iOS %@)", gSpoof);
        }
    }
}
