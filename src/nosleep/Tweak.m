// NoSleep 1.0 - the screen never times out. No dimming, no auto-lock, lock screen included.
//
// How it works: SpringBoard runs one idle timer. When it "warns" the screen dims, when it
// "expires" the screen turns off and the device locks. Whatever object listens to that timer
// gets -idleTimerDidWarn: and -idleTimerDidExpire: (SBIdleTimerGlobalCoordinator on iOS 13-16,
// older classes on older versions). Rather than guess one class name per iOS version, we hook
// every SpringBoard-side class that implements those two methods and just ignore the call
// while NoSleep is on. Turn it off and the next touch restarts the timer as normal.
// The side/power button still locks the device like always.
#import "../common/cb.h"

#define NS_DOMAIN CFSTR("com.mymculture.nosleep")

static BOOL gEnabled = YES;

static void NSLoadPrefs(void) {
    CFPreferencesAppSynchronize(NS_DOMAIN);
    gEnabled = CBPrefBool(NS_DOMAIN, CFSTR("Enabled"), YES);
}

static BOOL NSWantsClass(const char *name) {
    return !strncmp(name, "SB", 2) || !strncmp(name, "CS", 2);   // SpringBoard, SpringBoardFoundation, CoverSheet
}

// Hook one void -sel:(id) on cls so it does nothing while NoSleep is on.
static int NSSwallow(Class cls, SEL sel) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return 0;
    const char *enc = method_getTypeEncoding(m);
    if (!enc || enc[0] != 'v') return 0;            // only void methods; anything else, leave alone
    __block void (*orig)(id, SEL, id) = NULL;
    orig = (void (*)(id, SEL, id))CBHook(cls, sel, ^(id self, id timer) {
        if (gEnabled) return;                        // timer fired: ignore it, screen stays on
        if (orig) orig(self, sel, timer);
    });
    return orig ? 1 : 0;
}

__attribute__((constructor)) static void NSInit(void) {
    if (!CBIsSpringBoard()) return;
    NSLoadPrefs();
    int token;
    notify_register_dispatch("com.mymculture.nosleep/prefs", &token, dispatch_get_main_queue(), ^(int t) { NSLoadPrefs(); });

    SEL expire = sel_registerName("idleTimerDidExpire:");
    SEL warn   = sel_registerName("idleTimerDidWarn:");
    int hooked = 0;
    unsigned int n = 0;
    Class *classes = objc_copyClassList(&n);
    for (unsigned int i = 0; i < n; i++) {
        Class c = classes[i];
        if (!NSWantsClass(class_getName(c))) continue;
        // Only methods the class defines itself, so a subclass and its parent aren't hooked twice.
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        BOOL hasExpire = NO, hasWarn = NO;
        for (unsigned int j = 0; j < mc; j++) {
            SEL s = method_getName(ms[j]);
            if (s == expire) hasExpire = YES;
            else if (s == warn) hasWarn = YES;
        }
        free(ms);
        if (hasExpire) hooked += NSSwallow(c, expire);
        if (hasWarn)   hooked += NSSwallow(c, warn);
    }
    free(classes);
    NSLog(@"[NoSleep] hooked %d idle timer callbacks", hooked);
}
