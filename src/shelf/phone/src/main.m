#import "SFUI.h"

@interface SFAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation SFAppDelegate
static UINavigationController *Nav(UIViewController *vc, NSString *title, NSString *symbol) {
    UINavigationController *n = [[UINavigationController alloc] initWithRootViewController:vc];
    n.navigationBar.prefersLargeTitles = YES;
    n.tabBarItem = [[UITabBarItem alloc] initWithTitle:title image:[UIImage systemImageNamed:symbol] tag:0];
    return n;
}
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.tintColor = SFAccent();
    UITabBarController *tabs = [UITabBarController new];
    tabs.viewControllers = @[
        Nav([SFTodayVC new], @"Today", @"doc.text.image"),
        Nav([[SFAppsVC alloc] initWithStyle:UITableViewStylePlain], @"Apps", @"square.stack.3d.up.fill"),
        Nav([[SFSearchVC alloc] initWithStyle:UITableViewStyleInsetGrouped], @"Search", @"magnifyingglass") ];
    self.window.rootViewController = tabs;
    [self.window makeKeyAndVisible];
    [SFStore.shared refresh:nil];
    return YES;
}
- (void)applicationWillEnterForeground:(UIApplication *)app { [SFStore.shared refresh:nil]; }
@end

int main(int argc, char *argv[]) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(SFAppDelegate.class)); }
}
