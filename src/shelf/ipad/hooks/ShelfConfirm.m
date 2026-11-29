// ShelfConfirm — injected into SpringBoard. When shelfd triggers an App Store download in the
// background, iOS shows a small confirmation alert ("… will be installed", a single confirm button
// because the Apple ID password is saved). This taps it automatically so stocking is hands-off.
//
// Safety: it only ever acts while shelfd is actively stocking an app (the current.plist marker
// exists), it never touches an alert whose text looks destructive or asks to sign in / enter a
// passcode, and it logs every alert it sees to the Shelf log so anything unexpected is visible.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static void CLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void CLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    NSString *line = [NSString stringWithFormat:@"[confirm] %@\n", m];
    FILE *f = fopen("/var/tmp/shelfhooks.log", "a");
    if (f) { fputs(line.UTF8String, f); fclose(f); }
}

// shelfd writes current.plist for the whole time it's stocking one app, and removes it when idle.
static BOOL ShelfStocking(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb/var/mobile/Library/Shelf/current.plist"];
}

// Settings > Shelf > "Auto-Confirm Installs" switch (default on).
static BOOL AutoConfirmEnabled(void) {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:@"/var/jb/var/mobile/Library/Shelf/config.plist"];
    id v = cfg[@"autoConfirm"];
    return v ? [v boolValue] : YES;
}

// Never auto-tap a prompt that could delete data, change security settings, ask to authenticate,
// or spend money. (Purchases are sent with price=0, but a buy/pay prompt must still never be tapped.)
static BOOL LooksDangerous(NSString *text) {
    NSString *t = text.lowercaseString ?: @"";
    for (NSString *bad in @[ @"delete", @"remove", @"erase", @"trust", @"passcode", @"sign in",
                             @"sign-in", @"password", @"terms", @"restrict", @"turn off", @"reset",
                             @"allow", @"permission", @"subscribe", @"subscription",
                             @"buy", @"purchase", @"pay", @"price", @"$", @"€", @"£" ])
        if ([t containsString:bad]) return YES;
    return NO;
}

static UIAlertAction *ConfirmAction(UIAlertController *ac) {
    if (ac.preferredAction && ac.preferredAction.style != UIAlertActionStyleCancel) return ac.preferredAction;
    UIAlertAction *found = nil;
    for (UIAlertAction *a in ac.actions) {
        if (a.style == UIAlertActionStyleCancel) continue;
        if (a.style == UIAlertActionStyleDestructive) return nil; // a destructive default: don't guess
        if (!found) found = a;
    }
    return found;
}

static IMP gOrigVWA;
static void SHC_viewWillAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    if (gOrigVWA) ((void (*)(id, SEL, BOOL))gOrigVWA)(self, _cmd, animated);
    @try {
        if (![self isKindOfClass:[UIAlertController class]]) return;
        UIAlertController *ac = (UIAlertController *)self;
        NSString *title = ac.title ?: @"", *msg = ac.message ?: @"";
        if (!ShelfStocking() || !AutoConfirmEnabled()) return;   // only while Shelf is downloading an app
        NSString *both = [NSString stringWithFormat:@"%@ %@", title, msg];
        if (LooksDangerous(both)) { CLog(@"left alert alone (looks sensitive): %@", title); return; }
        UIAlertAction *act = ConfirmAction(ac);
        if (!act) { CLog(@"alert with no safe confirm button: %@ / %@", title, msg); return; }
        CLog(@"auto-confirming \"%@\" -> \"%@\"", title.length ? title : msg, act.title);
        // invoke the button's handler, then dismiss — same as a tap
        Ivar iv = class_getInstanceVariable([UIAlertAction class], "_handler");
        id rawHandler = iv ? object_getIvar(act, iv) : nil;
        void (^handler)(UIAlertAction *) = rawHandler;   // UIAlertAction._handler is a block (an object)
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { if (handler) handler(act); } @catch (__unused id e) {}
            @try { [ac dismissViewControllerAnimated:NO completion:nil]; } @catch (__unused id e) {}
        });
    } @catch (__unused id e) {}
}

__attribute__((constructor))
static void ShelfConfirmInit(void) {
    @autoreleasepool {
        Class cls = [UIAlertController class];
        Method m = class_getInstanceMethod(cls, @selector(viewWillAppear:));
        if (!m) return;
        gOrigVWA = method_getImplementation(m);
        // Replace on UIAlertController specifically. If it only inherits viewWillAppear: from
        // UIViewController, this ADDS an override to UIAlertController (gOrigVWA = the inherited
        // IMP we call), so no other view controller is affected.
        class_replaceMethod(cls, @selector(viewWillAppear:), (IMP)SHC_viewWillAppear, method_getTypeEncoding(m));
        CLog(@"ShelfConfirm loaded in %@", NSProcessInfo.processInfo.processName);
    }
}
