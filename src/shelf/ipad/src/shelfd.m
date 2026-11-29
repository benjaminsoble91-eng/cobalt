// shelfd — stocks your Shelf. Runs on the jailbroken iPad (iOS 15, Dopamine rootless).
//
// Repo layout (private GitHub repo):
//   catalog.json          — what's on the shelf (written only by shelfd)
//   queue/<adamId>.json   — requests (written by the Shelf app or shelfctl, removed when done)
//   status/<adamId>.json  — live progress for each request
//   releases: app-<adamId> — one release per app, asset = the decrypted .ipa
#import "SHCommon.h"
#import "SHDecrypt.h"
#import "SHStore.h"
#include <notify.h>
#include <sys/mount.h>

static SHConfig *gCfg;
static SHGitHub *gGH;
static dispatch_semaphore_t gWake;
static NSDate *gLastUpdateCheck;

#pragma mark - status + catalog

static void SetStatus(NSString *adamId, NSString *name, NSString *state, NSString *message) {
    SHLog(@"[%@] %@: %@", name ?: adamId, state, message ?: @"");
    NSDictionary *s = @{ @"adamId": adamId, @"name": name ?: @"", @"state": state,
                         @"message": message ?: @"", @"updatedAt": SHNowISO() };
    [gGH putFile:[NSString stringWithFormat:@"status/%@.json", adamId] data:SHJSON(s)
         message:[NSString stringWithFormat:@"status %@: %@", name ?: adamId, state]];
}

static NSMutableDictionary *LoadCatalog(void) {
    NSData *d = [gGH getFile:@"catalog.json" sha:NULL];
    NSDictionary *j = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    NSMutableDictionary *cat = [NSMutableDictionary dictionary];
    cat[@"version"] = @1;
    cat[@"apps"] = [NSMutableArray arrayWithArray:[j[@"apps"] isKindOfClass:NSArray.class] ? j[@"apps"] : @[]];
    return cat;
}

static BOOL SaveCatalog(NSMutableDictionary *cat, NSString *why) {
    cat[@"updatedAt"] = SHNowISO();
    [cat[@"apps"] sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"updatedAt"] compare:a[@"updatedAt"]]; // newest first
    }];
    return [gGH putFile:@"catalog.json" data:SHJSON(cat) message:why];
}

static NSDictionary *CatalogEntry(NSMutableDictionary *cat, NSString *adamId) {
    for (NSDictionary *a in cat[@"apps"]) if ([[a[@"adamId"] description] isEqualToString:adamId]) return a;
    return nil;
}

static unsigned long long FreeBytes(void) {
    struct statfs s;
    if (statfs("/private/var", &s) != 0) return ULLONG_MAX;
    return (unsigned long long)s.f_bavail * s.f_bsize;
}

#pragma mark - pipeline

// Returns nil on success, or a human-readable failure.
static NSString *Stock(NSString *adamId) {
    NSDictionary *info = SHLookup(adamId, gCfg.country);
    if (!info) return [NSString stringWithFormat:@"App %@ not found in the %@ App Store", adamId, gCfg.country.uppercaseString];
    NSString *name = info[@"trackName"], *bundleId = info[@"bundleId"], *latest = info[@"version"];
    if ([info[@"price"] doubleValue] > 0)
        SHLog(@"[%@] paid app, only works if this Apple ID already bought it", name);

    NSMutableDictionary *cat = LoadCatalog();
    NSDictionary *existing = CatalogEntry(cat, adamId);
    NSString *stockedFor = existing[@"storeVersion"] ?: existing[@"version"];
    if ([stockedFor isEqualToString:latest] && [existing[@"assetId"] longLongValue] > 0) {
        SetStatus(adamId, name, @"ready", @"Already on the shelf, up to date");
        return nil;
    }

    unsigned long long need = [info[@"fileSizeBytes"] longLongValue] * 3ULL;
    if (need && FreeBytes() < need)
        return [NSString stringWithFormat:@"Not enough space on the iPad (need about %.1f GB free)", need / 1e9];

    NSString *beforeVersion = nil;
    BOOL wasInstalled = SHInstalledPath(bundleId, &beforeVersion) != nil;

    SetStatus(adamId, name, @"working", @"Downloading on the iPad");
    NSError *err = nil;
    // New to the shelf: any installed copy will do (an app's own version string often differs
    // from the App Store's, e.g. LinkedIn 2026.1119.0824 vs 9.1.592). Updating: wait for a change.
    NSString *installed = SHStoreFetch(adamId, bundleId, existing ? latest : nil, 20 * 60, &err);
    if (!installed) {
        // a failed install leaves a greyed-out placeholder icon that blocks the next try
        if (!wasInstalled) SHUninstall(bundleId);
        NSString *hooks = [NSString stringWithContentsOfFile:@"/var/tmp/shelfhooks.log" encoding:NSUTF8StringEncoding error:nil];
        if (![hooks containsString:@"[installd"])
            return @"Install was blocked and the version hook never loaded into installd. Reinstall Shelf, or reboot + rejailbreak, then retry.";
        return err.localizedDescription;
    }

    NSString *gotVersion = nil; SHInstalledPath(bundleId, &gotVersion);
    if (latest && gotVersion && ![gotVersion isEqualToString:latest])
        SHLog(@"[%@] app says version %@, App Store lists %@", name, gotVersion, latest);

    SetStatus(adamId, name, @"working", @"Decrypting");
    NSString *work = [SH_WORK stringByAppendingPathComponent:adamId];
    [NSFileManager.defaultManager removeItemAtPath:work error:nil];
    NSString *outApp = [[work stringByAppendingPathComponent:@"Payload"] stringByAppendingPathComponent:installed.lastPathComponent];
    NSUInteger n = 0;
    err = SHDecryptBundle(installed, outApp, &n);
    if (err) return [@"Decrypt failed: " stringByAppendingString:err.localizedDescription];
    SHLog(@"[%@] decrypted %lu binaries", name, (unsigned long)n);

    NSString *safe = [[bundleId componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"_"];
    NSString *ipaName = [NSString stringWithFormat:@"%@_%@.ipa", safe, gotVersion ?: latest ?: @"0"];
    NSString *ipa = [work stringByAppendingPathComponent:ipaName];
    NSString *out = nil;
    int rc = SHRun(@[ @"zip", @"-qry", ipaName, @"Payload" ], work, &out);
    if (rc != 0) return [NSString stringWithFormat:@"zip failed (%d): %@", rc, out];
    unsigned long long ipaSize = [[NSFileManager.defaultManager attributesOfItemAtPath:ipa error:nil] fileSize];
    if (ipaSize > 2000ULL * 1000 * 1000) return @"IPA is over GitHub's 2 GB per-file limit";

    SetStatus(adamId, name, @"working", [NSString stringWithFormat:@"Uploading (%.0f MB)", ipaSize / 1e6]);
    NSDictionary *rel = [gGH releaseForTag:[@"app-" stringByAppendingString:adamId] create:YES title:name];
    if (!rel) return @"Couldn't create the GitHub release (token needs Contents: read & write)";
    NSDictionary *asset = [gGH uploadAsset:ipa name:ipaName toRelease:rel];
    if (!asset) return @"Upload to GitHub failed";

    // Catalog entry: all the App Store page bits the phone needs, no extra API calls.
    cat = LoadCatalog();
    NSMutableArray *apps = cat[@"apps"];
    NSDictionary *old = CatalogEntry(cat, adamId);
    if (old) [apps removeObject:old];
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    e[@"adamId"] = adamId;
    e[@"bundleId"] = bundleId ?: @"";
    e[@"name"] = name ?: @"";
    e[@"seller"] = info[@"sellerName"] ?: info[@"artistName"] ?: @"";
    e[@"version"] = gotVersion ?: latest ?: @"";
    e[@"storeVersion"] = latest ?: e[@"version"];   // what the App Store listed when we stocked it
    e[@"minOS"] = info[@"minimumOsVersion"] ?: @"";
    e[@"genre"] = info[@"primaryGenreName"] ?: @"";
    e[@"icon"] = info[@"artworkUrl512"] ?: info[@"artworkUrl100"] ?: @"";
    e[@"description"] = info[@"description"] ?: @"";
    e[@"releaseNotes"] = info[@"releaseNotes"] ?: @"";
    e[@"screenshots"] = info[@"screenshotUrls"] ?: @[];
    e[@"rating"] = info[@"averageUserRating"] ?: @0;
    e[@"ratingCount"] = info[@"userRatingCount"] ?: @0;
    e[@"contentRating"] = info[@"trackContentRating"] ?: @"";
    e[@"assetId"] = asset[@"id"];
    e[@"assetName"] = ipaName;
    e[@"assetSize"] = @(ipaSize);
    e[@"addedAt"] = old[@"addedAt"] ?: SHNowISO();
    e[@"updatedAt"] = SHNowISO();
    [apps addObject:e];
    if (!SaveCatalog(cat, [NSString stringWithFormat:@"shelf: %@ %@", name, e[@"version"]])) return @"Couldn't update catalog.json";

    [NSFileManager.defaultManager removeItemAtPath:work error:nil];
    if (gCfg.removeAfter && !wasInstalled) {
        SHLog(@"[%@] removing from the iPad", name);
        SHUninstall(bundleId);
    }
    SetStatus(adamId, name, @"ready", [NSString stringWithFormat:@"On the shelf: version %@", e[@"version"]]);
    return nil;
}

#pragma mark - loop

static void ProcessQueue(void) {
    NSArray *items = [gGH listDir:@"queue"];
    for (NSDictionary *f in items) {
        NSString *fname = f[@"name"];
        if (![fname hasSuffix:@".json"]) continue;
        NSString *adamId = SHParseAdamId(fname.stringByDeletingPathExtension);
        if (!adamId) { [gGH deleteFile:f[@"path"] sha:f[@"sha"] message:@"drop bad request"]; continue; }

        SHLog(@"request %@", adamId);
        NSString *fail = nil;
        @try { fail = Stock(adamId); }
        @catch (id e) { fail = [NSString stringWithFormat:@"crashed: %@", e]; }
        if (fail) SetStatus(adamId, nil, @"failed", fail);

        // re-read sha (status writes don't touch it, but be safe)
        NSString *sha = nil; [gGH getFile:f[@"path"] sha:&sha];
        if (sha) [gGH deleteFile:f[@"path"] sha:sha message:[NSString stringWithFormat:@"done %@", adamId]];
    }
}

// After an update (or reboot), give everything that failed another go: fixes often land in
// a new version, and apps already installed on the iPad skip straight to decrypting.
static void RequeueFailed(void) {
    NSMutableSet *queued = [NSMutableSet set];
    for (NSDictionary *f in [gGH listDir:@"queue"]) [queued addObject:[f[@"name"] stringByDeletingPathExtension]];
    NSUInteger n = 0;
    for (NSDictionary *f in [gGH listDir:@"status"]) {
        NSData *d = [gGH getFile:f[@"path"] sha:NULL];
        NSDictionary *st = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        NSString *aid = [st[@"adamId"] description];
        if (![st[@"state"] isEqualToString:@"failed"] || !aid.length || [queued containsObject:aid]) continue;
        if ([gGH putFile:[NSString stringWithFormat:@"queue/%@.json", aid]
                    data:SHJSON(@{ @"adamId": aid, @"requestedAt": SHNowISO(), @"from": @"auto-retry", @"name": st[@"name"] ?: @"" })
                 message:[NSString stringWithFormat:@"retry %@", [st[@"name"] length] ? st[@"name"] : aid]]) n++;
    }
    if (n) SHLog(@"re-queued %lu failed app(s) from before", (unsigned long)n);
}

static void CheckUpdates(void) {
    if (!gCfg.autoUpdate) return;
    if (gLastUpdateCheck && [[NSDate date] timeIntervalSinceDate:gLastUpdateCheck] < 12 * 3600) return;
    gLastUpdateCheck = [NSDate date];
    NSMutableDictionary *cat = LoadCatalog();
    for (NSDictionary *a in cat[@"apps"]) {
        NSString *adamId = [a[@"adamId"] description];
        NSDictionary *info = SHLookup(adamId, gCfg.country);
        NSString *known = a[@"storeVersion"] ?: a[@"version"];
        if (info[@"version"] && ![info[@"version"] isEqualToString:known]) {
            SHLog(@"update for %@: %@ -> %@", a[@"name"], a[@"version"], info[@"version"]);
            [gGH putFile:[NSString stringWithFormat:@"queue/%@.json", adamId]
                    data:SHJSON(@{ @"adamId": adamId, @"requestedAt": SHNowISO(), @"from": @"auto-update" })
                 message:[NSString stringWithFormat:@"auto-update %@", a[@"name"]]];
        }
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        [NSFileManager.defaultManager createDirectoryAtPath:SH_WORK withIntermediateDirectories:YES attributes:nil error:nil];
        SHLog(@"shelfd %@ starting (uid %d)", SH_VERSION, getuid());
        gWake = dispatch_semaphore_create(0);
        int tok;
        notify_register_dispatch(SH_KICK_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) { dispatch_semaphore_signal(gWake); });

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            BOOL warned = NO;
            for (;;) @autoreleasepool {
                gCfg = [SHConfig load];
                if (!gCfg) {
                    if (!warned) { SHLog(@"not set up yet, run: shelfctl setup"); warned = YES; }
                    dispatch_semaphore_wait(gWake, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
                    continue;
                }
                warned = NO;
                gGH = [[SHGitHub alloc] initWithConfig:gCfg];
                NSError *access = [gGH checkAccess];
                if (access) {
                    SHLog(@"GitHub: %@", access.localizedDescription);
                } else {
                    static BOOL retried = NO;
                    if (!retried) { retried = YES; RequeueFailed(); }
                    ProcessQueue();
                    CheckUpdates();
                }
                dispatch_semaphore_wait(gWake, dispatch_time(DISPATCH_TIME_NOW, (int64_t)gCfg.pollSeconds * NSEC_PER_SEC));
            }
        });
        // StoreKitUI purchases are dispatched onto the main queue, so keep it alive.
        CFRunLoopRun();
    }
    return 0;
}
