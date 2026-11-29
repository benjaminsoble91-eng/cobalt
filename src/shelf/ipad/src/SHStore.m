#import "SHStore.h"
#import "SHCommon.h"
#include <dlfcn.h>

// Private API, resolved at runtime so nothing links against StoreKitUI.
@interface SHFakeLSApplicationWorkspace : NSObject
+ (id)defaultWorkspace;
- (BOOL)uninstallApplication:(NSString *)bundleId withOptions:(NSDictionary *)opts;
@end
@interface SHFakeLSApplicationProxy : NSObject
+ (id)applicationProxyForIdentifier:(NSString *)bundleId;
@end
@interface SHFakeSKUIItemStateCenter : NSObject
+ (id)defaultCenter;
- (id)_newPurchasesWithItems:(NSArray *)items;
- (void)_performPurchases:(id)purchases hasBundlePurchase:(BOOL)b withClientContext:(id)ctx completionBlock:(void (^)(id))block;
@end
@interface SHFakeSKUIItem : NSObject
- (id)initWithLookupDictionary:(NSDictionary *)d;
@end
@interface SHFakeSKUIClientContext : NSObject
+ (id)defaultContext;
@end

static id SHVal(id obj, NSString *key) {
    @try { return [obj valueForKey:key]; } @catch (__unused id e) { return nil; }
}

NSString *SHInstalledPath(NSString *bundleId, NSString **version) {
    Class P = NSClassFromString(@"LSApplicationProxy");
    id proxy = [P applicationProxyForIdentifier:bundleId];
    if (!proxy) return nil;
    NSNumber *installed = SHVal(proxy, @"isInstalled");
    NSNumber *placeholder = SHVal(proxy, @"isPlaceholder");
    if (installed && !installed.boolValue) return nil;
    if (placeholder.boolValue) return nil;
    NSURL *url = SHVal(proxy, @"bundleURL");
    if (!url.path.length || ![NSFileManager.defaultManager fileExistsAtPath:url.path]) return nil;
    if (version) *version = SHVal(proxy, @"shortVersionString") ?: [NSDictionary dictionaryWithContentsOfFile:[url.path stringByAppendingPathComponent:@"Info.plist"]][@"CFBundleShortVersionString"];
    return url.path;
}

BOOL SHUninstall(NSString *bundleId) {
    id ws = [NSClassFromString(@"LSApplicationWorkspace") defaultWorkspace];
    @try { return [ws uninstallApplication:bundleId withOptions:nil]; } @catch (__unused id e) { return NO; }
}

// StoreKit sometimes answers a download request with a temporary failure — most often
// "Cannot connect to iTunes Store" when Apple throttles many requests fired close together,
// or a timed-out / dropped connection. These clear on their own if we wait and try again.
static BOOL SHIsTransientStoreError(NSString *s) {
    if (!s.length) return NO;
    NSString *l = s.lowercaseString;
    return [l containsString:@"cannot connect"] || [l containsString:@"could not connect"] ||
           [l containsString:@"timed out"] || [l containsString:@"timeout"] ||
           [l containsString:@"network connection was lost"] || [l containsString:@"try again"] ||
           [l containsString:@"not available"] || [l containsString:@"temporarily"];
}

// Returns the purchase result string ("… ok" or "… error=…"), or nil if the callback hadn't
// fired within 2 min (the install may still be coming). Sets *err only on a hard setup failure.
static NSString *SHStartPurchase(NSString *adamId, NSError **err) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/StoreKitUI.framework/StoreKitUI", RTLD_NOW);
        dlopen("/System/Library/PrivateFrameworks/StoreServices.framework/StoreServices", RTLD_NOW);
    });
    Class Center = NSClassFromString(@"SKUIItemStateCenter"), Item = NSClassFromString(@"SKUIItem"),
          Offer = NSClassFromString(@"SKUIItemOffer"), Ctx = NSClassFromString(@"SKUIClientContext");
    if (!Center || !Item || !Offer || !Ctx) {
        if (err) *err = [NSError errorWithDomain:@"ShelfStore" code:1 userInfo:@{ NSLocalizedDescriptionKey: @"StoreKitUI classes missing on this iOS" }];
        return nil;
    }

    // Same buy parameters the App Store sends for a free "Get" (or a re-download of something you own).
    NSString *buy = [NSString stringWithFormat:@"productType=C&price=0&salableAdamId=%@&pricingParameters=STDQ&clientBuyId=1&installed=0", adamId];
    id offer = [(SHFakeSKUIItem *)[Offer alloc] initWithLookupDictionary:@{ @"buyParams": buy }];
    id item  = [(SHFakeSKUIItem *)[Item alloc] initWithLookupDictionary:@{ @"_itemOffer": adamId }];
    @try {
        [item setValue:offer forKey:@"_itemOffer"];
        [item setValue:@"iosSoftware" forKey:@"_itemKindString"];
    } @catch (id e) {
        if (err) *err = [NSError errorWithDomain:@"ShelfStore" code:2 userInfo:@{ NSLocalizedDescriptionKey: [NSString stringWithFormat:@"SKUIItem layout changed: %@", e] }];
        return nil;
    }

    __block NSString *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        id center = [Center defaultCenter];
        id purchases = [center _newPurchasesWithItems:@[item]];
        [center _performPurchases:purchases hasBundlePurchase:NO withClientContext:[Ctx defaultContext] completionBlock:^(id r) {
            NSMutableArray *parts = [NSMutableArray array];
            for (id item in ([r isKindOfClass:NSArray.class] ? r : (r ? @[r] : @[]))) {
                id e = SHVal(item, @"error");
                id resp = SHVal(item, @"responseDictionary") ?: SHVal(item, @"response");
                NSString *cm = [resp isKindOfClass:NSDictionary.class] ? (resp[@"customerMessage"] ?: resp[@"failureType"]) : nil;
                [parts addObject:[NSString stringWithFormat:@"%@%@%@", NSStringFromClass([item class]),
                    e ? [NSString stringWithFormat:@" error=%@", [e respondsToSelector:@selector(localizedDescription)] ? [e localizedDescription] : e] : @" ok",
                    cm ? [NSString stringWithFormat:@" store says: %@", cm] : @""]];
            }
            result = parts.count ? [parts componentsJoinedByString:@"; "] : @"(empty response)";
            dispatch_semaphore_signal(sem);
        }];
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC)) != 0) {
        SHLog(@"  purchase callback didn't fire in 2 min, still watching for the install");
        return nil;
    }
    SHLog(@"  purchase sent: %@", [result stringByReplacingOccurrencesOfString:@"\n" withString:@" "]);
    return result;
}

NSString *SHStoreFetch(NSString *adamId, NSString *bundleId, NSString *version, NSTimeInterval timeout, NSError **err) {
    NSString *have = nil;
    NSString *path = SHInstalledPath(bundleId, &have);
    if (path && (!version || [have isEqualToString:version])) {
        SHLog(@"  %@ %@ already installed on the iPad", bundleId, have);
        return path;
    }
    // Fire the purchase. If StoreKit answers with a transient error (Apple throttling rapid
    // downloads, a dropped connection), back off and try again a few times instead of waiting
    // out the whole install timeout for a download that never started.
    for (int tries = 0; ; tries++) {
        NSError *perr = nil;
        NSString *res = SHStartPurchase(adamId, &perr);
        if (perr) { if (err) *err = perr; return nil; }   // hard setup failure, not worth retrying
        if (res && SHIsTransientStoreError(res) && tries < 3) {
            // maybe it slipped through anyway
            NSString *v = nil; NSString *p = SHInstalledPath(bundleId, &v);
            if (p && (!version || [v isEqualToString:version])) { SHLog(@"  installed %@ %@", bundleId, v); return p; }
            int delay = 20 * (tries + 1);   // 20s, 40s, 60s
            SHLog(@"  store didn't connect, retrying in %ds (try %d/3)", delay, tries + 1);
            sleep(delay);
            continue;
        }
        if (res && SHIsTransientStoreError(res)) {
            if (err) *err = [NSError errorWithDomain:@"ShelfStore" code:4 userInfo:@{ NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"The App Store wouldn't connect after 3 tries (%@). It's usually busy/throttled — try this app again in a few minutes.", res] }];
            return nil;
        }
        break;   // "ok", some other response, or callback still pending: wait for the install
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    NSString *lastSeen = have;
    while ([deadline timeIntervalSinceNow] > 0) {
        sleep(5);
        NSString *v = nil;
        path = SHInstalledPath(bundleId, &v);
        // done when: the wanted version landed, OR it wasn't installed before and now is (any version),
        // OR an existing install changed version (App Store gave a different one than asked)
        if (path && (!version || [v isEqualToString:version] || !lastSeen || ![v isEqualToString:lastSeen])) {
            sleep(3); // let installd finish writing the sinf/supp files
            SHLog(@"  installed %@ %@", bundleId, v);
            return path;
        }
    }
    if (err) *err = [NSError errorWithDomain:@"ShelfStore" code:3 userInfo:@{ NSLocalizedDescriptionKey:
        @"App never finished installing. If the iPad said it needs a newer iPadOS, the version hook didn't catch it (see View Log). Otherwise check: App Store signed in, app free or already bought, enough storage." }];
    return nil;
}
