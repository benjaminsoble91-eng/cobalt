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
    _status = s;
    dispatch_async(dispatch_get_main_queue(), ^{ [self reloadSpecifierID:@"statusCell" animated:NO]; });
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
        NSUInteger apps = [[NSJSONSerialization JSONObjectWithData:cat ?: [NSData data] options:0 error:nil][@"apps"] count];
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
        if (![gh getFile:@"catalog.json" sha:NULL]) {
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
        self->_addLink = nil;
        dispatch_async(dispatch_get_main_queue(), ^{ [self reloadSpecifiers]; });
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

- (void)showLog {
    NSString *log = [NSString stringWithContentsOfFile:SH_LOG encoding:NSUTF8StringEncoding error:nil] ?: @"(no log yet: shelfd hasn't written anything)";
    NSString *hooks = [NSString stringWithContentsOfFile:@"/var/tmp/shelfhooks.log" encoding:NSUTF8StringEncoding error:nil];
    if (hooks.length > 8000) hooks = [hooks substringFromIndex:hooks.length - 8000];
    log = [NSString stringWithFormat:@"%@\n\n--- version hooks ---\n%@", log, hooks.length ? hooks : @"(nothing yet: hooks haven't loaded into appstored/installd)"];
    if (log.length > 60000) log = [log substringFromIndex:log.length - 60000];
    UIViewController *vc = [UIViewController new];
    vc.title = @"Shelf Log";
    UITextView *tv = [[UITextView alloc] initWithFrame:vc.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO; tv.text = log;
    tv.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    tv.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    [vc.view addSubview:tv];
    __weak UITextView *wtv = tv;
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"] menu:nil];
    vc.navigationItem.rightBarButtonItem.primaryAction = [UIAction actionWithHandler:^(__kindof UIAction *a) {
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[wtv.text ?: @""] applicationActivities:nil];
        share.popoverPresentationController.barButtonItem = vc.navigationItem.rightBarButtonItem;
        [vc presentViewController:share animated:YES completion:nil];
    }];
    [self.navigationController pushViewController:vc animated:YES];
    dispatch_async(dispatch_get_main_queue(), ^{ [tv scrollRangeToVisible:NSMakeRange(tv.text.length, 0)]; });
}
@end
