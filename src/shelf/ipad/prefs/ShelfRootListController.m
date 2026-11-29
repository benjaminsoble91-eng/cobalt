// Shelf page in the iPad's Settings app: everything shelfctl did, no terminal.
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import "../src/SHCommon.h"
#include <notify.h>
#include <sys/stat.h>

@interface ShelfRootListController : PSListController
@end
@interface ShelfPopularController : UITableViewController
@end

static NSMutableDictionary *ReadRaw(void) {
    return [[NSDictionary dictionaryWithContentsOfFile:SH_CONFIG] mutableCopy] ?: [NSMutableDictionary dictionary];
}

@implementation ShelfRootListController {
    NSString *_status;
    NSString *_addLink;
}

- (NSArray *)specifiers {
    if (!_specifiers) _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _status = @"Checking…";
    [self refreshStatus];
}

#pragma mark values

- (id)readValue:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"];
    if ([key isEqualToString:@"status"]) return _status;
    if ([key isEqualToString:@"addLink"]) return _addLink;
    id v = ReadRaw()[key];
    return v ?: [spec propertyForKey:@"default"];
}

- (void)writeValue:(id)value specifier:(PSSpecifier *)spec {
    NSString *key = [spec propertyForKey:@"key"];
    if ([key isEqualToString:@"addLink"]) { _addLink = value; return; }
    NSMutableDictionary *d = ReadRaw();
    if ([value isKindOfClass:NSString.class]) {
        value = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([key isEqualToString:@"country"]) value = [value lowercaseString];
    }
    if (value) d[key] = value; else [d removeObjectForKey:key];
    [NSFileManager.defaultManager createDirectoryAtPath:SH_ROOT withIntermediateDirectories:YES attributes:nil error:nil];
    [d writeToFile:SH_CONFIG atomically:YES];
    chmod(SH_CONFIG.UTF8String, 0600);
    if ([key isEqualToString:@"autoUpdate"] || [key isEqualToString:@"removeAfter"]) notify_post(SH_KICK_NOTIFY);
}

#pragma mark ui helpers

- (void)setStatus:(NSString *)s {
    // FIX: called from background queues; assigning the ivar there raced readValue: on main
    // (an ARC strong ivar swapped mid-read can be released under the reader). Assign on main.
    dispatch_async(dispatch_get_main_queue(), ^{ self->_status = s; [self reloadSpecifierID:@"statusCell" animated:NO]; });
}

- (void)alert:(NSString *)title message:(NSString *)msg {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    });
}

- (void)endEditing { [self.view endEditing:YES]; } // commits whatever text field is still open

- (void)refreshStatus {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SHConfig *c = [SHConfig load];
        if (!c) { [self setStatus:@"Not connected"]; return; }
        SHGitHub *gh = [[SHGitHub alloc] initWithConfig:c];
        NSError *e = [gh checkAccess];
        if (e) { [self setStatus:@"Can't reach repo"]; return; }
        NSData *cat = [gh getFile:@"catalog.json" sha:NULL];
        id cj = [NSJSONSerialization JSONObjectWithData:cat ?: [NSData data] options:0 error:nil];
        id list = [cj isKindOfClass:NSDictionary.class] ? cj[@"apps"] : nil;   // FIX: a non-object catalog crashed Settings
        NSUInteger apps = [list isKindOfClass:NSArray.class] ? [list count] : 0;
        NSUInteger queued = [gh listDir:@"queue"].count;
        [self setStatus:queued ? [NSString stringWithFormat:@"%lu apps · %lu in queue", (unsigned long)apps, (unsigned long)queued]
                               : [NSString stringWithFormat:@"Connected · %lu apps", (unsigned long)apps]];
    });
}

#pragma mark actions

- (void)connect {
    [self endEditing];
    [self setStatus:@"Connecting…"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *raw = ReadRaw();
        if (![raw[@"repo"] length]) { raw[@"repo"] = @"shelf"; [raw writeToFile:SH_CONFIG atomically:YES]; }
        SHConfig *c = [SHConfig load];
        if (!c) { [self setStatus:@"Not connected"]; [self alert:@"Almost" message:@"Fill in Username, Repo and Token first."]; return; }
        SHGitHub *gh = [[SHGitHub alloc] initWithConfig:c];
        NSError *e = [gh checkAccess];
        if (e) { [self setStatus:@"Not connected"]; [self alert:@"Couldn't connect" message:e.localizedDescription]; return; }
        // only create a catalog when GitHub says it really doesn't exist (404); a failed GET
        // must never overwrite a real catalog with an empty one
        NSInteger catStatus = 0;
        [gh getFile:@"catalog.json" sha:NULL status:&catStatus];
        if (catStatus == 404) {
            [gh putFile:@"README.md" data:[@"# Shelf\n\nPrivate. Stocked by shelfd on my iPad, read by the Shelf app.\n" dataUsingEncoding:NSUTF8StringEncoding] message:@"shelf: init"];
            [gh putFile:@"catalog.json" data:SHJSON(@{ @"version": @1, @"apps": @[], @"updatedAt": SHNowISO() }) message:@"shelf: empty catalog"];
        }
        notify_post(SH_KICK_NOTIFY);
        [self refreshStatus];
        [self alert:@"Connected ✓" message:@"Shelf is live. Request apps from the Shelf app on your phone, or paste a link below."];
    });
}

- (void)addApp {
    [self endEditing];
    NSString *link = _addLink;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SHConfig *c = [SHConfig load];
        if (!c) { [self alert:@"Not connected" message:@"Connect to GitHub first."]; return; }
        NSString *adamId = SHParseAdamId(link ?: @"");
        if (!adamId) { [self alert:@"No app id" message:@"Paste an App Store link like apps.apple.com/us/app/…/id123456789"]; return; }
        NSDictionary *info = SHLookup(adamId, c.country);
        if (!info) { [self alert:@"Not found" message:[NSString stringWithFormat:@"That app isn't in the %@ App Store.", c.country.uppercaseString]]; return; }
        SHGitHub *gh = [[SHGitHub alloc] initWithConfig:c];
        BOOL ok = [gh putFile:[NSString stringWithFormat:@"queue/%@.json", adamId]
                         data:SHJSON(@{ @"adamId": adamId, @"requestedAt": SHNowISO(), @"from": @"iPad Settings", @"name": info[@"trackName"] ?: @"" })
                      message:[NSString stringWithFormat:@"request %@", info[@"trackName"]]];
        if (!ok) { [self alert:@"Couldn't add" message:@"GitHub refused the write. Check the token has Contents: Read and write."]; return; }
        notify_post(SH_KICK_NOTIFY);
        // FIX: clear the ivar on main (it's read/written there by readValue:/writeValue:)
        dispatch_async(dispatch_get_main_queue(), ^{ self->_addLink = nil; [self reloadSpecifiers]; });
        [self refreshStatus];
        [self alert:@"Added" message:[NSString stringWithFormat:@"%@ is queued. It'll show up on your shelf in a few minutes.", info[@"trackName"]]];
    });
}

- (void)showPopular {
    [self.navigationController pushViewController:[ShelfPopularController new] animated:YES];
}

- (void)kick {
    notify_post(SH_KICK_NOTIFY);
    [self setStatus:@"Checking queue…"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self refreshStatus]; });
}

- (void)skipCurrent {
    NSDictionary *c = [NSDictionary dictionaryWithContentsOfFile:SH_ROOT @"/current.plist"];
    NSString *aid = c[@"adamId"];
    if (!aid.length) { [self alert:@"Nothing to Skip" message:@"Shelf isn't stocking an app right now."]; return; }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Skip This App?"
        message:[NSString stringWithFormat:@"Shelf will drop app %@ and move on to the next one in the queue. You can request it again later.", aid]
        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Skip" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        notify_post(SH_SKIP_NOTIFY);
        [self setStatus:@"Skipping…"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self refreshStatus]; });
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

// The log text shown in the Log screen: shelfd's log plus the tail of the hooks log.
static NSString *ShelfLogText(void) {
    NSString *log = [NSString stringWithContentsOfFile:SH_LOG encoding:NSUTF8StringEncoding error:nil] ?: @"(no log yet: shelfd hasn't written anything)";
    NSString *hooks = [NSString stringWithContentsOfFile:@"/var/tmp/shelfhooks.log" encoding:NSUTF8StringEncoding error:nil];
    if (hooks.length > 8000) hooks = [hooks substringFromIndex:hooks.length - 8000];
    log = [NSString stringWithFormat:@"%@\n\n--- version hooks ---\n%@", log, hooks.length ? hooks : @"(nothing yet: hooks haven't loaded into appstored/installd)"];
    if (log.length > 60000) log = [log substringFromIndex:log.length - 60000];
    return log;
}

- (void)showLog {
    UIViewController *vc = [UIViewController new];
    vc.title = @"Shelf Log";
    UITextView *tv = [[UITextView alloc] initWithFrame:vc.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO; tv.text = ShelfLogText();
    tv.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    tv.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    [vc.view addSubview:tv];
    __weak UITextView *wtv = tv;
    // FIX: the action captured vc strongly (vc -> item -> action -> block -> vc: every log view
    // leaked), and an image-less primaryAction can blank the button's image. Weak vc + action image.
    __weak UIViewController *wvc = vc;
    UIImage *shareImg = [UIImage systemImageNamed:@"square.and.arrow.up"];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithPrimaryAction:
        [UIAction actionWithTitle:@"Share" image:shareImg identifier:nil handler:^(__kindof UIAction *a) {
            UIViewController *v = wvc; if (!v) return;
            UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[wtv.text ?: @""] applicationActivities:nil];
            share.popoverPresentationController.barButtonItem = v.navigationItem.rightBarButtonItem;
            [v presentViewController:share animated:YES completion:nil];
        }]];
    [self.navigationController pushViewController:vc animated:YES];
    dispatch_async(dispatch_get_main_queue(), ^{ [tv scrollRangeToVisible:NSMakeRange(tv.text.length, 0)]; });

    // Live: re-read every 2 s while the screen is showing. Follows new lines only if you're already
    // at the bottom; scrolled up to read something, it leaves you where you are. The timer holds the
    // text view weakly and stops itself once the screen is gone.
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        UITextView *v = wtv;
        if (!v) { [t invalidate]; return; }
        if (!v.window) return;                                  // pushed under something / off screen
        NSString *text = ShelfLogText();
        if ([text isEqualToString:v.text]) return;
        CGFloat bottom = v.contentSize.height - v.bounds.size.height + v.adjustedContentInset.bottom;
        BOOL atBottom = v.contentOffset.y >= bottom - 40;
        CGPoint keep = v.contentOffset;
        v.text = text;
        if (atBottom) [v scrollRangeToVisible:NSMakeRange(text.length, 0)];
        else [v setContentOffset:keep animated:NO];
    }];
}
@end
