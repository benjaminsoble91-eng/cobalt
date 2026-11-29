#import "SFUI.h"

#pragma mark - helpers

static UILabel *L(UIFont *f, UIColor *c, NSInteger lines) {
    UILabel *l = [UILabel new]; l.font = f; l.textColor = c; l.numberOfLines = lines;
    l.translatesAutoresizingMaskIntoConstraints = NO; l.adjustsFontForContentSizeCategory = YES;
    return l;
}
static UIFont *F(UIFontTextStyle s, UIFontWeight w) {
    UIFont *base = [UIFont preferredFontForTextStyle:s];
    return [UIFont systemFontOfSize:base.pointSize weight:w];
}
static UIImageView *IconView(CGFloat size) {
    UIImageView *iv = [UIImageView new];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    iv.layer.cornerRadius = size * 0.225;
    iv.layer.cornerCurve = kCACornerCurveContinuous;
    iv.layer.borderWidth = 0.5; iv.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.35].CGColor;
    iv.backgroundColor = UIColor.secondarySystemFillColor;
    [iv.widthAnchor constraintEqualToConstant:size].active = YES;
    [iv.heightAnchor constraintEqualToConstant:size].active = YES;
    return iv;
}
static void Alert(UIViewController *vc, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}
static NSString *Subtitle(SFApp *a) { return a.genre.length ? a.genre : a.seller; }

void SFPushApp(UIViewController *from, SFApp *app) {
    [from.navigationController pushViewController:[[SFDetailVC alloc] initWithApp:app] animated:YES];
}

#pragma mark - hand-off to Benstore

static UIViewController *TopVC(void) {
    UIWindow *win = nil;
    for (UIScene *sc in UIApplication.sharedApplication.connectedScenes)
        if ([sc isKindOfClass:UIWindowScene.class]) for (UIWindow *w in ((UIWindowScene *)sc).windows) if (w.isKeyWindow) win = w;
    UIViewController *vc = win.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
    return vc;
}

void SFHandOff(NSURL *ipa, SFApp *app, UIViewController *from, UIView *anchor) {
    if (!from.view.window) { from = TopVC(); anchor = from.view; }
    if (!from) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[ipa] applicationActivities:nil];
    vc.popoverPresentationController.sourceView = anchor;
    vc.popoverPresentationController.sourceRect = anchor.bounds;
    [from presentViewController:vc animated:YES completion:nil];
}

#pragma mark - Get button

@implementation SFGetButton {
    UILabel *_label;
    CAShapeLayer *_track, *_ring;
    UIView *_stop;
    UIActivityIndicatorView *_spin;
    UIView *_pill;
    NSLayoutConstraint *_width;
    NSString *_observedId;
}

- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        _pill = [UIView new]; _pill.translatesAutoresizingMaskIntoConstraints = NO; _pill.userInteractionEnabled = NO;
        _pill.layer.cornerRadius = 15; _pill.layer.cornerCurve = kCACornerCurveContinuous;
        [self addSubview:_pill];
        _label = L([UIFont systemFontOfSize:15 weight:UIFontWeightBold], SFAccent(), 1);
        _label.textAlignment = NSTextAlignmentCenter; _label.adjustsFontForContentSizeCategory = NO;
        [self addSubview:_label];
        _spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _spin.translatesAutoresizingMaskIntoConstraints = NO; _spin.hidesWhenStopped = YES;
        [self addSubview:_spin];

        _track = [CAShapeLayer layer]; _ring = [CAShapeLayer layer];
        for (CAShapeLayer *l in @[_track, _ring]) { l.fillColor = UIColor.clearColor.CGColor; l.lineWidth = 2.5; l.lineCap = kCALineCapRound; [self.layer addSublayer:l]; }
        _stop = [UIView new]; _stop.userInteractionEnabled = NO; _stop.layer.cornerRadius = 1.5; [self addSubview:_stop];

        _width = [self.widthAnchor constraintEqualToConstant:76];
        [NSLayoutConstraint activateConstraints:@[
            _width, [self.heightAnchor constraintEqualToConstant:30],
            [_pill.leadingAnchor constraintEqualToAnchor:self.leadingAnchor], [_pill.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_pill.topAnchor constraintEqualToAnchor:self.topAnchor], [_pill.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [_label.centerXAnchor constraintEqualToAnchor:self.centerXAnchor], [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [_spin.centerXAnchor constraintEqualToAnchor:self.centerXAnchor], [_spin.centerYAnchor constraintEqualToAnchor:self.centerYAnchor] ]];
        [self addTarget:self action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshState) name:SFCatalogChanged object:nil];
    }
    return self;
}

- (void)setApp:(SFApp *)app { _app = app; [self refreshState]; }
- (void)setProminent:(BOOL)p { _prominent = p; [self refreshState]; }

- (void)setHighlighted:(BOOL)h { [super setHighlighted:h]; self.alpha = h ? 0.55 : 1; }

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat d = 28; CGRect r = CGRectMake((self.bounds.size.width - d) / 2, (self.bounds.size.height - d) / 2, d, d);
    UIBezierPath *p = [UIBezierPath bezierPathWithArcCenter:CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)) radius:d / 2 - 1.5
                                                 startAngle:-M_PI_2 endAngle:M_PI * 1.5 clockwise:YES];
    _track.path = p.CGPath; _ring.path = p.CGPath;
    _stop.frame = CGRectMake(CGRectGetMidX(r) - 4.5, CGRectGetMidY(r) - 4.5, 9, 9);
}

- (void)showText:(NSString *)t filled:(BOOL)filled dim:(BOOL)dim {
    _track.hidden = _ring.hidden = _stop.hidden = YES; [_spin stopAnimating];
    _label.hidden = NO; _pill.hidden = NO;
    _label.text = t;
    BOOL blue = filled || self.prominent;
    _pill.backgroundColor = blue ? (dim ? UIColor.systemGray3Color : SFAccent()) : UIColor.tertiarySystemFillColor;
    _label.textColor = blue ? UIColor.whiteColor : (dim ? UIColor.secondaryLabelColor : SFAccent());
    _width.constant = MAX(76, [t sizeWithAttributes:@{ NSFontAttributeName: _label.font }].width + 30);
}

- (void)showRing:(float)p {
    _label.hidden = YES; _pill.hidden = YES; [_spin stopAnimating];
    _track.hidden = _ring.hidden = _stop.hidden = NO;
    _track.strokeColor = UIColor.systemGray4Color.CGColor;
    _ring.strokeColor = SFAccent().CGColor; _stop.backgroundColor = SFAccent();
    _ring.strokeEnd = MAX(0.02, p);
    _width.constant = 76;
}

- (void)showSpinner {
    _label.hidden = YES; _track.hidden = _ring.hidden = _stop.hidden = YES;
    _pill.hidden = NO; _pill.backgroundColor = UIColor.tertiarySystemFillColor;
    [_spin startAnimating]; _width.constant = 76;
}

- (void)refreshState {
    SFApp *a = _app; if (!a) return;
    SFStore *s = SFStore.shared;
    if (a.onShelf) {
        if ([s isDownloading:a]) { [self showRing:[s progressFor:a]]; [self rewire]; return; }
        [self showText:([s localIPAFor:a] ? @"INSTALL" : @"GET") filled:NO dim:NO];
        return;
    }
    SFApp *stocked = [s shelfAppForId:a.adamId];
    if (stocked) { _app = stocked; [self refreshState]; return; }
    switch ([s requestStateFor:a.adamId]) {
        case SFRequestQueued:  [self showText:@"QUEUED" filled:NO dim:YES]; break;
        case SFRequestWorking: [self showSpinner]; break;
        case SFRequestFailed:  [self showText:@"RETRY" filled:NO dim:NO]; break;
        case SFRequestReady:   [self showText:@"REFRESH" filled:NO dim:NO]; break;
        default:               [self showText:@"REQUEST" filled:NO dim:NO]; break;
    }
}

// a download started elsewhere (another cell) should still drive this ring
// FIX: buttons live in reused cells. The progress block outlived the cell's app, so app A's
// download kept drawing its ring on the button now showing app B. Only draw for the same app.
static BOOL SameApp(SFGetButton *b, SFApp *a) { return b && [b.app.adamId isEqualToString:a.adamId]; }

- (void)rewire {
    SFApp *a = _app; __weak typeof(self) w = self;
    // only mirrors progress; completion stays with whoever started the download
    [SFStore.shared download:a progress:^(float p) { if (SameApp(w, a)) [w showRing:p]; } done:^(NSURL *f, NSString *e) {}];
}

- (void)start {
    SFApp *a = _app; __weak typeof(self) w = self;
    UIViewController *host = self.host;
    [SFStore.shared download:a progress:^(float p) { if (SameApp(w, a)) [w showRing:p]; } done:^(NSURL *file, NSString *err) {
        [NSNotificationCenter.defaultCenter postNotificationName:SFCatalogChanged object:nil];
        UIViewController *from = host.view.window ? host : TopVC();
        if (err && ![err isEqualToString:@"cancelled"]) Alert(from, @"Download failed", err);
        // hand straight to Benstore (falls back to the frontmost screen if this one's gone)
        // anchor on the button only if it still shows this app (cells get reused)
        if (file) SFHandOff(file, a, from, (w.window && SameApp(w, a)) ? w : from.view);
    }];
}

- (void)tap {
    SFApp *a = _app; SFStore *s = SFStore.shared;
    UIImpactFeedbackGenerator *hap = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [hap impactOccurred];
    if (a.onShelf) {
        if ([s isDownloading:a]) { [s cancelDownload:a]; return; }
        NSURL *local = [s localIPAFor:a];
        if (local) { if (self.host) SFHandOff(local, a, self.host, self); return; }
        [self showRing:0];
        [self start];
        return;
    }
    SFRequestState st = [s requestStateFor:a.adamId];
    if (st == SFRequestReady) { [s refresh:nil]; return; }
    if (st == SFRequestQueued || st == SFRequestWorking) {
        SFStatus *stat = s.statuses[a.adamId];
        if (self.host) Alert(self.host, a.name, stat.message.length ? stat.message : @"Waiting for the iPad to pick this up.");
        return;
    }
    [self showSpinner];
    [s requestApp:a done:^(NSString *err) {
        [self refreshState];   // (already for whatever app this reused button now shows)
        if (err && self.host) Alert(self.host, @"Couldn't request", err);
    }];
}
@end

#pragma mark - list cell

@interface SFAppCell : UITableViewCell
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) UILabel *title, *sub;
@property (nonatomic, strong) SFGetButton *get;
- (void)configure:(SFApp *)a host:(UIViewController *)host;
@end

@implementation SFAppCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if ((self = [super initWithStyle:style reuseIdentifier:rid])) {
        _icon = IconView(60);
        _title = L(F(UIFontTextStyleBody, UIFontWeightSemibold), UIColor.labelColor, 2);
        _sub = L([UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline], UIColor.secondaryLabelColor, 1);
        _get = [SFGetButton new];
        UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_title, _sub]];
        text.axis = UILayoutConstraintAxisVertical; text.spacing = 2; text.translatesAutoresizingMaskIntoConstraints = NO;
        for (UIView *v in @[_icon, text, _get]) [self.contentView addSubview:v];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [_icon.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [_icon.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10],
            [_icon.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-10],
            [text.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:12],
            [text.centerYAnchor constraintEqualToAnchor:_icon.centerYAnchor],
            [text.trailingAnchor constraintLessThanOrEqualToAnchor:_get.leadingAnchor constant:-10],
            [_get.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [_get.centerYAnchor constraintEqualToAnchor:_icon.centerYAnchor] ]];
        [_get setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        self.separatorInset = UIEdgeInsetsMake(0, 92, 0, 0);
    }
    return self;
}
- (void)configure:(SFApp *)a host:(UIViewController *)host {
    _title.text = a.name; _sub.text = Subtitle(a);
    SFLoadImage(a.icon, _icon);
    _get.host = host; _get.app = a;
}
@end

#pragma mark - account button + empty states

UIBarButtonItem *SFAccountButton(UIViewController *host) {
    UIImage *img = [UIImage systemImageNamed:@"person.crop.circle"
                           withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightRegular]];
    UIBarButtonItem *b = [[UIBarButtonItem alloc] initWithImage:img style:UIBarButtonItemStylePlain target:nil action:nil];
    __weak UIViewController *wh = host;
    b.primaryAction = [UIAction actionWithTitle:@"Settings" image:img identifier:nil handler:^(__kindof UIAction *x) {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[[SFSettingsVC alloc] initWithStyle:UITableViewStyleInsetGrouped]];
        [wh presentViewController:nav animated:YES completion:nil];
    }];
    return b;
}

static UIView *EmptyView(NSString *symbol, NSString *title, NSString *body) {
    UIView *v = [UIView new];
    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:46 weight:UIImageSymbolWeightLight]]];
    iv.tintColor = UIColor.tertiaryLabelColor; iv.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *t = L(F(UIFontTextStyleTitle3, UIFontWeightBold), UIColor.labelColor, 0); t.text = title; t.textAlignment = NSTextAlignmentCenter;
    UILabel *b = L([UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline], UIColor.secondaryLabelColor, 0); b.text = body; b.textAlignment = NSTextAlignmentCenter;
    UIStackView *s = [[UIStackView alloc] initWithArrangedSubviews:@[iv, t, b]];
    s.axis = UILayoutConstraintAxisVertical; s.alignment = UIStackViewAlignmentCenter; s.spacing = 10; s.translatesAutoresizingMaskIntoConstraints = NO;
    [s setCustomSpacing:16 afterView:iv];
    [v addSubview:s];
    [NSLayoutConstraint activateConstraints:@[ [s.centerXAnchor constraintEqualToAnchor:v.centerXAnchor], [s.centerYAnchor constraintEqualToAnchor:v.centerYAnchor constant:-40],
        [s.leadingAnchor constraintGreaterThanOrEqualToAnchor:v.leadingAnchor constant:40], [s.trailingAnchor constraintLessThanOrEqualToAnchor:v.trailingAnchor constant:-40] ]];
    return v;
}

#pragma mark - Today

@interface SFTodayCard : UICollectionViewCell
@property (nonatomic, strong) UIImageView *art, *icon;
@property (nonatomic, strong) UILabel *eyebrow, *headline, *name, *sub;
@property (nonatomic, strong) SFGetButton *get;
@end

@implementation SFTodayCard
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        UIView *c = self.contentView;
        c.backgroundColor = UIColor.secondarySystemBackgroundColor;
        c.layer.cornerRadius = 22; c.layer.cornerCurve = kCACornerCurveContinuous; c.clipsToBounds = YES;
        self.layer.shadowColor = UIColor.blackColor.CGColor; self.layer.shadowOpacity = 0.14; self.layer.shadowRadius = 16; self.layer.shadowOffset = CGSizeMake(0, 8);

        _art = [UIImageView new]; _art.translatesAutoresizingMaskIntoConstraints = NO;
        _art.contentMode = UIViewContentModeScaleAspectFill; _art.clipsToBounds = YES;
        UIView *shade = [UIView new]; shade.translatesAutoresizingMaskIntoConstraints = NO;
        CAGradientLayer *g = [CAGradientLayer layer];
        g.colors = @[ (id)[UIColor colorWithWhite:0 alpha:0.55].CGColor, (id)[UIColor colorWithWhite:0 alpha:0].CGColor, (id)[UIColor colorWithWhite:0 alpha:0].CGColor ];
        g.locations = @[@0, @0.45, @1]; g.frame = CGRectMake(0, 0, 2000, 380);
        [shade.layer addSublayer:g];

        _eyebrow = L(F(UIFontTextStyleFootnote, UIFontWeightSemibold), [UIColor colorWithWhite:1 alpha:0.8], 1);
        _headline = L(F(UIFontTextStyleTitle1, UIFontWeightHeavy), UIColor.whiteColor, 2);

        UIVisualEffectView *bar = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial]];
        bar.translatesAutoresizingMaskIntoConstraints = NO;
        _icon = IconView(48);
        _name = L(F(UIFontTextStyleSubheadline, UIFontWeightSemibold), UIColor.labelColor, 1);
        _sub = L([UIFont preferredFontForTextStyle:UIFontTextStyleFootnote], UIColor.secondaryLabelColor, 1);
        UIStackView *t = [[UIStackView alloc] initWithArrangedSubviews:@[_name, _sub]];
        t.axis = UILayoutConstraintAxisVertical; t.spacing = 1; t.translatesAutoresizingMaskIntoConstraints = NO;
        _get = [SFGetButton new];
        for (UIView *v in @[_icon, t, _get]) [bar.contentView addSubview:v];

        for (UIView *v in @[_art, shade, _eyebrow, _headline, bar]) [c addSubview:v];
        [NSLayoutConstraint activateConstraints:@[
            [_art.topAnchor constraintEqualToAnchor:c.topAnchor], [_art.leadingAnchor constraintEqualToAnchor:c.leadingAnchor],
            [_art.trailingAnchor constraintEqualToAnchor:c.trailingAnchor], [_art.bottomAnchor constraintEqualToAnchor:bar.topAnchor],
            [shade.topAnchor constraintEqualToAnchor:c.topAnchor], [shade.leadingAnchor constraintEqualToAnchor:c.leadingAnchor],
            [shade.trailingAnchor constraintEqualToAnchor:c.trailingAnchor], [shade.bottomAnchor constraintEqualToAnchor:bar.topAnchor],
            [_eyebrow.topAnchor constraintEqualToAnchor:c.topAnchor constant:18], [_eyebrow.leadingAnchor constraintEqualToAnchor:c.leadingAnchor constant:18],
            [_headline.topAnchor constraintEqualToAnchor:_eyebrow.bottomAnchor constant:2], [_headline.leadingAnchor constraintEqualToAnchor:_eyebrow.leadingAnchor],
            [_headline.trailingAnchor constraintLessThanOrEqualToAnchor:c.trailingAnchor constant:-18],
            [bar.leadingAnchor constraintEqualToAnchor:c.leadingAnchor], [bar.trailingAnchor constraintEqualToAnchor:c.trailingAnchor],
            [bar.bottomAnchor constraintEqualToAnchor:c.bottomAnchor], [bar.heightAnchor constraintEqualToConstant:76],
            [_icon.leadingAnchor constraintEqualToAnchor:bar.contentView.leadingAnchor constant:14], [_icon.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor],
            [t.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:10], [t.centerYAnchor constraintEqualToAnchor:_icon.centerYAnchor],
            [t.trailingAnchor constraintLessThanOrEqualToAnchor:_get.leadingAnchor constant:-8],
            [_get.trailingAnchor constraintEqualToAnchor:bar.contentView.trailingAnchor constant:-14], [_get.centerYAnchor constraintEqualToAnchor:_icon.centerYAnchor] ]];
    }
    return self;
}
- (void)setHighlighted:(BOOL)h {
    [super setHighlighted:h];
    [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.transform = h ? CGAffineTransformMakeScale(0.96, 0.96) : CGAffineTransformIdentity;
    } completion:nil];
}
@end

@interface SFTodayVC () <UICollectionViewDataSource, UICollectionViewDelegate>
@end
@implementation SFTodayVC {
    UICollectionView *_cv;
    NSTimer *_poll;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Today";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationItem.rightBarButtonItem = SFAccountButton(self);
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    UICollectionViewCompositionalLayout *layout = [[UICollectionViewCompositionalLayout alloc] initWithSectionProvider:^NSCollectionLayoutSection *(NSInteger s, id<NSCollectionLayoutEnvironment> env) {
        NSCollectionLayoutSize *sz = [NSCollectionLayoutSize sizeWithWidthDimension:[NSCollectionLayoutDimension fractionalWidthDimension:1]
                                                                   heightDimension:[NSCollectionLayoutDimension absoluteDimension:420]];
        NSCollectionLayoutItem *item = [NSCollectionLayoutItem itemWithLayoutSize:sz];
        NSCollectionLayoutGroup *g = [NSCollectionLayoutGroup verticalGroupWithLayoutSize:sz subitems:@[item]];
        NSCollectionLayoutSection *sec = [NSCollectionLayoutSection sectionWithGroup:g];
        sec.interGroupSpacing = 28;
        sec.contentInsets = NSDirectionalEdgeInsetsMake(8, 20, 32, 20);
        NSCollectionLayoutBoundarySupplementaryItem *hdr = [NSCollectionLayoutBoundarySupplementaryItem
            boundarySupplementaryItemWithLayoutSize:[NSCollectionLayoutSize sizeWithWidthDimension:[NSCollectionLayoutDimension fractionalWidthDimension:1]
                                                                                    heightDimension:[NSCollectionLayoutDimension estimatedDimension:30]]
                                         elementKind:UICollectionElementKindSectionHeader alignment:NSRectAlignmentTop];
        sec.boundarySupplementaryItems = @[hdr];
        return sec;
    }];
    _cv = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:layout];
    _cv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _cv.backgroundColor = UIColor.systemBackgroundColor;
    _cv.dataSource = self; _cv.delegate = self;
    [_cv registerClass:SFTodayCard.class forCellWithReuseIdentifier:@"card"];
    [_cv registerClass:UICollectionReusableView.class forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"hdr"];
    UIRefreshControl *rc = [UIRefreshControl new];
    [rc addTarget:self action:@selector(pull:) forControlEvents:UIControlEventValueChanged];
    _cv.refreshControl = rc;
    [self.view addSubview:_cv];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reload) name:SFCatalogChanged object:nil];
    [self reload];
}

- (void)viewDidAppear:(BOOL)a {
    [super viewDidAppear:a];
    [SFStore.shared refresh:nil];
    // while anything's in flight on the iPad, keep the UI fresh
    _poll = [NSTimer scheduledTimerWithTimeInterval:20 repeats:YES block:^(NSTimer *t) {
        BOOL busy = NO;
        for (SFStatus *s in SFStore.shared.statuses.allValues) if (s.state == SFRequestQueued || s.state == SFRequestWorking) busy = YES;
        if (busy) [SFStore.shared refresh:nil];
    }];
}
- (void)viewWillDisappear:(BOOL)a { [super viewWillDisappear:a]; [_poll invalidate]; }

- (void)pull:(UIRefreshControl *)rc { [SFStore.shared refresh:^{ [rc endRefreshing]; }]; }

- (NSArray<SFApp *> *)cards { NSArray *a = SFStore.shared.apps; return a.count > 12 ? [a subarrayWithRange:NSMakeRange(0, 12)] : a; }

- (void)reload {
    [_cv reloadData];
    SFStore *s = SFStore.shared;
    if (!s.configured) _cv.backgroundView = EmptyView(@"shippingbox", @"Set up your shelf", @"Tap the account button and add your private GitHub repo + token, the same ones you gave shelfctl on the iPad.");
    else if (!s.apps.count) _cv.backgroundView = EmptyView(@"square.stack.3d.up", @"Your shelf is empty", s.lastError ?: @"Search for any App Store app and tap Request. Your iPad will grab it, decrypt it, and stock it here.");
    else _cv.backgroundView = nil;
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)s { return self.cards.count; }

- (UICollectionReusableView *)collectionView:(UICollectionView *)cv viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)ip {
    UICollectionReusableView *v = [cv dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"hdr" forIndexPath:ip];
    UILabel *l = [v viewWithTag:7];
    if (!l) {
        l = L(F(UIFontTextStyleFootnote, UIFontWeightSemibold), UIColor.secondaryLabelColor, 1); l.tag = 7;
        [v addSubview:l];
        [NSLayoutConstraint activateConstraints:@[ [l.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [l.topAnchor constraintEqualToAnchor:v.topAnchor],
                                                   [l.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-6] ]];
    }
    NSDateFormatter *df = [NSDateFormatter new]; df.dateFormat = @"EEEE, MMMM d";
    l.text = self.cards.count ? [df stringFromDate:[NSDate date]].uppercaseString : @"";
    return v;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SFTodayCard *c = [cv dequeueReusableCellWithReuseIdentifier:@"card" forIndexPath:ip];
    SFApp *a = self.cards[ip.item];
    BOOL updated = a.addedAt.length && a.updatedAt.length && ![a.addedAt isEqualToString:a.updatedAt];
    c.eyebrow.text = ip.item == 0 ? (updated ? @"JUST UPDATED" : @"NEW ON YOUR SHELF") : (updated ? @"UPDATED" : @"ON YOUR SHELF");
    c.headline.text = a.name;
    c.name.text = a.name; c.sub.text = Subtitle(a);
    SFLoadImage(a.screenshots.firstObject ?: a.icon, c.art);
    SFLoadImage(a.icon, c.icon);
    c.get.host = self; c.get.app = a;
    return c;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip { SFPushApp(self, self.cards[ip.item]); }
@end

#pragma mark - Apps

@implementation SFAppsVC {
    UISegmentedControl *_sort;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Apps";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationItem.rightBarButtonItem = SFAccountButton(self);
    [self.tableView registerClass:SFAppCell.class forCellReuseIdentifier:@"app"];
    self.tableView.rowHeight = UITableViewAutomaticDimension; self.tableView.estimatedRowHeight = 80;
    _sort = [[UISegmentedControl alloc] initWithItems:@[@"Newest", @"A–Z"]];
    _sort.selectedSegmentIndex = 0;
    [_sort addTarget:self.tableView action:@selector(reloadData) forControlEvents:UIControlEventValueChanged];
    UIView *hdr = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 48)];
    _sort.translatesAutoresizingMaskIntoConstraints = NO; [hdr addSubview:_sort];
    [NSLayoutConstraint activateConstraints:@[ [_sort.leadingAnchor constraintEqualToAnchor:hdr.layoutMarginsGuide.leadingAnchor],
        [_sort.trailingAnchor constraintEqualToAnchor:hdr.layoutMarginsGuide.trailingAnchor], [_sort.centerYAnchor constraintEqualToAnchor:hdr.centerYAnchor] ]];
    self.tableView.tableHeaderView = hdr;
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(pull) forControlEvents:UIControlEventValueChanged];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reload) name:SFCatalogChanged object:nil];
    [self reload];
}
- (void)pull { [SFStore.shared refresh:^{ [self.refreshControl endRefreshing]; }]; }
- (void)reload {
    [self.tableView reloadData];
    self.tableView.backgroundView = SFStore.shared.apps.count ? nil
        : EmptyView(@"square.stack.3d.up", @"Nothing here yet", @"Apps you stock show up here. Find one in Search.");
}
- (NSArray<SFApp *> *)list {
    NSArray *a = SFStore.shared.apps;
    if (_sort.selectedSegmentIndex == 1)
        a = [a sortedArrayUsingComparator:^NSComparisonResult(SFApp *x, SFApp *y) { return [x.name localizedCaseInsensitiveCompare:y.name]; }];
    return a;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return self.list.count; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    NSArray *l = self.list; if (!l.count) return nil;
    long long total = 0; for (SFApp *a in l) total += a.assetSize;
    return [NSString stringWithFormat:@"%lu apps · %@ on your shelf", (unsigned long)l.count, SFBytes(total)];
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    SFAppCell *c = [tv dequeueReusableCellWithIdentifier:@"app" forIndexPath:ip];
    [c configure:self.list[ip.row] host:self];
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES]; SFPushApp(self, self.list[ip.row]);
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    SFApp *a = self.list[ip.row];
    if (![SFStore.shared localIPAFor:a]) return nil;
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"Remove Download"
        handler:^(UIContextualAction *x, UIView *v, void (^done)(BOOL)) { [SFStore.shared deleteDownload:a]; [tv reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone]; done(YES); }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}
@end

#pragma mark - Search

@interface SFSearchVC () <UISearchResultsUpdating, UISearchBarDelegate>
@end
@implementation SFSearchVC {
    UISearchController *_sc;
    NSArray<SFApp *> *_local, *_remote;
    NSString *_term;
    BOOL _searching;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Search";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    self.navigationItem.rightBarButtonItem = SFAccountButton(self);
    _sc = [[UISearchController alloc] initWithSearchResultsController:nil];
    _sc.searchResultsUpdater = self; _sc.obscuresBackgroundDuringPresentation = NO;
    _sc.searchBar.placeholder = @"Apps, games, or an App Store link";
    _sc.searchBar.delegate = self;
    self.navigationItem.searchController = _sc;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
    [self.tableView registerClass:SFAppCell.class forCellReuseIdentifier:@"app"];
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"req"];
    self.tableView.rowHeight = UITableViewAutomaticDimension; self.tableView.estimatedRowHeight = 80;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.tableView.sectionHeaderHeight = UITableViewAutomaticDimension; self.tableView.estimatedSectionHeaderHeight = 44;
    [NSNotificationCenter.defaultCenter addObserver:self.tableView selector:@selector(reloadData) name:SFCatalogChanged object:nil];
    [SFStore.shared loadPopular:^{ [self.tableView reloadData]; }];
    [self.tableView reloadData];
}

- (NSArray<SFStatus *> *)activity {
    NSArray *all = SFStore.shared.statuses.allValues;
    return [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SFStatus *s, id b) { return s.state != SFRequestReady; }]];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *t = [sc.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    _term = t;
    if (!t.length) { _local = nil; _remote = nil; [self.tableView reloadData]; return; }
    _local = [SFStore.shared.apps filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SFApp *a, id b) {
        return [a.name localizedCaseInsensitiveContainsString:t] || [a.seller localizedCaseInsensitiveContainsString:t] || [a.bundleId localizedCaseInsensitiveContainsString:t];
    }]];
    [self.tableView reloadData];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(remoteSearch:) object:nil];
    [self performSelector:@selector(remoteSearch:) withObject:t afterDelay:0.35];
}

- (void)remoteSearch:(NSString *)t {
    // pasted App Store link -> look up its id
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"apps\\.apple\\.com/.*?id(\\d+)" options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:t options:0 range:NSMakeRange(0, t.length)];
    NSString *query = m ? [t substringWithRange:[m rangeAtIndex:1]] : t;
    _searching = YES; [self.tableView reloadData];
    void (^finish)(NSArray *) = ^(NSArray *res) {
        if (![t isEqualToString:self->_term]) return;
        self->_searching = NO;
        NSMutableArray *out = [NSMutableArray array];
        for (SFApp *a in res) if (![SFStore.shared shelfAppForId:a.adamId]) [out addObject:a];
        self->_remote = out;
        [self.tableView reloadData];
    };
    if (m) {
        // FIX: build with NSURLComponents; a country with odd characters gave a nil URL and
        // dataTaskWithURL:nil throws
        NSURLComponents *uc = [NSURLComponents componentsWithString:@"https://itunes.apple.com/lookup"];
        uc.queryItems = @[ [NSURLQueryItem queryItemWithName:@"id" value:query],
                           [NSURLQueryItem queryItemWithName:@"country" value:SFStore.shared.country.length ? SFStore.shared.country : @"us"] ];
        NSURL *u = uc.URL;
        if (!u) { finish(@[]); return; }
        [[NSURLSession.sharedSession dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            NSMutableArray *out = [NSMutableArray array];
            id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            id res = [j isKindOfClass:NSDictionary.class] ? j[@"results"] : nil;
            if ([res isKindOfClass:NSArray.class]) for (NSDictionary *x in res) if ([x isKindOfClass:NSDictionary.class]) [out addObject:[SFApp fromITunes:x]];
            dispatch_async(dispatch_get_main_queue(), ^{ finish(out); });
        }] resume];
    } else {
        [SFStore.shared searchAppStore:query done:finish];
    }
}

- (BOOL)idle { return !_term.length; }

// idle layout: [activity?] + popular sections
- (BOOL)hasActivity { return self.activity.count > 0; }
- (NSDictionary *)popularSection:(NSInteger)s {
    NSInteger i = s - (self.hasActivity ? 1 : 0);
    NSArray *p = SFStore.shared.popular;
    return (i >= 0 && i < (NSInteger)p.count) ? p[i] : nil;
}
- (BOOL)isActivitySection:(NSInteger)s { return [self idle] && self.hasActivity && s == 0; }

// popular apps show their shelf copy when stocked, so the button says GET
- (SFApp *)resolve:(SFApp *)a { return [SFStore.shared shelfAppForId:a.adamId] ?: a; }

- (NSArray<SFApp *> *)unstocked:(NSArray<SFApp *> *)apps {
    SFStore *st = SFStore.shared;
    return [apps filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SFApp *a, id b) {
        SFRequestState r = [st requestStateFor:a.adamId];
        return ![st shelfAppForId:a.adamId] && r != SFRequestQueued && r != SFRequestWorking;
    }]];
}

- (void)stockAll:(UIButton *)sender {
    NSDictionary *sec = [self popularSection:sender.tag];
    NSArray *todo = [self unstocked:sec[@"apps"]];
    if (!todo.count) { Alert(self, sec[@"title"], @"Everything here is already on your shelf or on the way."); return; }
    if (!SFStore.shared.configured) { Alert(self, @"Not set up", @"Add your repo and token first (person icon, top right)."); return; }
    long long bytes = 0; for (SFApp *a in todo) bytes += a.assetSize;
    NSString *msg = [NSString stringWithFormat:@"Your iPad will grab %lu apps one at a time (about %@ total). Paid ones only work if your Apple ID owns them.",
                     (unsigned long)todo.count, SFBytes(bytes)];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Stock all %@?", sec[@"title"]]
                                                               message:msg preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Stock All" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        sender.enabled = NO; [sender setTitle:@"Adding…" forState:UIControlStateDisabled];
        [SFStore.shared requestApps:todo done:^(NSUInteger ok, NSString *err) {
            sender.enabled = YES;
            [self.tableView reloadData];
            if (err) Alert(self, [NSString stringWithFormat:@"Added %lu of %lu", (unsigned long)ok, (unsigned long)todo.count], err);
            [SFStore.shared refresh:nil];
        }];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv {
    if ([self idle]) return (self.hasActivity ? 1 : 0) + SFStore.shared.popular.count;
    return 2;
}

- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)s {
    if (![self idle] || [self isActivitySection:s]) return nil;
    NSDictionary *sec = [self popularSection:s];
    if (!sec) return nil;
    UIView *v = [UIView new];
    UILabel *t = L(F(UIFontTextStyleTitle3, UIFontWeightBold), UIColor.labelColor, 1); t.text = sec[@"title"];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.translatesAutoresizingMaskIntoConstraints = NO; b.tag = s;
    [b setTitle:@"Stock All" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [b addTarget:self action:@selector(stockAll:) forControlEvents:UIControlEventTouchUpInside];
    b.hidden = [self unstocked:sec[@"apps"]].count == 0;
    [v addSubview:t]; [v addSubview:b];
    [NSLayoutConstraint activateConstraints:@[
        [t.leadingAnchor constraintEqualToAnchor:v.layoutMarginsGuide.leadingAnchor], [t.topAnchor constraintEqualToAnchor:v.topAnchor constant:18],
        [t.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-6],
        [b.trailingAnchor constraintEqualToAnchor:v.layoutMarginsGuide.trailingAnchor], [b.firstBaselineAnchor constraintEqualToAnchor:t.firstBaselineAnchor] ]];
    return v;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s {
    if ([self idle]) return [self isActivitySection:s] ? @"On the way" : nil;
    if (s == 0) return _local.count ? @"On Your Shelf" : nil;
    return _searching && !_remote.count ? @"Searching the App Store…" : (_remote.count ? @"App Store" : nil);
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if ([self idle]) {
        if (s == [self numberOfSectionsInTableView:tv] - 1)
            return @"Tap Request on anything (or search above). Your iPad downloads it, decrypts it, and puts it on your shelf. Paid apps only work if your Apple ID owns them.";
        return nil;
    }
    if (s == 1 && _remote.count) return @"Paid apps only work if your iPad's Apple ID already owns them.";
    return nil;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s {
    if ([self idle]) return [self isActivitySection:s] ? self.activity.count : [[self popularSection:s][@"apps"] count];
    return s == 0 ? _local.count : _remote.count;
}
- (SFApp *)appAt:(NSIndexPath *)ip {
    if ([self idle]) return [self resolve:[self popularSection:ip.section][@"apps"][ip.row]];
    return (ip.section == 0 ? _local : _remote)[ip.row];
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    if ([self isActivitySection:ip.section]) {
        SFStatus *st = self.activity[ip.row];
        UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"req" forIndexPath:ip];
        UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
        cfg.text = st.name.length ? st.name : [@"App " stringByAppendingString:st.adamId];
        cfg.secondaryText = st.message;
        cfg.secondaryTextProperties.color = st.state == SFRequestFailed ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
        cfg.secondaryTextProperties.numberOfLines = 0;
        NSString *sym = st.state == SFRequestFailed ? @"exclamationmark.triangle.fill" : st.state == SFRequestQueued ? @"clock" : @"arrow.down.circle";
        cfg.image = [UIImage systemImageNamed:sym];
        cfg.imageProperties.tintColor = st.state == SFRequestFailed ? UIColor.systemRedColor : SFAccent();
        c.contentConfiguration = cfg; c.selectionStyle = UITableViewCellSelectionStyleNone;
        return c;
    }
    SFAppCell *c = [tv dequeueReusableCellWithIdentifier:@"app" forIndexPath:ip];
    [c configure:[self appAt:ip] host:self];
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if ([self isActivitySection:ip.section]) return;
    SFPushApp(self, [self appAt:ip]);
}
@end

#pragma mark - App page

@implementation SFDetailVC {
    SFApp *_app;
    UIStackView *_stack;
}
- (instancetype)initWithApp:(SFApp *)app { if ((self = [super init])) { _app = app; self.hidesBottomBarWhenPushed = NO; } return self; }

- (UIView *)divider {
    UIView *d = [UIView new]; d.backgroundColor = UIColor.separatorColor; d.translatesAutoresizingMaskIntoConstraints = NO;
    [d.heightAnchor constraintEqualToConstant:0.5].active = YES; return d;
}
- (UILabel *)sectionTitle:(NSString *)t {
    UILabel *l = L(F(UIFontTextStyleTitle2, UIFontWeightBold), UIColor.labelColor, 1); l.text = t; return l;
}

- (UIView *)stat:(NSString *)top value:(NSString *)value bottom:(NSString *)bottom {
    UILabel *a = L(F(UIFontTextStyleCaption2, UIFontWeightSemibold), UIColor.tertiaryLabelColor, 1); a.text = top.uppercaseString;
    UILabel *b = L(F(UIFontTextStyleTitle3, UIFontWeightBold), UIColor.secondaryLabelColor, 1); b.text = value;
    UILabel *c = L([UIFont preferredFontForTextStyle:UIFontTextStyleCaption1], UIColor.tertiaryLabelColor, 1); c.text = bottom;
    UIStackView *s = [[UIStackView alloc] initWithArrangedSubviews:@[a, b, c]];
    s.axis = UILayoutConstraintAxisVertical; s.alignment = UIStackViewAlignmentCenter; s.spacing = 3;
    return s;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    SFApp *a = _app;

    UIScrollView *sv = [UIScrollView new]; sv.translatesAutoresizingMaskIntoConstraints = NO; sv.alwaysBounceVertical = YES;
    [self.view addSubview:sv];
    _stack = [UIStackView new]; _stack.axis = UILayoutConstraintAxisVertical; _stack.spacing = 18;
    _stack.translatesAutoresizingMaskIntoConstraints = NO; _stack.layoutMargins = UIEdgeInsetsMake(12, 20, 40, 20); _stack.layoutMarginsRelativeArrangement = YES;
    [sv addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [sv.topAnchor constraintEqualToAnchor:self.view.topAnchor], [sv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [sv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor], [sv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_stack.topAnchor constraintEqualToAnchor:sv.contentLayoutGuide.topAnchor], [_stack.bottomAnchor constraintEqualToAnchor:sv.contentLayoutGuide.bottomAnchor],
        [_stack.leadingAnchor constraintEqualToAnchor:sv.frameLayoutGuide.leadingAnchor], [_stack.trailingAnchor constraintEqualToAnchor:sv.frameLayoutGuide.trailingAnchor] ]];

    // header
    UIImageView *icon = IconView(118); SFLoadImage(a.icon, icon);
    UILabel *name = L(F(UIFontTextStyleTitle2, UIFontWeightBold), UIColor.labelColor, 3); name.text = a.name;
    UILabel *seller = L([UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline], UIColor.secondaryLabelColor, 1); seller.text = a.seller;
    SFGetButton *get = [SFGetButton new]; get.prominent = YES; get.host = self; get.app = a;
    UIView *spacer = [UIView new];
    UIStackView *getRow = [[UIStackView alloc] initWithArrangedSubviews:@[get, [UIView new]]];
    UIStackView *meta = [[UIStackView alloc] initWithArrangedSubviews:@[name, seller, spacer, getRow]];
    meta.axis = UILayoutConstraintAxisVertical; meta.spacing = 2;
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[icon, meta]];
    header.spacing = 16; header.alignment = UIStackViewAlignmentFill;
    [_stack addArrangedSubview:header];

    // stat strip
    NSMutableArray *stats = [NSMutableArray array];
    if (a.ratingCount > 0) {
        NSString *cnt = a.ratingCount >= 1000 ? [NSString stringWithFormat:@"%.1fK", a.ratingCount / 1000.0] : @(a.ratingCount).stringValue;
        [stats addObject:[self stat:[cnt stringByAppendingString:@" Ratings"] value:[NSString stringWithFormat:@"%.1f", a.rating] bottom:@"★★★★★"]];
    }
    if (a.contentRating.length) [stats addObject:[self stat:@"Age" value:a.contentRating bottom:@"Years Old"]];
    if (a.genre.length) [stats addObject:[self stat:@"Category" value:@"•" bottom:a.genre]];
    if (a.assetSize > 0) [stats addObject:[self stat:@"Size" value:[SFBytes(a.assetSize) componentsSeparatedByString:@" "].firstObject bottom:[SFBytes(a.assetSize) componentsSeparatedByString:@" "].lastObject]];
    if (stats.count) {
        UIStackView *strip = [[UIStackView alloc] initWithArrangedSubviews:stats];
        strip.distribution = UIStackViewDistributionFillEqually;
        [_stack addArrangedSubview:[self divider]];
        [_stack addArrangedSubview:strip];
        [_stack addArrangedSubview:[self divider]];
    }

    // status note for requests
    if (!a.onShelf) {
        UILabel *note = L([UIFont preferredFontForTextStyle:UIFontTextStyleFootnote], UIColor.secondaryLabelColor, 0);
        note.text = @"Not on your shelf yet. Tap Request and your iPad will download, decrypt, and stock it.";
        [_stack addArrangedSubview:note];
    }

    // what's new
    if (a.releaseNotes.length) {
        [_stack addArrangedSubview:[self sectionTitle:@"What's New"]];
        UILabel *v = L([UIFont preferredFontForTextStyle:UIFontTextStyleFootnote], UIColor.secondaryLabelColor, 1);
        v.text = [@"Version " stringByAppendingString:a.version ?: @""];
        UILabel *n = L([UIFont preferredFontForTextStyle:UIFontTextStyleBody], UIColor.labelColor, 4); n.text = a.releaseNotes;
        [_stack setCustomSpacing:4 afterView:_stack.arrangedSubviews.lastObject];
        [_stack addArrangedSubview:v]; [_stack addArrangedSubview:n];
    }

    // screenshots
    if (a.screenshots.count) {
        [_stack addArrangedSubview:[self sectionTitle:@"Preview"]];
        UIScrollView *shots = [UIScrollView new]; shots.showsHorizontalScrollIndicator = NO; shots.clipsToBounds = NO;
        UIStackView *row = [UIStackView new]; row.spacing = 10; row.translatesAutoresizingMaskIntoConstraints = NO;
        [shots addSubview:row];
        for (NSString *u in a.screenshots) {
            UIImageView *iv = [UIImageView new]; iv.contentMode = UIViewContentModeScaleAspectFill; iv.clipsToBounds = YES;
            iv.layer.cornerRadius = 18; iv.layer.cornerCurve = kCACornerCurveContinuous; iv.backgroundColor = UIColor.secondarySystemFillColor;
            iv.translatesAutoresizingMaskIntoConstraints = NO;
            [iv.widthAnchor constraintEqualToConstant:230].active = YES; [iv.heightAnchor constraintEqualToConstant:460].active = YES;
            SFLoadImage(u, iv); [row addArrangedSubview:iv];
        }
        [NSLayoutConstraint activateConstraints:@[ [row.topAnchor constraintEqualToAnchor:shots.contentLayoutGuide.topAnchor],
            [row.bottomAnchor constraintEqualToAnchor:shots.contentLayoutGuide.bottomAnchor], [row.leadingAnchor constraintEqualToAnchor:shots.contentLayoutGuide.leadingAnchor],
            [row.trailingAnchor constraintEqualToAnchor:shots.contentLayoutGuide.trailingAnchor], [row.heightAnchor constraintEqualToAnchor:shots.frameLayoutGuide.heightAnchor],
            [shots.heightAnchor constraintEqualToConstant:460] ]];
        [_stack addArrangedSubview:shots];
    }

    // description
    if (a.desc.length) {
        UILabel *d = L([UIFont preferredFontForTextStyle:UIFontTextStyleBody], UIColor.labelColor, 6); d.text = a.desc;
        UIButton *more = [UIButton buttonWithType:UIButtonTypeSystem];
        [more setTitle:@"more" forState:UIControlStateNormal]; more.contentHorizontalAlignment = UIControlContentHorizontalAlignmentTrailing;
        // FIX: the action captured `more` strongly (more -> action -> block -> more): every app page leaked
        __weak UILabel *wd = d; __weak UIButton *wmore = more;
        [more addAction:[UIAction actionWithHandler:^(__kindof UIAction *x) { wd.numberOfLines = 0; wmore.hidden = YES; }] forControlEvents:UIControlEventTouchUpInside];
        [_stack addArrangedSubview:[self divider]];
        [_stack addArrangedSubview:d]; [_stack setCustomSpacing:0 afterView:d]; [_stack addArrangedSubview:more];
    }

    // information
    [_stack addArrangedSubview:[self sectionTitle:@"Information"]];
    NSMutableArray *rows = [NSMutableArray array];
    void (^add)(NSString *, NSString *) = ^(NSString *k, NSString *v) { if (v.length) [rows addObject:@[k, v]]; };
    add(@"Seller", a.seller); add(@"Version", a.version); add(@"Size", a.assetSize ? SFBytes(a.assetSize) : nil);
    add(@"Category", a.genre); add(@"Requires", a.minOS.length ? [NSString stringWithFormat:@"iOS %@ or later", a.minOS] : nil);
    add(@"Bundle ID", a.bundleId);
    if (a.updatedAt.length) {
        NSDate *dt = [[NSISO8601DateFormatter new] dateFromString:a.updatedAt];
        add(@"Stocked", dt ? [NSDateFormatter localizedStringFromDate:dt dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle] : nil);
    }
    for (NSArray *r in rows) {
        UILabel *k = L([UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline], UIColor.secondaryLabelColor, 1); k.text = r[0];
        UILabel *v = L([UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline], UIColor.labelColor, 2); v.text = r[1]; v.textAlignment = NSTextAlignmentRight;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[k, v]];
        [k setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        [_stack addArrangedSubview:row]; [_stack setCustomSpacing:10 afterView:row];
    }

    // downloaded file actions
    if (a.onShelf) {
        __weak typeof(self) w = self;
        UIBarButtonItem *menu = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] menu:
            [UIMenu menuWithChildren:@[
                [UIAction actionWithTitle:@"Share IPA…" image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil handler:^(__kindof UIAction *x) {
                    NSURL *f = [SFStore.shared localIPAFor:a];
                    if (f) SFHandOff(f, a, w, w.view); else Alert(w, @"Not downloaded", @"Tap GET first.");
                }],
                [UIAction actionWithTitle:@"Remove Download" image:[UIImage systemImageNamed:@"trash"] identifier:nil handler:^(__kindof UIAction *x) {
                    [SFStore.shared deleteDownload:a];
                    [NSNotificationCenter.defaultCenter postNotificationName:SFCatalogChanged object:nil];
                }] ]]];
        self.navigationItem.rightBarButtonItem = menu;
    }
}
@end

#pragma mark - Settings

@interface SFSettingsVC () <UITextFieldDelegate>
@end
@implementation SFSettingsVC {
    UITextField *_owner, *_repo, *_token, *_country;
    NSString *_testResult;
    BOOL _testing;
}
- (UITextField *)field:(NSString *)ph value:(NSString *)v secure:(BOOL)sec {
    UITextField *f = [UITextField new]; f.placeholder = ph; f.text = v; f.secureTextEntry = sec;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone; f.autocorrectionType = UITextAutocorrectionTypeNo;
    f.clearButtonMode = UITextFieldViewModeWhileEditing; f.delegate = self; f.translatesAutoresizingMaskIntoConstraints = NO;
    f.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    return f;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Shelf";
    SFStore *s = SFStore.shared;
    _owner = [self field:@"GitHub username" value:s.owner secure:NO];
    _repo = [self field:@"Private repo name" value:s.repo secure:NO];
    _token = [self field:@"github_pat_…" value:s.token secure:YES];
    _country = [self field:@"us" value:s.country secure:NO];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(done)];
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"c"];
}
- (void)store {
    SFStore *s = SFStore.shared;
    s.owner = [_owner.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    s.repo = [_repo.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    s.token = [_token.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    // FIX: trim like the other fields; "us " broke every App Store lookup/search URL
    NSString *cc = [_country.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    s.country = cc.length ? cc.lowercaseString : @"us";
    [s saveSettings];
}
- (void)done { [self store]; [SFStore.shared refresh:nil]; [self dismissViewControllerAnimated:YES completion:nil]; }
- (BOOL)textFieldShouldReturn:(UITextField *)f { [f resignFirstResponder]; return YES; }

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return s == 0 ? 4 : 1; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s { return s == 0 ? @"Your shelf" : nil; }
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s {
    if (s == 0) return @"Use the same private repo and token you gave shelfctl on the iPad. Token: fine-grained, only this repo, Contents: Read and write. It's kept in this phone's keychain.";
    if (s == 1) return _testResult;
    SFStore *st = SFStore.shared;
    if (st.lastRefresh) return [NSString stringWithFormat:@"%lu apps on the shelf · refreshed %@", (unsigned long)st.apps.count,
                                [NSDateFormatter localizedStringFromDate:st.lastRefresh dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterShortStyle]];
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    if (ip.section == 0) {
        NSArray *labels = @[@"Username", @"Repo", @"Token", @"Country"];
        UITextField *f = @[_owner, _repo, _token, _country][ip.row];
        UILabel *k = L([UIFont preferredFontForTextStyle:UIFontTextStyleBody], UIColor.labelColor, 1); k.text = labels[ip.row];
        [c.contentView addSubview:k]; [c.contentView addSubview:f];
        UILayoutGuide *m = c.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[ [k.leadingAnchor constraintEqualToAnchor:m.leadingAnchor], [k.centerYAnchor constraintEqualToAnchor:c.contentView.centerYAnchor],
            [k.widthAnchor constraintEqualToConstant:100], [f.leadingAnchor constraintEqualToAnchor:k.trailingAnchor constant:8],
            [f.trailingAnchor constraintEqualToAnchor:m.trailingAnchor], [f.topAnchor constraintEqualToAnchor:c.contentView.topAnchor],
            [f.bottomAnchor constraintEqualToAnchor:c.contentView.bottomAnchor], [f.heightAnchor constraintGreaterThanOrEqualToConstant:44] ]];
        return c;
    }
    c.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIListContentConfiguration *cfg = [UIListContentConfiguration cellConfiguration];
    if (ip.section == 1) {
        cfg.text = _testing ? @"Checking…" : @"Test Connection";
        cfg.textProperties.color = SFAccent();
        cfg.image = [UIImage systemImageNamed:@"checkmark.shield"];
    } else {
        cfg.text = @"Refresh Shelf";
        cfg.textProperties.color = SFAccent();
        cfg.image = [UIImage systemImageNamed:@"arrow.clockwise"];
    }
    c.contentConfiguration = cfg;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    [self.view endEditing:YES];
    [self store];
    if (ip.section == 1) {
        _testing = YES; [tv reloadData];
        [SFStore.shared testConnection:^(NSString *err) {
            self->_testing = NO;
            self->_testResult = err ? [@"⚠️ " stringByAppendingString:err] : @"✅ Connected. Private repo, token works.";
            [tv reloadData];
            if (!err) [SFStore.shared refresh:^{ [tv reloadData]; }];
        }];
    } else if (ip.section == 2) {
        [SFStore.shared refresh:^{ [tv reloadData]; }];
    }
}
@end
