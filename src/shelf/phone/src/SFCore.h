// Shelf — iPhone app. Reads your private GitHub shelf, downloads decrypted IPAs, hands them to Benstore.
#import <UIKit/UIKit.h>

extern NSString *const SFCatalogChanged;   // posted on main when catalog/status refresh
extern UIColor *SFAccent(void);

@interface SFApp : NSObject
@property (nonatomic, copy) NSString *adamId, *bundleId, *name, *seller, *version, *minOS, *genre, *icon,
                                     *desc, *releaseNotes, *contentRating, *assetName, *addedAt, *updatedAt;
@property (nonatomic, copy) NSArray<NSString *> *screenshots;
@property (nonatomic) double rating;
@property (nonatomic) NSInteger ratingCount;
@property (nonatomic) long long assetId, assetSize;
@property (nonatomic) BOOL onShelf;               // NO = App Store search result, not stocked yet
+ (instancetype)fromCatalog:(NSDictionary *)d;
+ (instancetype)fromITunes:(NSDictionary *)d;
@end

typedef NS_ENUM(NSInteger, SFRequestState) { SFRequestNone, SFRequestQueued, SFRequestWorking, SFRequestReady, SFRequestFailed };

@interface SFStatus : NSObject
@property (nonatomic) SFRequestState state;
@property (nonatomic, copy) NSString *message, *name, *adamId;
@end

@interface SFStore : NSObject
+ (instancetype)shared;
// settings
@property (nonatomic, copy) NSString *owner, *repo, *country;
@property (nonatomic, copy) NSString *token;      // stored in the keychain
@property (nonatomic, readonly) BOOL configured;
- (void)saveSettings;
- (void)testConnection:(void (^)(NSString *errorOrNil))done;

// data
@property (nonatomic, readonly) NSArray<SFApp *> *apps;            // catalog, newest first
@property (nonatomic, readonly) NSDictionary<NSString *, SFStatus *> *statuses;
@property (nonatomic, readonly) NSDate *lastRefresh;
@property (nonatomic, readonly) NSString *lastError;
- (void)refresh:(void (^)(void))done;
- (SFApp *)shelfAppForId:(NSString *)adamId;
- (SFRequestState)requestStateFor:(NSString *)adamId;

- (void)searchAppStore:(NSString *)term done:(void (^)(NSArray<SFApp *> *results))done;
- (void)requestApp:(SFApp *)app done:(void (^)(NSString *errorOrNil))done;
// requests several, one after another (parallel commits to the same branch would collide)
- (void)requestApps:(NSArray<SFApp *> *)apps done:(void (^)(NSUInteger ok, NSString *lastError))done;

// built-in Popular list: @[ @{ @"title": NSString, @"apps": NSArray<SFApp *> } ]
@property (nonatomic, readonly) NSArray<NSDictionary *> *popular;
- (void)loadPopular:(void (^)(void))done;

// downloads
- (NSURL *)localIPAFor:(SFApp *)app;                                  // nil if not downloaded
- (BOOL)isDownloading:(SFApp *)app;
- (float)progressFor:(SFApp *)app;
- (void)download:(SFApp *)app progress:(void (^)(float p))progress done:(void (^)(NSURL *file, NSString *error))done;
- (void)cancelDownload:(SFApp *)app;
- (void)deleteDownload:(SFApp *)app;
@end

// image cache
void SFLoadImage(NSString *url, UIImageView *into);
NSString *SFBytes(long long b);
