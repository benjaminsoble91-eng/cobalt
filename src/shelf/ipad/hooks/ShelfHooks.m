// ShelfHooks — injected into appstored / itunesstored / installd by Dopamine (ElleKit).
// 1. App Store buy requests claim a newer iOS, so apps that need iOS 16+ are offered.
// 2. installd's minimum-OS check compares against that newer version, so they install.
// Watch apps keep the real check. Plain ObjC runtime swizzling, no Substrate needed.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *gSpoof = @"99.0";

static NSString *ShelfSpoofVersion(void) {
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
    }
    ((void (*)(id, SEL, NSString *, NSString *))gOrigSetHeader)(self, _cmd, value, field);
}

#pragma mark - installd

static IMP gOrigMinOS;
static BOOL Shelf_minOS(id self, SEL _cmd, id minVersion, id osVersion, unsigned long long requiredOS, id *error) {
    BOOL watch = NO;
    if ([self respondsToSelector:@selector(isWatchApp)])
        watch = ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(isWatchApp));
    return ((BOOL (*)(id, SEL, id, id, unsigned long long, id *))gOrigMinOS)(self, _cmd, minVersion, watch ? osVersion : gSpoof, requiredOS, error);
}

static void Swizzle(Class cls, SEL sel, IMP repl, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { NSLog(@"[ShelfHooks] %@ missing -%@", NSStringFromClass(cls), NSStringFromSelector(sel)); return; }
    *orig = method_setImplementation(m, repl);
}

__attribute__((constructor)) static void ShelfHooksInit(void) {
    @autoreleasepool {
        gSpoof = ShelfSpoofVersion();
        NSString *proc = NSProcessInfo.processInfo.processName;
        if ([proc isEqualToString:@"installd"]) {
            Swizzle(NSClassFromString(@"MIBundle"), NSSelectorFromString(@"_isMinimumOSVersion:applicableToOSVersion:requiredOS:error:"),
                    (IMP)Shelf_minOS, &gOrigMinOS);
        } else {
            Swizzle(NSMutableURLRequest.class, @selector(setValue:forHTTPHeaderField:), (IMP)Shelf_setValue, &gOrigSetHeader);
        }
        NSLog(@"[ShelfHooks] active in %@ (iOS %@)", proc, gSpoof);
    }
}
