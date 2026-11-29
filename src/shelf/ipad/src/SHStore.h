#import <Foundation/Foundation.h>

// Asks the iPad's own App Store (the signed-in account) to download + install an app.
// Waits until `bundleId` is installed at `version` (or any version if nil). Returns the
// installed .app path, or nil with *err set.
NSString *SHStoreFetch(NSString *adamId, NSString *bundleId, NSString *version, NSTimeInterval timeout, NSError **err);

// Installed bundle path + version for a bundle id, or nil.
NSString *SHInstalledPath(NSString *bundleId, NSString **version);

// Uninstalls an app from the iPad (best effort).
BOOL SHUninstall(NSString *bundleId);
