#import <Foundation/Foundation.h>

// Copies an installed .app bundle to `outApp` and decrypts every FairPlay-encrypted
// Mach-O inside it using mremap_encrypted (works on iOS <= 15, no app launch needed).
// Fat binaries are thinned to the slice this device can decrypt.
// Returns nil on success, or an error describing what failed.
NSError *SHDecryptBundle(NSString *installedApp, NSString *outApp, NSUInteger *decryptedCount);
