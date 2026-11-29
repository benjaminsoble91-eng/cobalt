#import "SFCore.h"
#import "../../shared/SHPopular.h"
#import <Security/Security.h>
#import <objc/runtime.h>

NSString *const SFCatalogChanged = @"SFCatalogChanged";
UIColor *SFAccent(void) { return [UIColor colorWithRed:0.20 green:0.42 blue:1.00 alpha:1]; }

static NSString *S(id v) { return [v isKindOfClass:NSString.class] ? v : ([v respondsToSelector:@selector(stringValue)] ? [v stringValue] : @""); }

@implementation SFApp
+ (instancetype)fromCatalog:(NSDictionary *)d {
    SFApp *a = [SFApp new];
    a.adamId = S(d[@"adamId"]); a.bundleId = S(d[@"bundleId"]); a.name = S(d[@"name"]); a.seller = S(d[@"seller"]);
    a.version = S(d[@"version"]); a.minOS = S(d[@"minOS"]); a.genre = S(d[@"genre"]); a.icon = S(d[@"icon"]);
    a.desc = S(d[@"description"]); a.releaseNotes = S(d[@"releaseNotes"]); a.contentRating = S(d[@"contentRating"]);
    a.assetName = S(d[@"assetName"]); a.addedAt = S(d[@"addedAt"]); a.updatedAt = S(d[@"updatedAt"]);
    a.screenshots = [d[@"screenshots"] isKindOfClass:NSArray.class] ? d[@"screenshots"] : @[];
    a.rating = [d[@"rating"] doubleValue]; a.ratingCount = [d[@"ratingCount"] integerValue];
    a.assetId = [d[@"assetId"] longLongValue]; a.assetSize = [d[@"assetSize"] longLongValue];
    a.onShelf = a.assetId > 0;
    return a;
}
+ (instancetype)fromITunes:(NSDictionary *)d {
    SFApp *a = [SFApp new];
    a.adamId = S(d[@"trackId"]); a.bundleId = S(d[@"bundleId"]); a.name = S(d[@"trackName"]);
    a.seller = S(d[@"sellerName"]).length ? S(d[@"sellerName"]) : S(d[@"artistName"]);
    a.version = S(d[@"version"]); a.minOS = S(d[@"minimumOsVersion"]); a.genre = S(d[@"primaryGenreName"]);
    a.icon = S(d[@"artworkUrl512"]).length ? S(d[@"artworkUrl512"]) : S(d[@"artworkUrl100"]);
    a.desc = S(d[@"description"]); a.releaseNotes = S(d[@"releaseNotes"]); a.contentRating = S(d[@"trackContentRating"]);
    a.screenshots = [d[@"screenshotUrls"] isKindOfClass:NSArray.class] ? d[@"screenshotUrls"] : @[];
    a.rating = [d[@"averageUserRating"] doubleValue]; a.ratingCount = [d[@"userRatingCount"] integerValue];
    a.assetSize = [d[@"fileSizeBytes"] longLongValue];
    a.onShelf = NO;
    return a;
}
@end

@implementation SFStatus
@end

#pragma mark - keychain

static NSDictionary *KCQuery(void) {
    return @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
              (__bridge id)kSecAttrService: @"shelf.github",
              (__bridge id)kSecAttrAccount: @"token" };
}
static NSString *KCRead(void) {
    NSMutableDictionary *q = [KCQuery() mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess) return nil;
    return [[NSString alloc] initWithData:(__bridge_transfer NSData *)out encoding:NSUTF8StringEncoding];
}
static BOOL KCWrite(NSString *v) {
    SecItemDelete((__bridge CFDictionaryRef)KCQuery());
    if (!v.length) return YES;
    NSMutableDictionary *q = [KCQuery() mutableCopy];
    q[(__bridge id)kSecValueData] = [v dataUsingEncoding:NSUTF8StringEncoding];
    q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef)q, NULL) == errSecSuccess;
}

#pragma mark - store

@interface SFDownload : NSObject
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic, strong) SFApp *app;
@property (nonatomic) float progress;
@property (nonatomic, copy) void (^onProgress)(float);
@property (nonatomic, copy) void (^onDone)(NSURL *, NSString *);
@end
@implementation SFDownload
@end

@interface SFStore () <NSURLSessionDownloadDelegate, NSURLSessionTaskDelegate>
@property (nonatomic, readwrite) NSArray<SFApp *> *apps;
@property (nonatomic, readwrite) NSDictionary<NSString *, SFStatus *> *statuses;
@property (nonatomic, readwrite) NSDate *lastRefresh;
@property (nonatomic, readwrite) NSString *lastError;
@property (nonatomic, readwrite) NSArray<NSDictionary *> *popular;
@end

@implementation SFStore {
    NSURLSession *_api, *_dl;
    NSMutableDictionary<NSString *, SFDownload *> *_downloads; // by adamId
    NSMutableSet<NSString *> *_justRequested;
    BOOL _refreshing;
}

+ (instancetype)shared { static SFStore *s; static dispatch_once_t o; dispatch_once(&o, ^{ s = [SFStore new]; }); return s; }

- (instancetype)init {
    if ((self = [super init])) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        _owner = [d stringForKey:@"owner"] ?: @""; _repo = [d stringForKey:@"repo"] ?: @"shelf";
        _country = [d stringForKey:@"country"] ?: @"us";
        _token = KCRead() ?: @"";
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.defaultSessionConfiguration;
        c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _api = [NSURLSession sessionWithConfiguration:c];
        NSURLSessionConfiguration *dc = NSURLSessionConfiguration.defaultSessionConfiguration;
        dc.timeoutIntervalForResource = 3 * 3600;
        _dl = [NSURLSession sessionWithConfiguration:dc delegate:self delegateQueue:NSOperationQueue.mainQueue];
        _downloads = [NSMutableDictionary dictionary];
        _justRequested = [NSMutableSet set];
        _apps = @[]; _statuses = @{};
        [self loadCachedCatalog];
    }
    return self;
}

- (BOOL)configured { return _owner.length && _repo.length && _token.length; }

- (void)saveSettings {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setObject:_owner forKey:@"owner"]; [d setObject:_repo forKey:@"repo"]; [d setObject:_country.lowercaseString forKey:@"country"];
    KCWrite(_token);
}

- (NSString *)cacheDir {
    NSString *p = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Shelf"];
    [NSFileManager.defaultManager createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
    return p;
}
- (NSString *)ipaDir {
    // Documents/IPAs: also visible in the Files app (UIFileSharingEnabled), handy for Benstore's file picker
    NSString *p = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"IPAs"];
    [NSFileManager.defaultManager createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
    return p;
}

#pragma mark github

- (NSMutableURLRequest *)gh:(NSString *)path method:(NSString *)m {
    NSString *enc = [path stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:
        [NSString stringWithFormat:@"https://api.github.com/repos/%@/%@%@", _owner, _repo, enc]]];
    r.HTTPMethod = m;
    [r setValue:[@"Bearer " stringByAppendingString:_token] forHTTPHeaderField:@"Authorization"];
    [r setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [r setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    return r;
}

- (void)send:(NSURLRequest *)r done:(void (^)(NSInteger status, id json, NSData *data))done {
    [[_api dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger st = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : (err ? -1 : 0);
        id j = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ done(st, j, data); });
    }] resume];
}

- (void)testConnection:(void (^)(NSString *))done {
    if (!self.configured) { done(@"Fill in all three fields first."); return; }
    [self send:[self gh:@"" method:@"GET"] done:^(NSInteger st, id j, NSData *d) {
        if (st == 401) done(@"GitHub rejected the token.");
        else if (st == 404) done(@"Repo not found, or the token can't see it.");
        else if (st != 200) done([NSString stringWithFormat:@"GitHub error %ld.", (long)st]);
        else if (![j[@"private"] boolValue]) done(@"That repo is public. Make it private first: Shelf won't use a public repo.");
        else done(nil);
    }];
}

- (void)getRaw:(NSString *)path done:(void (^)(NSInteger st, NSData *data))done {
    NSMutableURLRequest *r = [self gh:[@"/contents/" stringByAppendingString:path] method:@"GET"];
    [r setValue:@"application/vnd.github.raw" forHTTPHeaderField:@"Accept"];
    [self send:r done:^(NSInteger st, id j, NSData *data) { done(st, data); }];
}

#pragma mark catalog

- (NSString *)catalogCache { return [[self cacheDir] stringByAppendingPathComponent:@"catalog.json"]; }

- (void)loadCachedCatalog {
    NSData *d = [NSData dataWithContentsOfFile:[self catalogCache]];
    if (d) [self applyCatalog:d];
}

- (void)applyCatalog:(NSData *)d {
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *a in j[@"apps"]) if ([a isKindOfClass:NSDictionary.class]) {
        SFApp *app = [SFApp fromCatalog:a];
        if (app.onShelf) [out addObject:app];
    }
    self.apps = out;
}

- (SFApp *)shelfAppForId:(NSString *)adamId {
    for (SFApp *a in _apps) if ([a.adamId isEqualToString:adamId]) return a;
    return nil;
}

- (void)refresh:(void (^)(void))done {
    if (!self.configured) { self.lastError = @"Not set up"; if (done) done(); return; }
    if (_refreshing) { if (done) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), done); return; }
    _refreshing = YES;
    dispatch_group_t g = dispatch_group_create();
    __block NSString *err = nil;

    dispatch_group_enter(g);
    [self getRaw:@"catalog.json" done:^(NSInteger st, NSData *data) {
        if (st == 200 && data) { [data writeToFile:[self catalogCache] atomically:YES]; [self applyCatalog:data]; }
        else if (st == 401) err = @"GitHub rejected the token";
        else if (st == 404) err = @"No catalog yet. Run shelfctl setup on the iPad";
        else if (st != 200) err = [NSString stringWithFormat:@"Couldn't reach GitHub (%ld)", (long)st];
        dispatch_group_leave(g);
    }];

    // live status: queue/ + status/
    // FIX: the two listings finish in either order, and the old merge was order-dependent: when
    // status/ came back first, a fresh queue entry never replaced an old ready/failed status (so a
    // re-request showed REFRESH/RETRY). Collect both separately and merge once at the end.
    NSMutableDictionary *st = [NSMutableDictionary dictionary];      // from status/
    NSMutableDictionary *queued = [NSMutableDictionary dictionary];  // from queue/
    dispatch_group_enter(g);
    [self send:[self gh:@"/contents/queue" method:@"GET"] done:^(NSInteger code, id j, NSData *d) {
        if ([j isKindOfClass:NSArray.class]) for (NSDictionary *f in j) {
            // FIX: guard odd entries; a nil name used to crash on st[nil] = s
            NSString *aid = [f isKindOfClass:NSDictionary.class] ? [S(f[@"name"]) stringByDeletingPathExtension] : nil;
            if (!aid.length) continue;
            SFStatus *s = [SFStatus new]; s.adamId = aid; s.state = SFRequestQueued; s.message = @"Waiting for the iPad";
            queued[aid] = s;
        }
        dispatch_group_leave(g);
    }];
    dispatch_group_enter(g);
    [self send:[self gh:@"/contents/status" method:@"GET"] done:^(NSInteger code, id j, NSData *d) {
        if (![j isKindOfClass:NSArray.class]) { dispatch_group_leave(g); return; }
        dispatch_group_t g2 = dispatch_group_create();
        for (NSDictionary *f in j) {
            if (![f isKindOfClass:NSDictionary.class] || !S(f[@"path"]).length) continue;   // FIX: nil path crashed stringByAppendingString:
            NSString *fileId = [S(f[@"name"]) stringByDeletingPathExtension];
            dispatch_group_enter(g2);
            [self getRaw:f[@"path"] done:^(NSInteger c2, NSData *data) {
                NSDictionary *sj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
                if ([sj isKindOfClass:NSDictionary.class]) {
                    SFStatus *s = [SFStatus new];
                    s.adamId = S(sj[@"adamId"]); s.name = S(sj[@"name"]); s.message = S(sj[@"message"]);
                    if (!s.adamId.length) s.adamId = fileId;   // status/<adamId>.json
                    if (!s.adamId.length) { dispatch_group_leave(g2); return; }
                    NSString *state = S(sj[@"state"]);
                    s.state = [state isEqualToString:@"ready"] ? SFRequestReady : ([state isEqualToString:@"failed"] || [state isEqualToString:@"skipped"]) ? SFRequestFailed : SFRequestWorking;
                    st[s.adamId] = s;   // callbacks all run on main
                }
                dispatch_group_leave(g2);
            }];
        }
        dispatch_group_notify(g2, dispatch_get_main_queue(), ^{ dispatch_group_leave(g); });
    }];

    dispatch_group_notify(g, dispatch_get_main_queue(), ^{
        self->_refreshing = NO;
        // a fresh queue entry beats an old finished status; a working status beats the queue entry
        [queued enumerateKeysAndObjectsUsingBlock:^(NSString *aid, SFStatus *q, BOOL *stop) {
            SFStatus *s = st[aid];
            if (!s || s.state != SFRequestWorking) st[aid] = q;
        }];
        self.statuses = st;
        [self->_justRequested minusSet:[NSSet setWithArray:st.allKeys]];
        self.lastError = err;
        self.lastRefresh = [NSDate date];
        [NSNotificationCenter.defaultCenter postNotificationName:SFCatalogChanged object:nil];
        if (done) done();
    });
}

- (SFRequestState)requestStateFor:(NSString *)adamId {
    SFStatus *s = _statuses[adamId];
    if (s) return s.state;
    return [_justRequested containsObject:adamId] ? SFRequestQueued : SFRequestNone;
}

#pragma mark app store

- (void)searchAppStore:(NSString *)term done:(void (^)(NSArray<SFApp *> *))done {
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
    c.queryItems = @[ [NSURLQueryItem queryItemWithName:@"term" value:term],
                      [NSURLQueryItem queryItemWithName:@"entity" value:@"software"],
                      [NSURLQueryItem queryItemWithName:@"country" value:_country ?: @"us"],
                      [NSURLQueryItem queryItemWithName:@"limit" value:@"25"] ];
    [[_api dataTaskWithURL:c.URL completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        NSArray *res = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil][@"results"] : nil;
        NSMutableArray *out = [NSMutableArray array];
        for (NSDictionary *d in res) [out addObject:[SFApp fromITunes:d]];
        dispatch_async(dispatch_get_main_queue(), ^{ done(out); });
    }] resume];
}

- (void)requestApp:(SFApp *)app done:(void (^)(NSString *))done {
    if (!self.configured) { done(@"Set up your shelf in Settings first."); return; }
    NSDictionary *body = @{ @"adamId": app.adamId, @"from": @"Shelf app", @"name": app.name ?: @"",
                            @"requestedAt": [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]] };
    NSData *content = [NSJSONSerialization dataWithJSONObject:body options:NSJSONWritingPrettyPrinted error:nil];
    NSString *path = [NSString stringWithFormat:@"/contents/queue/%@.json", app.adamId];
    // fetch sha first in case an old request file is still there
    [self send:[self gh:path method:@"GET"] done:^(NSInteger st, id j, NSData *d) {
        NSMutableDictionary *put = [@{ @"message": [NSString stringWithFormat:@"request %@", app.name],
                                       @"content": [content base64EncodedStringWithOptions:0] } mutableCopy];
        if (st == 200 && [j isKindOfClass:NSDictionary.class] && j[@"sha"]) put[@"sha"] = j[@"sha"];
        NSMutableURLRequest *r = [self gh:path method:@"PUT"];
        r.HTTPBody = [NSJSONSerialization dataWithJSONObject:put options:0 error:nil];
        [self send:r done:^(NSInteger st2, id j2, NSData *d2) {
            if (st2 == 200 || st2 == 201) {
                [self->_justRequested addObject:app.adamId];
                [NSNotificationCenter.defaultCenter postNotificationName:SFCatalogChanged object:nil];
                done(nil);
            } else done([NSString stringWithFormat:@"Couldn't add the request (GitHub %ld). Does the token have Contents: read & write?", (long)st2]);
        }];
    }];
}

- (void)requestApps:(NSArray<SFApp *> *)apps done:(void (^)(NSUInteger, NSString *))done {
    __block NSUInteger i = 0, ok = 0; __block NSString *lastErr = nil;
    __block void (^next)(void) = nil;
    next = ^{   // deliberately self-retaining until the last request, then released
        if (i >= apps.count) { done(ok, lastErr); next = nil; return; }
        SFApp *a = apps[i++];
        [self requestApp:a done:^(NSString *err) { if (err) lastErr = err; else ok++; next(); }];
    };
    next();
}

#pragma mark popular

- (NSString *)popularCache { return [[self cacheDir] stringByAppendingPathComponent:@"popular.json"]; }

- (void)buildPopularFrom:(NSArray *)results {
    NSMutableDictionary *byBundle = [NSMutableDictionary dictionary];
    for (NSDictionary *r in results) if ([r isKindOfClass:NSDictionary.class] && r[@"bundleId"]) byBundle[[r[@"bundleId"] lowercaseString]] = r;
    NSMutableArray *secs = [NSMutableArray array];
    for (NSDictionary *sec in SHPopularSections()) {
        NSMutableArray *apps = [NSMutableArray array];
        for (NSString *bid in sec[@"ids"]) { NSDictionary *r = byBundle[bid.lowercaseString]; if (r) [apps addObject:[SFApp fromITunes:r]]; }
        if (apps.count) [secs addObject:@{ @"title": sec[@"title"], @"apps": apps }];
    }
    self.popular = secs;
}

- (void)lookupBundles:(NSArray<NSString *> *)ids done:(void (^)(NSArray *results))done {
    NSURLComponents *c = [NSURLComponents componentsWithString:@"https://itunes.apple.com/lookup"];
    c.queryItems = @[ [NSURLQueryItem queryItemWithName:@"bundleId" value:[ids componentsJoinedByString:@","]],
                      [NSURLQueryItem queryItemWithName:@"country" value:_country ?: @"us"],
                      [NSURLQueryItem queryItemWithName:@"entity" value:@"software"] ];
    [[_api dataTaskWithURL:c.URL completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
        NSArray *res = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil][@"results"] : nil;
        done([res isKindOfClass:NSArray.class] ? res : @[]);
    }] resume];
}

- (void)loadPopular:(void (^)(void))done {
    if (!self.popular.count) {
        NSData *d = [NSData dataWithContentsOfFile:[self popularCache]];
        if (d) [self buildPopularFrom:[NSJSONSerialization JSONObjectWithData:d options:0 error:nil]];
    }
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *sec in SHPopularSections()) [ids addObjectsFromArray:sec[@"ids"]];
    void (^finish)(NSArray *) = ^(NSArray *res) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (res.count) {
                [[NSJSONSerialization dataWithJSONObject:res options:0 error:nil] writeToFile:[self popularCache] atomically:YES];
                [self buildPopularFrom:res];
            }
            if (done) done();
        });
    };
    [self lookupBundles:ids done:^(NSArray *batch) {
        if (batch.count * 2 >= ids.count) { finish(batch); return; }
        // batch didn't take (or one bad id spoiled it): one lookup per app
        NSMutableArray *out = [NSMutableArray array];
        dispatch_group_t g = dispatch_group_create();
        for (NSString *bid in ids) {
            dispatch_group_enter(g);
            [self lookupBundles:@[bid] done:^(NSArray *one) {
                if (one.count) @synchronized (out) { [out addObject:one.firstObject]; }
                dispatch_group_leave(g);
            }];
        }
        dispatch_group_notify(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ finish(out); });
    }];
}

#pragma mark downloads

// FIX: the file name comes from the catalog. An empty assetName made the destination the IPAs
// folder itself, so finishing a download did removeItemAtPath:<Documents/IPAs> and wiped every
// saved IPA; a name with "/" or ".." could escape the folder. Use a safe last path component.
static NSString *IPAName(SFApp *app) {
    NSString *n = app.assetName.lastPathComponent;
    if (!n.length || [n isEqualToString:@"."] || [n isEqualToString:@".."] || [n isEqualToString:@"/"])
        n = app.adamId.length ? [app.adamId stringByAppendingPathExtension:@"ipa"] : nil;
    return n;
}

- (NSURL *)localIPAFor:(SFApp *)app {
    NSString *name = IPAName(app);
    if (!name.length) return nil;
    NSString *p = [[self ipaDir] stringByAppendingPathComponent:name];
    return [NSFileManager.defaultManager fileExistsAtPath:p] ? [NSURL fileURLWithPath:p] : nil;
}
- (BOOL)isDownloading:(SFApp *)app { return _downloads[app.adamId] != nil; }
- (float)progressFor:(SFApp *)app { return _downloads[app.adamId].progress; }

- (void)download:(SFApp *)app progress:(void (^)(float))progress done:(void (^)(NSURL *, NSString *))done {
    NSURL *have = [self localIPAFor:app];
    if (have) { done(have, nil); return; }
    SFDownload *existing = _downloads[app.adamId];
    // later callers only mirror progress; the tap that started it owns the completion
    if (existing) { existing.onProgress = progress; return; }

    NSMutableURLRequest *r = [self gh:[NSString stringWithFormat:@"/releases/assets/%lld", app.assetId] method:@"GET"];
    [r setValue:@"application/octet-stream" forHTTPHeaderField:@"Accept"];
    SFDownload *dl = [SFDownload new];
    dl.app = app; dl.onProgress = progress; dl.onDone = done;
    dl.task = [_dl downloadTaskWithRequest:r];
    dl.task.taskDescription = app.adamId;
    _downloads[app.adamId] = dl;
    [dl.task resume];
}

- (void)cancelDownload:(SFApp *)app { [_downloads[app.adamId].task cancel]; }
- (void)deleteDownload:(SFApp *)app { NSURL *u = [self localIPAFor:app]; if (u) [NSFileManager.defaultManager removeItemAtURL:u error:nil]; }

// GitHub redirects asset downloads to a pre-signed storage URL; it must NOT carry our token.
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)resp
        newRequest:(NSURLRequest *)req completionHandler:(void (^)(NSURLRequest *))handler {
    NSMutableURLRequest *m = [req mutableCopy];
    if (![m.URL.host hasSuffix:@"api.github.com"]) [m setValue:nil forHTTPHeaderField:@"Authorization"];
    handler(m);
}

- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)b
 totalBytesWritten:(int64_t)w totalBytesExpectedToWrite:(int64_t)total {
    SFDownload *dl = _downloads[t.taskDescription];
    long long expected = total > 0 ? total : dl.app.assetSize;
    dl.progress = expected > 0 ? (float)MIN(1.0, (double)w / expected) : 0;   // assetSize can be stale
    if (dl.onProgress) dl.onProgress(dl.progress);
}

- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)loc {
    SFDownload *dl = _downloads[t.taskDescription];
    NSInteger st = [t.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)t.response).statusCode : 0;
    if (st != 200) { objc_setAssociatedObject(t, "err", @(st), OBJC_ASSOCIATION_RETAIN); return; }
    NSString *name = dl ? IPAName(dl.app) : nil;
    if (!name.length) return;   // unknown task / no usable name: let didComplete report "missing"
    NSString *dest = [[self ipaDir] stringByAppendingPathComponent:name];
    [NSFileManager.defaultManager removeItemAtPath:dest error:nil];
    [NSFileManager.defaultManager moveItemAtURL:loc toURL:[NSURL fileURLWithPath:dest] error:nil];
}

- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)error {
    SFDownload *dl = _downloads[t.taskDescription];
    if (!dl) return;
    [_downloads removeObjectForKey:t.taskDescription];
    NSNumber *httpErr = objc_getAssociatedObject(t, "err");
    NSURL *file = [self localIPAFor:dl.app];
    NSString *msg = nil;
    if (error.code == NSURLErrorCancelled) msg = @"cancelled";
    else if (error) msg = error.localizedDescription;
    else if (httpErr) msg = [NSString stringWithFormat:@"GitHub returned %@ for this IPA. Try refreshing the shelf.", httpErr];
    else if (!file) msg = @"Download finished but the file is missing.";
    if (dl.onDone) dl.onDone(msg ? nil : file, msg);
}
@end

#pragma mark - images

void SFLoadImage(NSString *url, UIImageView *iv) {
    static NSCache *cache; static NSURLSession *sess; static dispatch_once_t o;
    dispatch_once(&o, ^{ cache = [NSCache new]; cache.countLimit = 300;
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.defaultSessionConfiguration;
        c.URLCache = [[NSURLCache alloc] initWithMemoryCapacity:20 << 20 diskCapacity:200 << 20 diskPath:@"shelf-img"];
        sess = [NSURLSession sessionWithConfiguration:c]; });
    objc_setAssociatedObject(iv, "url", url, OBJC_ASSOCIATION_COPY);
    if (!url.length) { iv.image = nil; return; }
    UIImage *hit = [cache objectForKey:url];
    if (hit) { iv.image = hit; return; }
    iv.image = nil;
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return;   // FIX: dataTaskWithURL:nil throws (bad icon/screenshot string in the catalog)
    [[sess dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        UIImage *img = d ? [UIImage imageWithData:d] : nil;
        if (!img) return;
        [cache setObject:img forKey:url];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([objc_getAssociatedObject(iv, "url") isEqualToString:url]) {
                iv.image = img;
                iv.alpha = 0; [UIView animateWithDuration:0.2 animations:^{ iv.alpha = 1; }];
            }
        });
    }] resume];
}

NSString *SFBytes(long long b) {
    return [NSByteCountFormatter stringFromByteCount:b countStyle:NSByteCountFormatterCountStyleFile];
}
