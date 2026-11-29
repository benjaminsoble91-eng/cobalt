#import "SHCommon.h"
#import <spawn.h>
#import <sys/wait.h>
#include <sys/stat.h>

extern char **environ;

#pragma mark - log

void SHLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    static NSDateFormatter *df; static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss"; });
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    fputs(line.UTF8String, stderr);
    @synchronized ([NSFileManager class]) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSDictionary *a = [fm attributesOfItemAtPath:SH_LOG error:nil];
        if (a.fileSize > 2 * 1024 * 1024) { // keep the log small: roll at 2 MB
            [fm removeItemAtPath:[SH_LOG stringByAppendingString:@".1"] error:nil];
            [fm moveItemAtPath:SH_LOG toPath:[SH_LOG stringByAppendingString:@".1"] error:nil];
        }
        FILE *f = fopen(SH_LOG.UTF8String, "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
        // shelfctl over SSH runs as root: a log it creates (or rolls) would be root-owned and
        // shelfd (mobile) could never write to it again
        if (geteuid() == 0) chown(SH_LOG.UTF8String, 501, 501);
    }
}

#pragma mark - step tracking

static NSString *gStep; static NSDate *gStepAt;
void SHStep(NSString *step) {
    @synchronized ([SHConfig class]) { gStep = [step copy]; gStepAt = [NSDate date]; }
}
NSString *SHCurrentStep(NSTimeInterval *secs) {
    @synchronized ([SHConfig class]) {
        if (secs) *secs = gStepAt ? -[gStepAt timeIntervalSinceNow] : 0;
        return gStep;
    }
}

#pragma mark - config

@implementation SHConfig
+ (instancetype)load {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:SH_CONFIG];
    if (![d[@"owner"] length] || ![d[@"repo"] length] || ![d[@"token"] length]) return nil;
    SHConfig *c = [SHConfig new];
    c.owner = d[@"owner"]; c.repo = d[@"repo"]; c.token = d[@"token"];
    c.country = [d[@"country"] length] ? d[@"country"] : @"us";
    c.pollSeconds = [d[@"pollSeconds"] integerValue] ?: 120;
    if (c.pollSeconds < 30) c.pollSeconds = 30; // 0/negative would spin the loop and hammer GitHub's rate limit
    c.autoUpdate = d[@"autoUpdate"] ? [d[@"autoUpdate"] boolValue] : YES;
    c.removeAfter = d[@"removeAfter"] ? [d[@"removeAfter"] boolValue] : YES;
    return c;
}
- (BOOL)save:(NSError **)err {
    [NSFileManager.defaultManager createDirectoryAtPath:SH_ROOT withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *d = @{ @"owner": self.owner ?: @"", @"repo": self.repo ?: @"", @"token": self.token ?: @"",
                         @"country": self.country ?: @"us", @"pollSeconds": @(self.pollSeconds ?: 120),
                         @"autoUpdate": @(self.autoUpdate), @"removeAfter": @(self.removeAfter) };
    BOOL ok = [d writeToURL:[NSURL fileURLWithPath:SH_CONFIG] error:err];
    if (ok) { chmod(SH_CONFIG.UTF8String, 0600); chown(SH_CONFIG.UTF8String, 501, 501); chown(SH_ROOT.UTF8String, 501, 501); }
    return ok;
}
@end

#pragma mark - http

@implementation SHResponse
- (id)json { return self.body.length ? [NSJSONSerialization JSONObjectWithData:self.body options:0 error:nil] : nil; }
@end

static NSURLSession *SHSession(void) {
    static NSURLSession *s; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *c = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        c.URLCache = nil;   // GitHub's contents API is cacheable; a stale sha makes every PUT 409
        c.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
        // big IPAs: this caps the WHOLE transfer, and 1 hour cut off ~2 GB uploads on Wi-Fi slower
        // than ~4.5 Mbit/s. Stalls are still caught by each request's idle timeoutInterval.
        c.timeoutIntervalForResource = 6 * 60 * 60;
        c.HTTPMaximumConnectionsPerHost = 4;
        s = [NSURLSession sessionWithConfiguration:c];
    });
    return s;
}

static SHResponse *SHFinish(NSData *data, NSURLResponse *resp, NSError *error) {
    SHResponse *r = [SHResponse new];
    r.body = data; r.error = error;
    if ([resp isKindOfClass:NSHTTPURLResponse.class]) {
        r.status = ((NSHTTPURLResponse *)resp).statusCode;
        r.headers = ((NSHTTPURLResponse *)resp).allHeaderFields;
    }
    return r;
}

SHResponse *SHRequest(NSString *method, NSString *url, NSDictionary *headers, NSData *body, NSTimeInterval timeout) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = method; req.HTTPBody = body; req.timeoutInterval = timeout ?: 60;
    req.cachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    [req setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
    [headers enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { [req setValue:v forHTTPHeaderField:k]; }];
    __block SHResponse *out;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[SHSession() dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        out = SHFinish(d, r, e); dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return out;
}

SHResponse *SHUploadFile(NSString *url, NSDictionary *headers, NSString *filePath) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST"; req.timeoutInterval = 60 * 60;
    [headers enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { [req setValue:v forHTTPHeaderField:k]; }];
    __block SHResponse *out;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[SHSession() uploadTaskWithRequest:req fromFile:[NSURL fileURLWithPath:filePath]
                     completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        out = SHFinish(d, r, e); dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return out;
}

#pragma mark - github

@implementation SHGitHub {
    SHConfig *_c;
}
- (instancetype)initWithConfig:(SHConfig *)cfg { if ((self = [super init])) _c = cfg; return self; }

- (NSDictionary *)hdr {
    return @{ @"Authorization": [@"Bearer " stringByAppendingString:_c.token],
              @"Accept": @"application/vnd.github+json",
              @"X-GitHub-Api-Version": @"2022-11-28",
              @"User-Agent": @"shelfd/" SH_VERSION };
}
- (NSString *)api:(NSString *)path {
    return [NSString stringWithFormat:@"https://api.github.com/repos/%@/%@%@", _c.owner, _c.repo, path];
}
static NSString *SHEsc(NSString *p) {
    return [p stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
}

- (NSError *)checkAccess {
    SHResponse *r = SHRequest(@"GET", [self api:@""], [self hdr], nil, 30);
    if (r.error) return r.error;
    if (r.status == 401) return [NSError errorWithDomain:@"Shelf" code:401 userInfo:@{NSLocalizedDescriptionKey: @"GitHub token rejected"}];
    if (r.status == 404) return [NSError errorWithDomain:@"Shelf" code:404 userInfo:@{NSLocalizedDescriptionKey: @"Repo not found (or token can't see it)"}];
    NSDictionary *j = [r json];
    if (![j[@"private"] boolValue])
        return [NSError errorWithDomain:@"Shelf" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Repo is PUBLIC. Shelf only works with a private repo, make it private first."}];
    if (j[@"permissions"] && ![j[@"permissions"][@"push"] boolValue])
        return [NSError errorWithDomain:@"Shelf" code:403 userInfo:@{NSLocalizedDescriptionKey: @"Token can't write to the repo (needs Contents: read & write)"}];
    return nil;
}

- (NSArray<NSDictionary *> *)listDir:(NSString *)path {
    SHResponse *r = SHRequest(@"GET", [self api:[@"/contents/" stringByAppendingString:SHEsc(path)]], [self hdr], nil, 30);
    if (r.status != 200) return @[];
    id j = [r json];
    return [j isKindOfClass:NSArray.class] ? j : @[];
}

- (NSData *)getFile:(NSString *)path sha:(NSString **)sha { return [self getFile:path sha:sha status:NULL]; }

- (NSData *)getFile:(NSString *)path sha:(NSString **)sha status:(NSInteger *)status {
    SHResponse *r = SHRequest(@"GET", [self api:[@"/contents/" stringByAppendingString:SHEsc(path)]], [self hdr], nil, 30);
    if (status) *status = r.status; // 0 = network error
    if (r.status != 200) { if (sha) *sha = nil; return nil; }
    NSDictionary *j = [r json];
    if (![j isKindOfClass:NSDictionary.class]) { if (sha) *sha = nil; if (status) *status = 0; return nil; } // a dir, or bad JSON
    if (sha) *sha = j[@"sha"];
    NSString *b64 = [j[@"content"] stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    NSData *d = b64.length ? [[NSData alloc] initWithBase64EncodedString:b64 options:0] : nil;
    if (!d && [j[@"download_url"] length]) { // >1 MB files come back without inline content
        NSMutableDictionary *h = [[self hdr] mutableCopy]; h[@"Accept"] = @"application/vnd.github.raw";
        SHResponse *raw = SHRequest(@"GET", [self api:[@"/contents/" stringByAppendingString:SHEsc(path)]], h, nil, 60);
        if (raw.status == 200) d = raw.body;
        else if (status) *status = raw.status ?: -1; // content couldn't be fetched: not a real (empty) file
    }
    return d ?: [NSData data];
}

static NSMutableDictionary<NSString *, NSString *> *SHKnownSha(void) {
    static NSMutableDictionary *d; static dispatch_once_t o; dispatch_once(&o, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}

- (BOOL)putFile:(NSString *)path data:(NSData *)data message:(NSString *)msg {
    for (int attempt = 0; attempt < 4; attempt++) { // retry on sha races
        NSString *sha = nil; [self getFile:path sha:&sha];
        @synchronized (SHKnownSha()) { if (attempt == 0 && SHKnownSha()[path]) sha = SHKnownSha()[path]; }
        NSMutableDictionary *b = [@{ @"message": msg, @"content": [data base64EncodedStringWithOptions:0] } mutableCopy];
        if (sha) b[@"sha"] = sha;
        SHResponse *r = SHRequest(@"PUT", [self api:[@"/contents/" stringByAppendingString:SHEsc(path)]], [self hdr], SHJSON(b), 60);
        if (r.status == 200 || r.status == 201) {
            NSString *newSha = [r json][@"content"][@"sha"];
            @synchronized (SHKnownSha()) { if (newSha) SHKnownSha()[path] = newSha; }
            return YES;
        }
        SHLog(@"github put %@ -> %ld %@", path, (long)r.status, r.error ?: [[NSString alloc] initWithData:r.body encoding:4]);
        if (r.status != 409 && r.status != 422) break;
        sleep(2);
    }
    return NO;
}

- (BOOL)deleteFile:(NSString *)path sha:(NSString *)sha message:(NSString *)msg {
    @synchronized (SHKnownSha()) { [SHKnownSha() removeObjectForKey:path]; }
    SHResponse *r = SHRequest(@"DELETE", [self api:[@"/contents/" stringByAppendingString:SHEsc(path)]], [self hdr],
                              SHJSON(@{ @"message": msg, @"sha": sha ?: @"" }), 30);
    return r.status == 200;
}

- (NSDictionary *)releaseForTag:(NSString *)tag create:(BOOL)create title:(NSString *)title {
    SHResponse *r = SHRequest(@"GET", [self api:[@"/releases/tags/" stringByAppendingString:SHEsc(tag)]], [self hdr], nil, 30);
    if (r.status == 200) return [r json];
    if (!create) return nil;
    r = SHRequest(@"POST", [self api:@"/releases"], [self hdr],
                  SHJSON(@{ @"tag_name": tag, @"name": title ?: tag, @"body": @"Stocked by shelfd.", @"draft": @NO, @"prerelease": @NO }), 30);
    if (r.status == 201) return [r json];
    SHLog(@"github create release %@ -> %ld %@", tag, (long)r.status, [[NSString alloc] initWithData:r.body encoding:4]);
    return nil;
}

- (NSDictionary *)uploadAsset:(NSString *)filePath name:(NSString *)name toRelease:(NSDictionary *)rel {
    // Only an asset with the same name has to go first (GitHub rejects duplicate names). The rest
    // are deleted after the new upload lands: deleting first meant a failed upload left the catalog
    // pointing at an asset that no longer exists, so the phone couldn't install the old version either.
    for (NSDictionary *a in rel[@"assets"])
        if ([a[@"name"] isEqualToString:name])
            SHRequest(@"DELETE", [self api:[NSString stringWithFormat:@"/releases/assets/%@", a[@"id"]]], [self hdr], nil, 30);
    NSMutableDictionary *h = [[self hdr] mutableCopy];
    h[@"Content-Type"] = @"application/octet-stream";
    // URLQueryAllowedCharacterSet leaves '&', '+', '=' alone, which would cut or change the name
    NSCharacterSet *unreserved = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *url = [NSString stringWithFormat:@"https://uploads.github.com/repos/%@/%@/releases/%@/assets?name=%@",
                     _c.owner, _c.repo, rel[@"id"], [name stringByAddingPercentEncodingWithAllowedCharacters:unreserved]];
    SHResponse *r = SHUploadFile(url, h, filePath);
    if (r.status == 201) {
        NSDictionary *asset = [r json];
        for (NSDictionary *a in rel[@"assets"])
            if (![a[@"name"] isEqualToString:name] && ![[a[@"id"] description] isEqualToString:[asset[@"id"] description]])
                SHRequest(@"DELETE", [self api:[NSString stringWithFormat:@"/releases/assets/%@", a[@"id"]]], [self hdr], nil, 30);
        return asset;
    }
    SHLog(@"github upload %@ -> %ld %@ %@", name, (long)r.status, r.error, [[NSString alloc] initWithData:r.body encoding:4]);
    return nil;
}
@end

#pragma mark - itunes lookup

NSDictionary *SHLookup(NSString *adamId, NSString *country) {
    NSString *u = [NSString stringWithFormat:@"https://itunes.apple.com/lookup?id=%@&country=%@&entity=software", adamId, country ?: @"us"];
    SHResponse *r = SHRequest(@"GET", u, @{ @"User-Agent": @"shelfd/" SH_VERSION }, nil, 30);
    NSArray *res = [r json][@"results"];
    return res.count ? res.firstObject : nil;
}

static NSArray *SHLookupBundleBatch(NSArray<NSString *> *ids, NSString *country) {
    NSString *u = [NSString stringWithFormat:@"https://itunes.apple.com/lookup?bundleId=%@&country=%@&entity=software",
                   [[ids componentsJoinedByString:@","] stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet], country ?: @"us"];
    SHResponse *r = SHRequest(@"GET", u, @{ @"User-Agent": @"shelfd/" SH_VERSION }, nil, 30);
    NSArray *res = [r json][@"results"];
    return [res isKindOfClass:NSArray.class] ? res : @[];
}

NSArray<NSDictionary *> *SHLookupBundles(NSArray<NSString *> *ids, NSString *country) {
    NSArray *batch = SHLookupBundleBatch(ids, country);
    if (batch.count * 2 >= ids.count) return batch;
    // batch didn't take (or one bad id spoiled it): look each up on its own, a few at a time
    NSMutableArray *out = [NSMutableArray array];
    dispatch_semaphore_t gate = dispatch_semaphore_create(6);
    dispatch_group_t g = dispatch_group_create();
    for (NSString *bid in ids) {
        dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSArray *one = SHLookupBundleBatch(@[bid], country);
            if (one.count) @synchronized (out) { [out addObject:one.firstObject]; }
            dispatch_semaphore_signal(gate);
        });
    }
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    return out;
}

NSString *SHParseAdamId(NSString *s) {
    s = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"(?:id)?(\\d{6,})" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    return m ? [s substringWithRange:[m rangeAtIndex:1]] : nil;
}

#pragma mark - misc

NSString *SHNowISO(void) {
    static NSISO8601DateFormatter *f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSISO8601DateFormatter new]; });
    return [f stringFromDate:[NSDate date]];
}

NSData *SHJSON(id obj) {
    return [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
}

// Single-quote a string for /bin/sh: wrap in '…' and turn every ' into '\'' so nothing inside
// (spaces, $, `, ;, quotes) is ever interpreted by the shell.
static NSString *SHShellQuote(NSString *s) {
    return [NSString stringWithFormat:@"'%@'", [(s ?: @"") stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

int SHRun(NSArray<NSString *> *argv, NSString *cwd, NSString **output) {
    if (output) *output = @"";
    NSMutableArray *quoted = [NSMutableArray array];
    for (NSString *a in argv) [quoted addObject:SHShellQuote(a)];
    // cwd is quoted the same way as the args (it used to be dropped in raw between '…')
    NSString *script = [NSString stringWithFormat:@"cd %@ && %@ 2>&1", SHShellQuote(cwd ?: @"/"), [quoted componentsJoinedByString:@" "]];

    int fds[2];
    if (pipe(fds) != 0) return -1;
    posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    const char *sh = "/var/jb/bin/sh";
    char *args[] = { (char *)sh, "-c", (char *)script.UTF8String, NULL };
    // make sure Procursus tools resolve
    setenv("PATH", "/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/sbin:/usr/bin:/bin:/usr/sbin:/sbin", 1);
    pid_t pid; int rc = posix_spawn(&pid, sh, &fa, NULL, args, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    NSMutableData *buf = [NSMutableData data];
    char tmp[4096]; ssize_t n;
    while ((n = read(fds[0], tmp, sizeof tmp)) > 0) [buf appendBytes:tmp length:n];
    close(fds[0]);
    if (rc != 0) return -1;
    int st = 0; waitpid(pid, &st, 0);
    if (output) *output = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding] ?: @"";
    return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}
