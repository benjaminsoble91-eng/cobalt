// Settings > Shelf > Popular Apps: tap to put an app on the shelf, or "Add All" per category.
#import <UIKit/UIKit.h>
#import "../src/SHCommon.h"
#import "../../shared/SHPopular.h"
#include <notify.h>

@interface ShelfPopularController : UITableViewController
@end

@implementation ShelfPopularController {
    NSArray<NSDictionary *> *_sections;      // @{title, apps: [lookup dicts]}
    NSMutableSet<NSString *> *_stocked, *_queued, *_busy;
    SHConfig *_cfg;
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Popular Apps";
    _stocked = [NSMutableSet set]; _queued = [NSMutableSet set]; _busy = [NSMutableSet set];
    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    [spin startAnimating]; self.tableView.backgroundView = spin;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [self load]; });
}

- (void)load {
    _cfg = [SHConfig load];
    NSString *country = _cfg.country ?: @"us";
    NSMutableArray *ids = [NSMutableArray array];
    for (NSDictionary *s in SHPopularSections()) [ids addObjectsFromArray:s[@"ids"]];
    NSMutableDictionary *by = [NSMutableDictionary dictionary];
    for (NSDictionary *r in SHLookupBundles(ids, country)) if (r[@"bundleId"]) by[[r[@"bundleId"] lowercaseString]] = r;
    NSMutableArray *secs = [NSMutableArray array];
    for (NSDictionary *s in SHPopularSections()) {
        NSMutableArray *apps = [NSMutableArray array];
        for (NSString *b in s[@"ids"]) if (by[b.lowercaseString]) [apps addObject:by[b.lowercaseString]];
        if (apps.count) [secs addObject:@{ @"title": s[@"title"], @"apps": apps }];
    }
    if (_cfg) {
        SHGitHub *gh = [[SHGitHub alloc] initWithConfig:_cfg];
        NSData *cat = [gh getFile:@"catalog.json" sha:NULL];
        // FIX: a catalog entry without adamId (or a non-object catalog) did addObject:nil / sent
        // objectForKeyedSubscript: to an array, which threw and took Settings down.
        id cj = [NSJSONSerialization JSONObjectWithData:cat ?: [NSData data] options:0 error:nil];
        id list = [cj isKindOfClass:NSDictionary.class] ? cj[@"apps"] : nil;
        if ([list isKindOfClass:NSArray.class]) for (NSDictionary *a in list) {
            NSString *aid = [a isKindOfClass:NSDictionary.class] ? [a[@"adamId"] description] : nil;
            if (aid) [_stocked addObject:aid];
        }
        for (NSDictionary *f in [gh listDir:@"queue"]) {
            NSString *n = [f isKindOfClass:NSDictionary.class] && [f[@"name"] isKindOfClass:NSString.class] ? [f[@"name"] stringByDeletingPathExtension] : nil;
            if (n.length) [_queued addObject:n];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_sections = secs;
        self.tableView.backgroundView = nil;
        if (!secs.count) {
            UILabel *l = [UILabel new]; l.text = @"Couldn't reach the App Store."; l.textAlignment = NSTextAlignmentCenter;
            l.textColor = UIColor.secondaryLabelColor; self.tableView.backgroundView = l;
        }
        [self.tableView reloadData];
    });
}

- (NSString *)idOf:(NSDictionary *)a { return [a[@"trackId"] description]; }

- (void)alert:(NSString *)t message:(NSString *)m {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

// queue several, one commit at a time
- (void)queueApps:(NSArray<NSDictionary *> *)apps {
    if (!_cfg) { [self alert:@"Not connected" message:@"Connect to GitHub on the Shelf page first."]; return; }
    for (NSDictionary *a in apps) [_busy addObject:[self idOf:a]];
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SHGitHub *gh = [[SHGitHub alloc] initWithConfig:self->_cfg];
        NSUInteger fails = 0;
        for (NSDictionary *a in apps) {
            NSString *aid = [self idOf:a];
            BOOL ok = [gh putFile:[NSString stringWithFormat:@"queue/%@.json", aid]
                             data:SHJSON(@{ @"adamId": aid, @"requestedAt": SHNowISO(), @"from": @"iPad Popular", @"name": a[@"trackName"] ?: @"" })
                          message:[NSString stringWithFormat:@"request %@", a[@"trackName"]]];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self->_busy removeObject:aid];
                if (ok) [self->_queued addObject:aid];
                [self.tableView reloadData];
            });
            if (!ok) fails++;
        }
        notify_post(SH_KICK_NOTIFY);
        if (fails) dispatch_async(dispatch_get_main_queue(), ^{
            [self alert:@"Some didn't queue" message:[NSString stringWithFormat:@"%lu failed. Check the token has Contents: Read and write.", (unsigned long)fails]];
        });
    });
}

- (NSArray *)pending:(NSArray *)apps {
    return [apps filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *a, id b) {
        NSString *i = [self idOf:a];
        return ![self->_stocked containsObject:i] && ![self->_queued containsObject:i] && ![self->_busy containsObject:i];
    }]];
}

- (void)addAll:(UIButton *)b {
    NSDictionary *sec = _sections[b.tag];
    NSArray *todo = [self pending:sec[@"apps"]];
    if (!todo.count) return;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Add all %@?", sec[@"title"]]
        message:[NSString stringWithFormat:@"Queues %lu apps. They download one at a time.", (unsigned long)todo.count] preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Add All" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { [self queueApps:todo]; }]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return _sections.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return [_sections[s][@"apps"] count]; }

- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    UITableViewHeaderFooterView *v = [UITableViewHeaderFooterView new];
    UIListContentConfiguration *c = [UIListContentConfiguration groupedHeaderConfiguration];
    c.text = _sections[s][@"title"]; v.contentConfiguration = c;
    if ([self pending:_sections[s][@"apps"]].count) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [b setTitle:@"Add All" forState:UIControlStateNormal]; b.tag = s;
        b.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        [b addTarget:self action:@selector(addAll:) forControlEvents:UIControlEventTouchUpInside];
        b.translatesAutoresizingMaskIntoConstraints = NO; [v.contentView addSubview:b];
        [NSLayoutConstraint activateConstraints:@[ [b.trailingAnchor constraintEqualToAnchor:v.contentView.layoutMarginsGuide.trailingAnchor],
                                                   [b.bottomAnchor constraintEqualToAnchor:v.contentView.bottomAnchor constant:-2] ]];
    }
    return v;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"c"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"c"];
    NSDictionary *a = _sections[ip.section][@"apps"][ip.row];
    NSString *i = [self idOf:a];
    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    cfg.text = a[@"trackName"];
    BOOL paid = [a[@"price"] doubleValue] > 0;
    cfg.secondaryText = paid ? [NSString stringWithFormat:@"%@ · Paid", a[@"primaryGenreName"]] : a[@"primaryGenreName"];
    cfg.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    c.contentConfiguration = cfg;
    c.accessoryView = nil; c.accessoryType = UITableViewCellAccessoryNone;
    if ([_stocked containsObject:i]) {
        UILabel *l = [UILabel new]; l.text = @"On Shelf"; l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        l.textColor = UIColor.systemGreenColor; [l sizeToFit]; c.accessoryView = l;
    } else if ([_busy containsObject:i]) {
        UIActivityIndicatorView *s = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [s startAnimating]; c.accessoryView = s;
    } else if ([_queued containsObject:i]) {
        UILabel *l = [UILabel new]; l.text = @"Queued"; l.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        l.textColor = UIColor.secondaryLabelColor; [l sizeToFit]; c.accessoryView = l;
    } else {
        UIImageView *plus = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"plus.circle.fill"]];
        plus.tintColor = self.view.tintColor; c.accessoryView = plus;
    }
    return c;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSDictionary *a = _sections[ip.section][@"apps"][ip.row];
    if ([self pending:@[a]].count) [self queueApps:@[a]];
}
@end
