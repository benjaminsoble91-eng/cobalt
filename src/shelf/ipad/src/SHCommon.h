// Shelf — shared bits for shelfd and shelfctl (iPad, iOS 15 rootless / Dopamine)
#import <Foundation/Foundation.h>

#define SH_ROOT        @"/var/jb/var/mobile/Library/Shelf"
#define SH_CONFIG      SH_ROOT @"/config.plist"
#define SH_LOG         SH_ROOT @"/shelfd.log"
#define SH_WORK        SH_ROOT @"/work"
#define SH_KICK_NOTIFY "com.mymculture.shelf.kick"
#define SH_SKIP_NOTIFY "com.mymculture.shelf.skip"
#define SH_SKIP_FILE   SH_ROOT @"/skip"
#define SH_VERSION     @"1.7.3"

void SHLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

// What shelfd is doing right now (for the stall watchdog); nil when idle.
void SHStep(NSString *step);
NSString *SHCurrentStep(NSTimeInterval *secondsOnIt);

// ---------- config ----------
@interface SHConfig : NSObject
@property (nonatomic, copy) NSString *owner;     // GitHub user/org
@property (nonatomic, copy) NSString *repo;      // private repo name
@property (nonatomic, copy) NSString *token;     // fine-grained token (contents + releases: read/write)
@property (nonatomic, copy) NSString *country;   // App Store country, e.g. "us"
@property (nonatomic) NSInteger pollSeconds;     // queue poll interval
@property (nonatomic) BOOL autoUpdate;           // re-fetch shelf apps when the App Store has a newer version
@property (nonatomic) BOOL removeAfter;          // uninstall the app from the iPad after decrypting
+ (instancetype)load;                            // nil if not set up
- (BOOL)save:(NSError **)err;
@end

// ---------- tiny synchronous HTTP ----------
@interface SHResponse : NSObject
@property (nonatomic) NSInteger status;
@property (nonatomic, strong) NSData *body;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, strong) NSDictionary *headers;
- (id)json;
@end

SHResponse *SHRequest(NSString *method, NSString *url, NSDictionary *headers, NSData *body, NSTimeInterval timeout);
SHResponse *SHUploadFile(NSString *url, NSDictionary *headers, NSString *filePath);

// ---------- GitHub (private repo = the shelf) ----------
@interface SHGitHub : NSObject
- (instancetype)initWithConfig:(SHConfig *)cfg;
- (NSError *)checkAccess;                                       // repo reachable + private + writable
- (NSArray<NSDictionary *> *)listDir:(NSString *)path;          // contents API entries, [] if missing
- (NSData *)getFile:(NSString *)path sha:(NSString **)sha;      // nil if missing
// Same, but also reports the HTTP status (404 = really missing; anything else non-200 = couldn't
// read it). Callers that overwrite a file when it "doesn't exist" must check this.
- (NSData *)getFile:(NSString *)path sha:(NSString **)sha status:(NSInteger *)status;
- (BOOL)putFile:(NSString *)path data:(NSData *)data message:(NSString *)msg;
- (BOOL)deleteFile:(NSString *)path sha:(NSString *)sha message:(NSString *)msg;
- (NSDictionary *)releaseForTag:(NSString *)tag create:(BOOL)create title:(NSString *)title;
- (NSDictionary *)uploadAsset:(NSString *)filePath name:(NSString *)name toRelease:(NSDictionary *)rel;
@end

// ---------- iTunes public lookup ----------
NSDictionary *SHLookup(NSString *adamId, NSString *country);
NSArray<NSDictionary *> *SHLookupBundles(NSArray<NSString *> *bundleIds, NSString *country);
NSString *SHParseAdamId(NSString *linkOrId);

// ---------- helpers ----------
NSString *SHNowISO(void);
NSData *SHJSON(id obj);
int SHRun(NSArray<NSString *> *argv, NSString *cwd, NSString **output);
