#import "SFCore.h"

// App Store–style GET / progress ring / INSTALL / REQUEST button. Self-contained: it
// knows how to download, request, and hand the IPA to Benstore.
@interface SFGetButton : UIControl
@property (nonatomic, strong) SFApp *app;
@property (nonatomic, weak) UIViewController *host;
@property (nonatomic) BOOL prominent;  // blue filled (app page header) vs light pill (lists)
- (void)refreshState;
@end

void SFHandOff(NSURL *ipa, SFApp *app, UIViewController *from, UIView *anchor);

@interface SFTodayVC : UIViewController
@end
@interface SFAppsVC : UITableViewController
@end
@interface SFSearchVC : UITableViewController
@end
@interface SFDetailVC : UIViewController
- (instancetype)initWithApp:(SFApp *)app;
@end
@interface SFSettingsVC : UITableViewController
@end

UIBarButtonItem *SFAccountButton(UIViewController *host);
void SFPushApp(UIViewController *from, SFApp *app);
