#import <Foundation/Foundation.h>

// Copies an installed .app bundle to `outApp` and decrypts every FairPlay-encrypted
// Mach-O inside it using mremap_encrypted (works on iOS <= 15, no app launch needed).
// Fat binaries are thinned to the slice this device can decrypt.
// Returns nil on success, or an error describing what failed.
NSError *SHDecryptBundle(NSString *installedApp, NSString *outApp, NSUInteger *decryptedCount);

// Child-process entry point (shelfd --decrypt-one|--dump-one <src> <dst>): decrypts a single Mach-O,
// via mremap_encrypted (--decrypt-one) or by reading it out of a suspended process (--dump-one).
// Exit 0 = decrypted, 10 = nothing encrypted (copied/thinned as needed), 1 = error (message on stderr).
// SHDecryptBundle runs every binary through this in its own process, so a FairPlay hang can be
// killed instead of freezing shelfd.
int SHDecryptOneMain(const char *src, const char *dst, int taskDump);
