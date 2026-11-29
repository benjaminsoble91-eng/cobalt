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
#include <sys/resource.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <signal.h>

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

// nil if catalog.json couldn't be read. Before, any failed GET (network blip, 5xx, failed raw
// download of a >1 MB catalog) came back as an EMPTY catalog, and Stock then saved it with just
// the one new app: the whole shelf wiped. Only a real 404 means "start a new catalog".
static NSMutableDictionary *LoadCatalog(void) {
    NSData *d = nil; NSInteger st = 0;
    for (int i = 0; i < 3; i++) {
        d = [gGH getFile:@"catalog.json" sha:NULL status:&st];
        if (st == 200 || st == 404) break;
        sleep(3);
    }
    if (st != 200 && st != 404) { SHLog(@"couldn't read catalog.json (HTTP %ld)", (long)st); return nil; }
    NSDictionary *j = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (st == 200 && ![j isKindOfClass:NSDictionary.class]) { SHLog(@"catalog.json isn't valid JSON, not touching it"); return nil; }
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

#pragma mark - crash safety

// If shelfd dies mid-app (crash or iOS memory kill), launchd restarts it and it would grab the
// same app forever. Track attempts in a file that survives the restart.
#define SH_CURRENT SH_ROOT @"/current.plist"

// The count is per Shelf version: a new version (which may well fix the crash) always gets a
// fresh try, as the "crashed twice" message promises. It used to carry over, so an app that hit
// the limit stayed skipped right after an update.
static NSInteger BeginAttempt(NSString *adamId) {
    NSDictionary *c = [NSDictionary dictionaryWithContentsOfFile:SH_CURRENT];
    BOOL same = [c[@"adamId"] isEqualToString:adamId] && [c[@"version"] isEqualToString:SH_VERSION];
    NSInteger n = same ? [c[@"attempts"] integerValue] + 1 : 1;
    [@{ @"adamId": adamId, @"attempts": @(n), @"version": SH_VERSION } writeToFile:SH_CURRENT atomically:YES];
    return n;
}
static void EndAttempt(void) { [NSFileManager.defaultManager removeItemAtPath:SH_CURRENT error:nil]; }

// launchd stops us with SIGTERM (package upgrade/remove runs launchctl unload). That isn't a
// crash, so give the attempt back; otherwise reinstalling Shelf twice while one app was being
// stocked got that app skipped as "crashed twice". Crashes and jetsam kills don't come through here.
static dispatch_source_t gTermSource; // kept alive for the life of the process
static void UndoAttemptOnTerm(void) {
    signal(SIGTERM, SIG_IGN);
    // Its own queue, NOT the main queue: stocking runs on the main thread and blocks for minutes
    // (waiting on the App Store install, decrypting), so a main-queue handler never ran before
    // launchd gave up and SIGKILLed us, and every Shelf update mid-app counted as a crash.
    dispatch_queue_t q = dispatch_queue_create("shelf.sigterm", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t src = gTermSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, q);
    dispatch_source_set_event_handler(src, ^{
        NSDictionary *c = [NSDictionary dictionaryWithContentsOfFile:SH_CURRENT];
        NSInteger n = [c[@"attempts"] integerValue] - 1;
        if (n > 0) [@{ @"adamId": c[@"adamId"] ?: @"", @"attempts": @(n), @"version": c[@"version"] ?: SH_VERSION } writeToFile:SH_CURRENT atomically:YES];
        else EndAttempt();
        SHLog(@"stopping (SIGTERM)");
        _exit(0);   // we're off the main thread, which may be mid-stock: skip atexit/destructors
    });
    dispatch_resume(src);
}

// JetsamEvent .ips = one JSON header line, then a JSON body with "processes": [{name, reason, ...}].
static NSString *JetsamKilledShelfd(NSString *path) {
    NSString *t = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (![t containsString:@"shelfd"]) return nil;
    NSRange nl = [t rangeOfString:@"\n"];
    NSString *body = nl.location == NSNotFound ? t : [t substringFromIndex:NSMaxRange(nl)];
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![j isKindOfClass:NSDictionary.class]) j = [NSJSONSerialization JSONObjectWithData:[t dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![j isKindOfClass:NSDictionary.class]) return nil;
    NSArray *procs = [j[@"processes"] isKindOfClass:NSArray.class] ? j[@"processes"] : @[];
    for (NSDictionary *p in procs) {
        if (![p isKindOfClass:NSDictionary.class] || ![p[@"name"] isEqual:@"shelfd"]) continue;
        if ([p[@"reason"] isKindOfClass:NSString.class] && [p[@"reason"] length]) return p[@"reason"];
    }
    return nil;
}

// Tell the log why the previous run died, from the report iOS leaves behind.
static void ReportLastDeath(void) {
    NSString *dir = @"/var/mobile/Library/Logs/CrashReporter";
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-20 * 60];
    NSString *best = nil; NSDate *bestDate = nil;
    for (NSString *f in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        BOOL mine = [f hasPrefix:@"shelfd"], jetsam = [f hasPrefix:@"JetsamEvent"];
        if (!mine && !jetsam) continue;
        NSString *path = [dir stringByAppendingPathComponent:f];
        NSDate *d = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        if ([d compare:cutoff] == NSOrderedAscending) continue;
        // A JetsamEvent lists EVERY running process, so merely containing "shelfd" doesn't mean
        // shelfd was the one killed (any other app's kill matched, and could hide a real shelfd
        // crash). Only count it if shelfd's own entry carries a kill "reason".
        if (jetsam && !JetsamKilledShelfd(path)) continue;
        if (!bestDate || [d compare:bestDate] == NSOrderedDescending) { best = path; bestDate = d; }
    }
    if (!best) return;
    NSString *t = [NSString stringWithContentsOfFile:best encoding:NSUTF8StringEncoding error:nil] ?: @"";
    if ([best.lastPathComponent hasPrefix:@"JetsamEvent"]) {
        SHLog(@"last run was killed by iOS: %@ (%@)", JetsamKilledShelfd(best) ?: @"memory", best.lastPathComponent);
        return;
    }
    NSMutableArray *bits = [NSMutableArray array];
    for (NSString *pat in @[ @"\"type\"\\s*:\\s*\"([^\"]+)\"", @"\"signal\"\\s*:\\s*\"([^\"]+)\"",
                              @"\"subtype\"\\s*:\\s*\"([^\"]+)\"", @"Exception Type:\\s*(.+)", @"Termination Reason:\\s*(.+)" ]) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(0, MIN(t.length, (NSUInteger)200000))];
        if (m) [bits addObject:[t substringWithRange:[m rangeAtIndex:1]]];
    }
    SHLog(@"last run crashed: %@ (%@)", bits.count ? [bits componentsJoinedByString:@", "] : @"see report", best.lastPathComponent);
}

// Background daemons get a small memory cap; ask for more (works when allowed, harmless if not).
extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);
// Stall watchdog: logs what shelfd is stuck on every 2 minutes, and if one step runs past
// 25 minutes it exits so launchd restarts it; the crash-loop guard then skips that app.
static void StartWatchdog(void) {
    static dispatch_source_t t;
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_queue_create("shelf.watchdog", NULL));
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), 120 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(t, ^{
        NSTimeInterval secs = 0;
        NSString *step = SHCurrentStep(&secs);
        if (!step || secs < 110) return;
        SHLog(@"  still on: %@ (%.0f min)", step, secs / 60);
        if (secs > 25 * 60) {
            SHLog(@"  stuck on %@ for 25 min, restarting shelfd (this app gets skipped after 2 tries)", step);
            _exit(3);
        }
    });
    dispatch_resume(t);
}

// Remote log: every 2 minutes (only when something changed) upload the log to logs/shelfd.log in
// the catalog repo, so it can be read from GitHub instead of screenshotting Settings. Own queue:
// the main thread can be blocked for minutes mid-app. The phone app ignores logs/.
static void StartLogUpload(void) {
    static dispatch_source_t t;
    static NSUInteger lastHash;
    dispatch_queue_t q = dispatch_queue_create("shelf.logupload", NULL);
    t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), 120 * NSEC_PER_SEC, 10 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(t, ^{ @autoreleasepool {
        if (!gGH) return;
        NSString *log = [NSString stringWithContentsOfFile:SH_LOG encoding:NSUTF8StringEncoding error:nil] ?: @"";
        if (log.length > 150000) log = [log substringFromIndex:log.length - 150000];
        NSString *hooks = [NSString stringWithContentsOfFile:@"/var/tmp/shelfhooks.log" encoding:NSUTF8StringEncoding error:nil] ?: @"";
        if (hooks.length > 30000) hooks = [hooks substringFromIndex:hooks.length - 30000];
        NSString *all = [NSString stringWithFormat:@"%@\n\n--- version hooks ---\n%@", log, hooks];
        if (all.hash == lastHash) return;
        if ([gGH putFile:@"logs/shelfd.log" data:[all dataUsingEncoding:NSUTF8StringEncoding] message:@"shelfd log"])
            lastHash = all.hash;
    }});
    dispatch_resume(t);
}

// Skip: Settings or `shelfctl skip` posts SH_SKIP_NOTIFY. Whatever shelfd is doing can be stuck
// inside a blocking call, so rather than trying to interrupt it, note the app in SH_SKIP_FILE and
// exit; launchd (KeepAlive) restarts shelfd, and ProcessQueue drops that app before touching it.
static void ListenForSkip(void) {
    int tok;
    notify_register_dispatch(SH_SKIP_NOTIFY, &tok, dispatch_get_main_queue(), ^(int t) {
        NSDictionary *c = [NSDictionary dictionaryWithContentsOfFile:SH_CURRENT];
        NSString *aid = c[@"adamId"];
        if (!aid.length) { SHLog(@"skip: nothing is being stocked right now"); return; }
        [aid writeToFile:SH_SKIP_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
        EndAttempt(); // a skip isn't a crash, don't count it toward the crash-loop guard
        SHLog(@"skip: dropping %@, restarting shelfd", aid);
        _exit(0);
    });
}

static BOOL TakeSkip(NSString *adamId) {
    NSString *s = [NSString stringWithContentsOfFile:SH_SKIP_FILE encoding:NSUTF8StringEncoding error:nil];
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (![s isEqualToString:adamId]) return NO;
    [NSFileManager.defaultManager removeItemAtPath:SH_SKIP_FILE error:nil];
    return YES;
}

static void RaiseMemoryLimit(void) {
    int r = memorystatus_control(6 /* MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT */, getpid(), 2048, NULL, 0);
    if (r != 0) memorystatus_control(5 /* SET_JETSAM_HIGH_WATER_MARK */, getpid(), 2048, NULL, 0);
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
    if (!cat) return @"Couldn't read catalog.json from GitHub, try again later";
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
    SHStep(@"waiting for the App Store install");   // has its own 20 min timeout
    NSError *err = nil;
    // New to the shelf: any installed copy will do (an app's own version string often differs
    // from the App Store's, e.g. LinkedIn 2026.1119.0824 vs 9.1.592). Updating: wait for a change.
    // An app's own version string may never equal the App Store's, so only wait for an exact
    // match when the copy on the iPad is the one we stocked last time; if what's installed is
    // already a different build (e.g. the iPad auto-updated it), take it. Otherwise every
    // auto-update of such an app timed out after 20 min and was re-queued every 12 h forever.
    NSString *want = existing ? latest : nil;
    if (want && wasInstalled && beforeVersion && ![beforeVersion isEqualToString:existing[@"version"]]) want = nil;
    NSString *installed = SHStoreFetch(adamId, bundleId, want, 20 * 60, &err);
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
    NSDate *tDec = [NSDate date];
    err = SHDecryptBundle(installed, outApp, &n);
    if (err) return [@"Decrypt failed: " stringByAppendingString:err.localizedDescription];
    SHLog(@"[%@] decrypted %lu binaries in %.0fs", name, (unsigned long)n, -[tDec timeIntervalSinceNow]);

    NSString *safe = [[bundleId componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@"_"];
    // version strings are app-supplied: a '/' would turn the name into a path, other odd chars
    // get renamed by GitHub so the uploaded asset wouldn't match assetName
    NSString *ver = gotVersion ?: latest ?: @"0";
    ver = [[ver componentsSeparatedByCharactersInSet:[[NSCharacterSet characterSetWithCharactersInString:
              @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-"] invertedSet]] componentsJoinedByString:@"_"];
    NSString *ipaName = [NSString stringWithFormat:@"%@_%@.ipa", safe, ver];
    NSString *ipa = [work stringByAppendingPathComponent:ipaName];
    NSString *out = nil;
    SHStep(@"zipping the IPA");
    // -1: fastest deflate level. zip's default (-6) spent minutes on the A9X squeezing big apps for
    // a few % smaller IPAs. -n: store files that are already compressed (images, asset catalogs,
    // media, archives) instead of deflating them again for nothing.
    NSDate *tZip = [NSDate date];
    int rc = SHRun(@[ @"zip", @"-qry1", @"-n", @".png:.jpg:.jpeg:.gif:.webp:.heic:.car:.mp3:.m4a:.aac:.mp4:.mov:.m4v:.zip:.gz:.ipa:.otf:.ttf",
                      ipaName, @"Payload" ], work, &out);
    if (rc != 0) return [NSString stringWithFormat:@"zip failed (%d): %@", rc, out];
    unsigned long long ipaSize = [[NSFileManager.defaultManager attributesOfItemAtPath:ipa error:nil] fileSize];
    SHLog(@"[%@] zipped %.0f MB in %.0fs", name, ipaSize / 1e6, -[tZip timeIntervalSinceNow]);
    if (ipaSize > 2000ULL * 1000 * 1000) return @"IPA is over GitHub's 2 GB per-file limit";

    SetStatus(adamId, name, @"working", [NSString stringWithFormat:@"Uploading (%.0f MB)", ipaSize / 1e6]);
    NSDictionary *rel = [gGH releaseForTag:[@"app-" stringByAppendingString:adamId] create:YES title:name];
    if (!rel) return @"Couldn't create the GitHub release (token needs Contents: read & write)";
    SHStep(@"uploading to GitHub");
    NSDate *tUp = [NSDate date];
    NSDictionary *asset = [gGH uploadAsset:ipa name:ipaName toRelease:rel];
    if (!asset) return @"Upload to GitHub failed";
    NSTimeInterval up = -[tUp timeIntervalSinceNow];
    SHLog(@"[%@] uploaded in %.0fs (%.1f MB/s)", name, up, up > 0 ? ipaSize / 1e6 / up : 0);

    // Catalog entry: all the App Store page bits the phone needs, no extra API calls.
    cat = LoadCatalog();
    if (!cat) return @"Uploaded, but couldn't read catalog.json to add it, try again later";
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
        if (TakeSkip(adamId)) {
            SetStatus(adamId, nil, @"skipped", @"Skipped by you. Request it again to retry.");
        } else if (BeginAttempt(adamId) > 2) {
            fail = @"shelfd crashed twice on this app (see the log above for why), skipped so the queue keeps moving. It'll be retried after the next Shelf update or reboot.";
        } else {
            @try { fail = Stock(adamId); }
            @catch (id e) { fail = [NSString stringWithFormat:@"crashed: %@", e]; }
            SHStep(nil);
        }
        EndAttempt();
        // Stock only cleans its work dir on success; a failed decrypt/zip/upload left a copy of the
        // whole app (often GBs) behind, and enough of those made every later app fail the space check.
        [NSFileManager.defaultManager removeItemAtPath:[SH_WORK stringByAppendingPathComponent:adamId] error:nil];
        if (fail) SetStatus(adamId, nil, @"failed", fail);

        // re-read sha (status writes don't touch it, but be safe). If the delete doesn't take, the
        // request is processed all over again next poll (a failed app = another 20 min try), so retry.
        for (int i = 0; i < 3; i++) {
            NSString *sha = nil; NSInteger st = 0; [gGH getFile:f[@"path"] sha:&sha status:&st];
            if (st == 404) break; // already gone
            if (sha && [gGH deleteFile:f[@"path"] sha:sha message:[NSString stringWithFormat:@"done %@", adamId]]) break;
            sleep(3);
        }
    }
}

// After an update (or reboot), give everything that failed another go: fixes often land in
// a new version, and apps already installed on the iPad skip straight to decrypting.
// Runs once per Shelf version per boot. It used to run on every process start, and launchd
// restarts shelfd after every crash, so apps that crash shelfd were re-queued by each other's
// crash restarts and the crash-loop guard could never end the loop.
static BOOL ShouldRequeueFailed(void) {
    // launchd's start time changes on a full reboot AND on Dopamine's userspace reboot (rejailbreak)
    struct timeval bt = {0}; size_t len = sizeof bt;
    struct kinfo_proc kp; size_t kl = sizeof kp; int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, 1 };
    if (sysctl(mib, 4, &kp, &kl, NULL, 0) == 0 && kl == sizeof kp) bt = kp.kp_proc.p_starttime;
    else sysctlbyname("kern.boottime", &bt, &len, NULL, 0);
    NSString *key = [NSString stringWithFormat:@"%@|%ld", SH_VERSION, (long)bt.tv_sec];
    NSString *path = SH_ROOT @"/requeued";
    if ([[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] isEqualToString:key]) return NO;
    [key writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return YES;
}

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
    // Decrypt-helper mode (spawned by SHDecryptBundle, one binary per process). Must come before
    // anything below: the daemon path wipes SH_WORK, which is where the helper writes.
    if (argc == 4 && (strcmp(argv[1], "--decrypt-one") == 0 || strcmp(argv[1], "--dump-one") == 0)) {
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT);
        return SHDecryptOneMain(argv[2], argv[3], strcmp(argv[1], "--dump-one") == 0);
    }
    @autoreleasepool {
        // a crash or jetsam kill mid-app leaves its work dir (a full copy of the app) behind
        [NSFileManager.defaultManager removeItemAtPath:SH_WORK error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:SH_WORK withIntermediateDirectories:YES attributes:nil error:nil];
        SHLog(@"shelfd %@ starting (uid %d)", SH_VERSION, getuid());
        RaiseMemoryLimit();
        // background daemons get throttled disk I/O; copying a big app could crawl for ages
        setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT);
        StartWatchdog();
        StartLogUpload();
        ReportLastDeath();
        UndoAttemptOnTerm();
        ListenForSkip();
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
                    if (!retried) { retried = YES; if (ShouldRequeueFailed()) RequeueFailed(); }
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
