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
#include <os/lock.h>
#include <errno.h>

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
    // FIX: a nil field made [nil caseInsensitiveCompare:] return 0 == NSOrderedSame, and a non-string
    // value would crash in stringByReplacing… inside appstored. Only touch real string pairs.
    if ([value isKindOfClass:NSString.class] && [field isKindOfClass:NSString.class] &&
        [field caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame &&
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
// One forwarder body serves every check: they all take only pointer/integer args (version strings,
// an integer, NSError **), so passing four argument registers through to the original is safe
// on arm64 (HookInstalldClass refuses anything with >4 args or float/struct args).
//
// FIX: each hooked method now gets its own block IMP that captures *its own* original. The old
// single IMP looked the original up in a shared dictionary starting from the object's dynamic
// class, so a subclass original that calls [super sameCheck] landed back in the forwarder, which
// found the subclass original again -> infinite recursion (installd stack overflow) for watch
// bundles. It also removes the unsynchronised gOrigOS dictionary read from installd's threads.

static BOOL IsWatchBundle(id bundle) {
    @try {
        if ([bundle respondsToSelector:@selector(isWatchApp)] &&
            ((BOOL (*)(id, SEL))objc_msgSend)(bundle, @selector(isWatchApp))) return YES;
        id url = [bundle respondsToSelector:@selector(bundleURL)] ? [bundle valueForKey:@"bundleURL"] : nil;
        NSString *path = [url isKindOfClass:NSURL.class] ? [url path] : nil;
        if ([path containsString:@"/Watch/"] || [path hasSuffix:@"/Watch"] ||
            [path containsString:@"WatchPlaceholder"]) return YES;
    } @catch (__unused id e) {}
    return NO;
}

// We leave the main app exactly as Apple signed it. installd sees the App Store's real Watch
// placeholder (hiding it fails the install, see IsWatchNuller), and IsWatchKind makes it read the
// placeholder as an extensionless Watch app, so it no longer demands a WatchKit extension or a
// WKWatchKitApp key (errors 92/96). Watch validation methods are neutered as a backstop.

static BOOL Shelf_osCheck(id self, SEL _cmd, IMP orig, void *a, void *b, void *c, void *d) {
    // The main app's OS check is forced YES (so an iOS-27 app installs on iOS 15). A real Apple
    // Watch bundle keeps its real answer, so installd marks it not-applicable and skips it rather
    // than trying to install a watchOS-10 app this device can't run.
    // Force every applicability check to pass, for the main app AND the Watch bundle. We used to
    // keep the real answer for Watch bundles, but that made installd half-accept a watch app:
    // applicable enough to expect its executables, not applicable enough to install it, so it
    // failed with "is not expected to contain watch app executables" / "No WatchKit 2.0
    // placeholder found" (both MIInstallerErrorDomain 85, seen on Twitter/Tweetie2). Saying yes
    // to the Watch bundle's OS *and* device-family/capability checks makes installd accept the
    // whole bundle; the watch app just rides along unused, and watch validation is neutered below
    // so the old "Have 8.9999; need 10.0" (error 92) can't come back.
    (void)orig; (void)a; (void)b; (void)c; (void)d;
    static int logged = 0;
    if (logged++ < 30) HLog(@"allowed -%@%@", NSStringFromSelector(_cmd), IsWatchBundle(self) ? @" (watch)" : @"");
    return YES;
}

static BOOL IsOSCheck(NSString *sel) {
    NSString *s = sel.lowercaseString;
    if (![s hasPrefix:@"is"] && ![s hasPrefix:@"_is"]) return NO;
    // OS-version checks AND device-family/capability checks. The device-family/capability ones used
    // to be left alone, but a watch app fails them on an iPad (no watch hardware), and that partial
    // failure is exactly what produced the error-85 mismatch above, so we force them too. For the
    // main app these were already passing (it's a real iPad app), so forcing them changes nothing.
    // Matches: isApplicableToCurrentOSVersionWithError:, isApplicableToOSVersion:error:,
    //   _isMinimumOSVersion:applicableToOSVersion:requiredOS:error:,
    //   isApplicableToCurrentDeviceFamilyWithError:, isApplicableToCurrentDeviceCapabilitiesWithError:
    return ([s containsString:@"applicabletocurrentosversion"] ||
            [s containsString:@"applicabletoosversion"] ||
            [s containsString:@"minimumosversion"] ||
            [s containsString:@"applicabletocurrentdevicefamily"] ||
            [s containsString:@"applicabletocurrentdevicecapabilities"]) && [s hasSuffix:@"error:"];
}

// installd's Apple-Watch validation/verification methods. iOS 15 can't make sense of a newer
// WatchKit app (the "Have 8.9999; need 10.0" version failure, error 92, and friends) and the iPad
// can't run one anyway, so we force every one of these to succeed. They're all watch-scoped — the
// main app's own resource/signature validation (_validateBundle:validatingResources:...) has no
// "watch" in its name and is left completely alone, so the main app still passes its real checks.
static BOOL IsWatchValidation(NSString *sel) {
    NSString *s = sel.lowercaseString;
    if (![s containsString:@"watch"] || ![s hasSuffix:@"error:"]) return NO;
    return [s containsString:@"valid"] || [s containsString:@"verif"] || [s containsString:@"allowed"];
}

// installd's whole-bundle resource/signature validation. PatchWatchPlists edits the Watch app's
// Info.plist in the staging copy, which breaks the main app's code-signature seal; this method is
// what would then fail the install with MIInstallerErrorDomain 13 ("a signed resource has been
// added, modified, or deleted"). Forcing it to pass lets the patched bundle install. We only
// decrypt these apps, never run them, so skipping installd's resource seal check is harmless here.
static BOOL IsResourceValidation(NSString *sel) {
    return [sel.lowercaseString hasPrefix:@"_validatebundle:validatingresources:"];
}

// installd's accessors/discovery for the embedded Watch app. Forcing these to return empty
// (nil for object results, NO for BOOL results) makes installd believe the app has no watch
// content, so it never runs the watch-install checks that fail on a modern watch app
// (MIInstallerErrorDomain 85 "no placeholder", 92 "not a WatchKit 2 app", 96 "no extension").
//
// DISABLED in 1.7.7. Device testing (1.7.2-1.7.6) showed installd won't accept "no watch app"
// from these getters whenever a Watch placeholder exists on disk: a bare nil failed with
// MIInstallerErrorDomain 1, and nil + ENOENT failed quietly with our own POSIX error. installd
// gets the real placeholder bundle again; IsWatchKind below makes it acceptable instead.
static BOOL IsWatchNuller(NSString *sel) {
    (void)sel;
    return NO;
}

// installd classifies a Watch app as extension-based (WatchKit 2: needs a WatchKit extension and
// WKWatchKitApp=true) or extensionless (single-target, WKApplication=true). The App Store's iPad
// placeholder for a modern single-target Watch app (Spotify) has neither key, so iOS 15 treated it
// as extension-based and failed: error 92 "does not have a WKWatchKitApp or WKApplication key",
// then (with WKWatchKitApp patched in) error 96 "No WatchKit extension found". For WATCH bundles
// only, we answer "extensionless": isExtensionlessWatchKitApp -> YES, isExtensionBasedWatchKitApp
// -> NO. Every other bundle (including the main app) gets installd's real answer.
static int IsWatchKind(NSString *sel) {      // 1 = force YES, -1 = force NO, 0 = not ours
    NSString *s = sel.lowercaseString;
    if ([s isEqualToString:@"isextensionlesswatchkitapp"]) return 1;
    if ([s isEqualToString:@"isextensionbasedwatchkitapp"]) return -1;
    return 0;
}

static BOOL gInstalldHooked;
static os_unfair_lock gHookLock = OS_UNFAIR_LOCK_INIT;

// only integer/pointer/object args fit the 4-register pass-through
static BOOL ArgsFitForwarder(Method m) {
    unsigned n = method_getNumberOfArguments(m);
    if (n > 6) return NO;                                  // self, _cmd + at most 4
    for (unsigned i = 2; i < n; i++) {
        char t[64] = {0}; method_getArgumentType(m, i, t, sizeof t);
        const char *p = t; while (*p && strchr("rnNoORV", *p)) p++;   // skip qualifiers
        if (!*p || strchr("fd{([", *p)) return NO;          // float/double/struct/union/array
    }
    return YES;
}

// Force one watch validation method to pass. We don't call the original and don't read any args,
// so the block needs no forwarder: imp_implementationWithBlock hands it (self, <args>) with _cmd
// dropped, and ignoring the trailing args is safe on arm64. The NSError** out param is left as the
// caller set it (nil) — callers only read it when the result is NO.
static void HookWatchValidationPass(Class cls, Method m) {
    SEL sel = method_getName(m);
    IMP imp = imp_implementationWithBlock(^BOOL(__unused id self) {
        static int wv = 0;
        if (wv++ < 20) HLog(@"watch-validation forced pass -%@", NSStringFromSelector(sel));
        return YES;
    });
    method_setImplementation(m, imp);
    HLog(@"hooked (pass) %@ -%@", NSStringFromClass(cls), NSStringFromSelector(sel));
    __atomic_store_n(&gInstalldHooked, YES, __ATOMIC_RELEASE);
}

// Install the IsWatchKind override on one method (see IsWatchKind above).
static void HookWatchKind(Class cls, Method m) {
    NSString *name = NSStringFromSelector(method_getName(m));
    SEL sel = method_getName(m);
    BOOL forced = IsWatchKind(name) > 0;
    __block IMP orig = NULL;
    IMP imp = imp_implementationWithBlock(^BOOL(id self) {
        // Reentrancy guard: IsWatchBundle asks the bundle -isWatchApp, which may itself call
        // these very methods. Nested calls just get installd's real answer.
        static __thread int inKind = 0;
        if (inKind) return ((BOOL (*)(id, SEL))orig)(self, sel);
        inKind = 1;
        BOOL watch = IsWatchBundle(self);
        inKind = 0;
        if (!watch) return ((BOOL (*)(id, SEL))orig)(self, sel);
        static int wk = 0;
        if (wk++ < 20) HLog(@"watch-kind -> %@ -%@", forced ? @"YES" : @"NO", NSStringFromSelector(sel));
        return forced;
    });
    orig = method_getImplementation(m);                  // set before installing so callers never see NULL
    orig = method_setImplementation(m, imp);
    HLog(@"hooked (watch-kind) %@ -%@", NSStringFromClass(cls), name);
    __atomic_store_n(&gInstalldHooked, YES, __ATOMIC_RELEASE);
}

static void HookInstalldClass(Class cls) {
    unsigned n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        const char *types = method_getTypeEncoding(ms[i]);
        BOOL returnsBool = types && (types[0] == 'B' || types[0] == 'c');
        if (IsOSCheck(name) && returnsBool) {
            if (!ArgsFitForwarder(ms[i])) { HLog(@"skipped %@ -%@ (args don't fit forwarder)", NSStringFromClass(cls), name); continue; }
            SEL sel = method_getName(ms[i]);
            __block IMP orig = NULL;
            // block IMP: x0=block, x1=self, x2..x5 = the method's args (the _cmd slot is dropped)
            IMP imp = imp_implementationWithBlock(^BOOL(id self, void *a, void *b, void *c, void *d) {
                return Shelf_osCheck(self, sel, orig, a, b, c, d);
            });
            orig = method_getImplementation(ms[i]);          // set before installing so callers never see NULL
            orig = method_setImplementation(ms[i], imp);
            HLog(@"hooked %@ -%@", NSStringFromClass(cls), name);
            __atomic_store_n(&gInstalldHooked, YES, __ATOMIC_RELEASE);
        } else if (IsWatchValidation(name) && returnsBool) {
            HookWatchValidationPass(cls, ms[i]);
        } else if (IsWatchKind(name) && returnsBool && method_getNumberOfArguments(ms[i]) == 2) {
            HookWatchKind(cls, ms[i]);
        } else if (IsWatchNuller(name)) {
            // Return empty so installd sees no watch app. Object-returning accessors get nil;
            // BOOL-returning ones get NO.
            //
            // 1.7.2 returned a bare nil from the getters that take an NSError** too
            // (watchKitV2AppBundleWithError:, watchKitAppBundleForWKVersionOrEarlier:error:,
            // _discoverWatchAppBundleAsPlaceholder:error:). By Cocoa convention nil + no error
            // means "failed, reason unknown", and installd aborted with MIInstallerErrorDomain 1
            // "No error was specified but the operation failed". When an app genuinely has no
            // Watch/ folder these getters come back nil with a "no such file" (ENOENT) error that
            // callers treat as "no watch app", so we now hand back exactly that.
            //
            // (1.7.4 also called the real method first to log its answer. That diagnostic held the
            // callee's autoreleased NSError in a __strong local and over-released it, crashing
            // installd in objc_autoreleasePoolPop; it could also let discovery cache the watch app
            // on the bundle. It's gone: the stub never calls the original.)
            SEL sel = method_getName(ms[i]);
            unsigned nargs = method_getNumberOfArguments(ms[i]);      // self, _cmd + method args
            BOOL hasErrOut = [name hasSuffix:@"error:"] || [name hasSuffix:@"Error:"];
            unsigned errIdx = hasErrOut ? nargs - 3 : 0;               // 0-based index among method args
            IMP imp;
            if (returnsBool) {
                imp = imp_implementationWithBlock(^BOOL(__unused id self) {
                    static int wn = 0; if (wn++ < 20) HLog(@"watch-nuller -> NO -%@", NSStringFromSelector(sel));
                    return NO;
                });
            } else if (types && types[0] == '@') {
                imp = imp_implementationWithBlock(^id(__unused id self, void *a, void *b, void *c, void *d) {
                    static int wn = 0;
                    void *args[4] = { a, b, c, d };
                    if (hasErrOut && errIdx < 4 && args[errIdx]) {
                        *(NSError * __autoreleasing *)args[errIdx] =
                            [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOENT userInfo:nil];
                    }
                    if (wn++ < 20) HLog(@"watch-nuller -> nil%@ -%@", hasErrOut ? @" + ENOENT" : @"", NSStringFromSelector(sel));
                    return nil;
                });
            } else {
                continue;   // not an object/BOOL accessor; don't touch it
            }
            method_setImplementation(ms[i], imp);
            HLog(@"hooked (nil/NO) %@ -%@", NSStringFromClass(cls), name);
            __atomic_store_n(&gInstalldHooked, YES, __ATOMIC_RELEASE);
        } else if (IsResourceValidation(name) && returnsBool) {
            // Let installd do all its real work (staging, online auth, trust cache) by CALLING the
            // original, and only override the *result* when it fails — that failure is the broken
            // seal from PatchWatchPlists (error 13), which we want to ignore. This needs the exact
            // 7-arg signature (self,_cmd + 7); if a future iOS has a different shape, skip it safely.
            if (method_getNumberOfArguments(ms[i]) != 9) { HLog(@"skipped %@ -%@ (unexpected arg count)", NSStringFromClass(cls), name); continue; }
            SEL sel = method_getName(ms[i]);
            __block IMP orig = NULL;
            IMP imp = imp_implementationWithBlock(^BOOL(id self, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7) {
                BOOL r = ((BOOL (*)(id, SEL, void *, void *, void *, void *, void *, void *, void *))orig)(self, sel, a1, a2, a3, a4, a5, a6, a7);
                if (!r) { static int rv = 0; if (rv++ < 20) HLog(@"resource validation failed, overriding to pass -%@", NSStringFromSelector(sel)); return YES; }
                return r;
            });
            orig = method_getImplementation(ms[i]);
            orig = method_setImplementation(ms[i], imp);
            HLog(@"hooked %@ -%@ (override-on-fail)", NSStringFromClass(cls), name);
            __atomic_store_n(&gInstalldHooked, YES, __ATOMIC_RELEASE);
        }
    }
    free(ms);
}

// FIX: dyld add-image callbacks can run on several threads at once (dlopen from any thread);
// without the lock two threads could hook the same method twice, the second recording our own
// forwarder as the "original".
static void TryHookInstalld(void) {
    // re-entry on the same thread (HLog/NSLog loading an image mid-hook) must not relock:
    // os_unfair_lock aborts on recursive locking, and a nested pass would hook twice
    static __thread int busy = 0;
    if (busy) return;
    busy = 1;
    os_unfair_lock_lock(&gHookLock);
    if (!gInstalldHooked) {
        for (NSString *name in @[ @"MIBundle", @"MIExecutableBundle", @"MIAppBundle" ]) {
            Class c = NSClassFromString(name);
            if (c) HookInstalldClass(c);
        }
        // installd's Watch-app validation lives on MIInstallableBundle (_isValidWatchKitApp:...,
        // _verifyAppExtensions:inWatchKit2App:..., _performWatchVerificationForSigningInfo:...,
        // _performCompanionWatchAppValidationForWatchApp:..., _validateCompanionAppStateInWatchKitApp:...),
        // which the loop above never covered, so the "neutered watch validation" backstop wasn't
        // actually on. That's where error 96 ("No WatchKit extension found") and error 42 (the
        // Watch placeholder's WatchWidgetExtension.appex missing NSExtensionPrincipalClass) came
        // from. Only the watch-validation pass goes on this class: its OS checks and the main app's
        // own resource validation keep their real behaviour.
        Class ic = NSClassFromString(@"MIInstallableBundle");
        if (ic) {
            unsigned inn = 0; Method *ims = class_copyMethodList(ic, &inn);
            for (unsigned i = 0; i < inn; i++) {
                NSString *nm = NSStringFromSelector(method_getName(ims[i]));
                const char *ty = method_getTypeEncoding(ims[i]);
                if (IsWatchValidation(nm) && ty && (ty[0] == 'B' || ty[0] == 'c'))
                    HookWatchValidationPass(ic, ims[i]);
            }
            free(ims);
        }
        // The Watch placeholder is an MIEmbeddedWatchBundle. If it overrides the watch-kind
        // getters, hook those overrides too (only those: the other hooks stay on the base classes).
        Class wc = NSClassFromString(@"MIEmbeddedWatchBundle");
        if (wc) {
            unsigned wn = 0; Method *wms = class_copyMethodList(wc, &wn);
            for (unsigned i = 0; i < wn; i++) {
                NSString *nm = NSStringFromSelector(method_getName(wms[i]));
                const char *ty = method_getTypeEncoding(wms[i]);
                if (IsWatchKind(nm) && ty && (ty[0] == 'B' || ty[0] == 'c') && method_getNumberOfArguments(wms[i]) == 2)
                    HookWatchKind(wc, wms[i]);
            }
            free(wms);
        }
    }
    os_unfair_lock_unlock(&gHookLock);
    busy = 0;
}

static void ImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (__atomic_load_n(&gInstalldHooked, __ATOMIC_ACQUIRE)) return;
    @autoreleasepool { TryHookInstalld(); }   // FIX: no pool exists during image load
}

#pragma mark - diagnostics: who rejects an install?

// Logs install/store errors with the method that created them, so a block we don't catch yet
// shows up in View Log with its exact name.
static IMP gOrigErrInit;
static id Shelf_errInit(NSError *self, SEL _cmd, NSString *domain, NSInteger code, NSDictionary *info) {
    static int count = 0;
    // FIX: reentrancy guard. Anything below (HLog, NSLog, callStackSymbols) that makes an NSError
    // would come straight back here; a per-thread flag makes nested inits go straight through.
    static __thread int inHook = 0;
    if (!inHook && count < 40 && [domain isKindOfClass:NSString.class] && ([domain containsString:@"MIInstaller"] || [domain containsString:@"ASD"] ||
                                 [domain containsString:@"SSError"] || [domain containsString:@"Install"])) {
        count++; inHook = 1;
        NSDictionary *ui = [info isKindOfClass:NSDictionary.class] ? info : nil;   // FIX: don't trust callers' userInfo type
        NSString *desc = ui[NSLocalizedDescriptionKey] ?: ui[@"NSLocalizedFailureReason"] ?: @"";
        NSArray *stack = [NSThread callStackSymbols];
        NSMutableArray *frames = [NSMutableArray array];
        for (NSUInteger i = 1; i < stack.count && frames.count < 6; i++) {
            NSString *f = stack[i];
            NSRange r = [f rangeOfString:@"[" ];
            [frames addObject:r.location != NSNotFound ? [f substringFromIndex:r.location] : [f substringFromIndex:MIN((NSUInteger)52, f.length)]];
        }
        HLog(@"error %@ %ld: %@\n    via %@", domain, (long)code, desc, [frames componentsJoinedByString:@"\n    via "]);
        inHook = 0;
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
