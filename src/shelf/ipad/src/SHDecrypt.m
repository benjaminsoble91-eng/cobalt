#import "SHDecrypt.h"
#import "SHCommon.h"
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <mach/machine.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <stddef.h>

// Exported by libsystem_kernel; declared here because it isn't in the public headers.
extern int mremap_encrypted(void *addr, size_t len, uint32_t cryptid, uint32_t cputype, uint32_t cpusubtype);

static NSError *SHErr(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static NSError *SHErr(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap]; va_end(ap);
    return [NSError errorWithDomain:@"ShelfDecrypt" code:1 userInfo:@{ NSLocalizedDescriptionKey: m }];
}

typedef struct { uint64_t offset, size; cpu_type_t type; cpu_subtype_t subtype; } SHSlice;

// Reads the fat/thin header and returns the slices in the file. Returns 0 if not Mach-O.
static int SHSlices(int fd, off_t fileSize, SHSlice *out, int max) {
    uint32_t magic = 0;
    if (pread(fd, &magic, 4, 0) != 4) return 0;
    if (magic == MH_MAGIC_64) {
        struct mach_header_64 mh; if (pread(fd, &mh, sizeof mh, 0) != sizeof mh) return 0;
        out[0] = (SHSlice){ 0, (uint64_t)fileSize, mh.cputype, mh.cpusubtype };
        return 1;
    }
    uint32_t be = OSSwapBigToHostInt32(magic);
    if (be == FAT_MAGIC || be == FAT_MAGIC_64) {
        struct fat_header fh; pread(fd, &fh, sizeof fh, 0);
        uint32_t n = OSSwapBigToHostInt32(fh.nfat_arch);
        if (n == 0 || n > 16) return 0; // also rules out Java .class files (same magic)
        int count = 0;
        for (uint32_t i = 0; i < n && count < max; i++) {
            if (be == FAT_MAGIC) {
                struct fat_arch fa; pread(fd, &fa, sizeof fa, sizeof fh + i * sizeof fa);
                out[count++] = (SHSlice){ OSSwapBigToHostInt32(fa.offset), OSSwapBigToHostInt32(fa.size),
                                          (cpu_type_t)OSSwapBigToHostInt32(fa.cputype), (cpu_subtype_t)OSSwapBigToHostInt32(fa.cpusubtype) };
            } else {
                struct fat_arch_64 fa; pread(fd, &fa, sizeof fa, sizeof fh + i * sizeof fa);
                out[count++] = (SHSlice){ OSSwapBigToHostInt64(fa.offset), OSSwapBigToHostInt64(fa.size),
                                          (cpu_type_t)OSSwapBigToHostInt32(fa.cputype), (cpu_subtype_t)OSSwapBigToHostInt32(fa.cpusubtype) };
            }
        }
        return count;
    }
    return 0;
}

// This iPad (A9X) runs plain arm64; arm64e slices can't be decrypted here.
static int SHPickSlice(SHSlice *s, int n) {
    for (int i = 0; i < n; i++)
        if (s[i].type == CPU_TYPE_ARM64 && (s[i].subtype & ~CPU_SUBTYPE_MASK) == CPU_SUBTYPE_ARM64_ALL) return i;
    for (int i = 0; i < n; i++) if (s[i].type == CPU_TYPE_ARM64) return i;
    return -1;
}

// Decrypts one slice of `srcPath` and writes it as a thin Mach-O to `dstPath`, streaming:
// the slice is copied in chunks and the encrypted range is mapped, decrypted (mremap_encrypted)
// and written back one window at a time, so even a 300 MB binary needs only a few MB of memory
// (background daemons get killed by iOS for holding big buffers).
// *wasEncrypted tells the caller whether anything needed decrypting.
#define SH_COPY_CHUNK  (4u << 20)
#define SH_CRYPT_CHUNK (16u << 20)

static NSError *SHDecryptFile(NSString *srcPath, NSString *dstPath, BOOL *wasEncrypted) {
    *wasEncrypted = NO;
    int fd = open(srcPath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return SHErr(@"open %@: %s", srcPath.lastPathComponent, strerror(errno));
    struct stat st; fstat(fd, &st);

    SHSlice slices[16]; int n = SHSlices(fd, st.st_size, slices, 16);
    if (n == 0) { close(fd); return nil; }          // not Mach-O, leave as-is
    int pick = SHPickSlice(slices, n);
    if (pick < 0) { close(fd); return nil; }         // no arm64 slice (watch binary): leave it
    SHSlice sl = slices[pick];

    // header + load commands only
    struct mach_header_64 mh;
    if (pread(fd, &mh, sizeof mh, (off_t)sl.offset) != sizeof mh || mh.magic != MH_MAGIC_64) {
        close(fd); return SHErr(@"%@: bad slice header", srcPath.lastPathComponent);
    }
    NSMutableData *cmds = [NSMutableData dataWithLength:mh.sizeofcmds];
    if (pread(fd, cmds.mutableBytes, mh.sizeofcmds, (off_t)(sl.offset + sizeof mh)) != (ssize_t)mh.sizeofcmds) {
        close(fd); return SHErr(@"%@: short read of load commands", srcPath.lastPathComponent);
    }
    struct encryption_info_command_64 enc = {0};
    off_t encCmdOffset = -1;                          // offset of the command inside the slice
    uint8_t *p = cmds.mutableBytes, *endp = p + cmds.length;
    for (uint32_t i = 0; i < mh.ncmds && p + sizeof(struct load_command) <= endp; i++) {
        struct load_command *lc = (struct load_command *)p;
        if (lc->cmdsize == 0) break;
        if (lc->cmd == LC_ENCRYPTION_INFO_64 && p + sizeof enc <= endp) {
            memcpy(&enc, p, sizeof enc);
            encCmdOffset = (off_t)(sizeof mh + (p - (uint8_t *)cmds.mutableBytes));
            break;
        }
        p += lc->cmdsize;
    }

    BOOL encrypted = encCmdOffset >= 0 && enc.cryptid != 0;
    BOOL thin = n > 1;
    if (!encrypted && !thin) { close(fd); return nil; }   // nothing to change
    *wasEncrypted = encrypted;
    if (encrypted && (uint64_t)enc.cryptoff + enc.cryptsize > sl.size) {
        close(fd); return SHErr(@"%@: crypt range past end of slice", srcPath.lastPathComponent);
    }

    NSString *tmp = [dstPath stringByAppendingString:@".shelf-tmp"];
    int out = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, st.st_mode & 0777);
    if (out < 0) { close(fd); return SHErr(@"create %@: %s", tmp.lastPathComponent, strerror(errno)); }

    // 1. copy the slice as-is, in chunks
    void *buf = malloc(SH_COPY_CHUNK);
    for (uint64_t done = 0; done < sl.size; ) {
        size_t want = (size_t)MIN((uint64_t)SH_COPY_CHUNK, sl.size - done);
        ssize_t r = pread(fd, buf, want, (off_t)(sl.offset + done));
        if (r <= 0 || pwrite(out, buf, (size_t)r, (off_t)done) != r) {
            free(buf); close(out); close(fd); unlink(tmp.fileSystemRepresentation);
            return SHErr(@"%@: copy failed: %s", srcPath.lastPathComponent, strerror(errno));
        }
        done += (uint64_t)r;
    }
    free(buf);

    // 2. decrypt the encrypted range window by window, writing plaintext over the copy.
    // mremap_encrypted can hang indefinitely on extension binaries that iOS never launched
    // (the kernel doesn't have their FairPlay keys cached). Run it on a worker thread with
    // a timeout; if it stalls, skip the binary rather than blocking the whole queue.
    if (encrypted) {
        long pg = getpagesize();
        __block NSError *cryptErr = nil;
        for (uint64_t done = 0; done < enc.cryptsize && !cryptErr; ) {
            uint64_t len = MIN((uint64_t)SH_CRYPT_CHUNK, enc.cryptsize - done);
            off_t fileOff = (off_t)(sl.offset + enc.cryptoff + done);
            off_t aligned = fileOff & ~((off_t)pg - 1);
            size_t delta = (size_t)(fileOff - aligned);
            size_t mapLen = (size_t)len + delta;
            void *base = mmap(NULL, mapLen, PROT_READ | PROT_EXEC, MAP_PRIVATE, fd, aligned);
            if (base == MAP_FAILED) {
                close(out); close(fd); unlink(tmp.fileSystemRepresentation);
                return SHErr(@"%@: mmap: %s", srcPath.lastPathComponent, strerror(errno));
            }
            // Run mremap_encrypted with a 90-second timeout per window.
            __block int mre = -1;
            __block int mreErrno = 0;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            uint32_t cid = enc.cryptid, ctype = (uint32_t)sl.type, csub = (uint32_t)sl.subtype;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                mre = mremap_encrypted(base, mapLen, cid, ctype, csub);
                if (mre != 0) mreErrno = errno;
                dispatch_semaphore_signal(sem);
            });
            long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 90LL * NSEC_PER_SEC));
            if (waited != 0) {
                // Timed out — mremap_encrypted hung (extension binary with no cached keys).
                // Can't safely munmap while the syscall thread is still inside it, but we're
                // about to delete this temp file anyway. Skip this binary.
                close(out); close(fd); unlink(tmp.fileSystemRepresentation);
                return SHErr(@"%@: mremap_encrypted timed out (90s) — extension binary was never launched, skipping",
                             srcPath.lastPathComponent);
            }
            if (mre != 0) {
                munmap(base, mapLen); close(out); close(fd); unlink(tmp.fileSystemRepresentation);
                return SHErr(@"%@: mremap_encrypted failed (%s). Is the app fully installed and owned by this Apple ID?",
                             srcPath.lastPathComponent, strerror(mreErrno));
            }
            ssize_t w = pwrite(out, (uint8_t *)base + delta, (size_t)len, (off_t)(enc.cryptoff + done));
            munmap(base, mapLen);
            if (w != (ssize_t)len) {
                close(out); close(fd); unlink(tmp.fileSystemRepresentation);
                return SHErr(@"%@: write failed: %s", srcPath.lastPathComponent, strerror(errno));
            }
            done += len;
        }
        // 3. mark it decrypted
        uint32_t zero = 0;
        pwrite(out, &zero, sizeof zero, encCmdOffset + (off_t)offsetof(struct encryption_info_command_64, cryptid));
    }

    close(out); close(fd);
    if (rename(tmp.fileSystemRepresentation, dstPath.fileSystemRepresentation) != 0)
        return SHErr(@"rename %@: %s", dstPath.lastPathComponent, strerror(errno));
    return nil;
}

NSError *SHDecryptBundle(NSString *installedApp, NSString *outApp, NSUInteger *decryptedCount) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:outApp error:nil];
    [fm createDirectoryAtPath:outApp.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *err = nil;
    SHStep([@"copying " stringByAppendingString:installedApp.lastPathComponent]);
    NSDate *t0 = [NSDate date];
    if (![fm copyItemAtPath:installedApp toPath:outApp error:&err])
        return SHErr(@"copy bundle: %@", err.localizedDescription);

    // Watch apps are arm64_32 and can't be decrypted on an iPad; Benstore can't sign them usefully either.
    [fm removeItemAtPath:[outApp stringByAppendingPathComponent:@"Watch"] error:nil];
    [fm removeItemAtPath:[outApp stringByAppendingPathComponent:@"com.apple.WatchPlaceholder"] error:nil];

    NSUInteger count = 0;
    NSMutableArray *skippedExts = [NSMutableArray array];
    SHLog(@"  copied app in %.0fs", -[t0 timeIntervalSinceNow]);
    // relative paths (iOS reports /var as /private/var, so never slice absolute paths), and
    // symlinks are never followed (a symlinked folder could make the walk go in circles)
    NSURL *root = [NSURL fileURLWithPath:outApp isDirectory:YES];
    NSArray *keys = @[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey];
    NSDirectoryEnumerator *en = [fm enumeratorAtURL:root includingPropertiesForKeys:keys
                                            options:NSDirectoryEnumerationProducesRelativePathURLs errorHandler:nil];
    // The main app binary is decrypted first. Extension binaries (.appex) may time out if
    // iOS never launched them (no cached FairPlay keys). That's fine — the app works without
    // its notification/widget/share extensions. We skip timed-out extensions and strip them
    // from the bundle so codesigning stays clean.
    BOOL isMainBinary = YES;
    for (NSURL *u in en) {
        NSNumber *reg = nil, *lnk = nil, *size = nil;
        [u getResourceValue:&reg forKey:NSURLIsRegularFileKey error:nil];
        [u getResourceValue:&lnk forKey:NSURLIsSymbolicLinkKey error:nil];
        [u getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        if (lnk.boolValue) { [en skipDescendants]; continue; }
        if (!reg.boolValue || size.unsignedLongLongValue < 0x4000) continue;
        NSString *rel = u.relativePath;
        if (!rel.length) continue;
        NSString *dst = [outApp stringByAppendingPathComponent:rel];
        NSString *src = [installedApp stringByAppendingPathComponent:rel];
        SHStep([@"decrypting " stringByAppendingString:rel]);
        BOOL enc = NO;
        NSError *e = SHDecryptFile(src, dst, &enc);
        if (e) {
            // If the main binary fails, the whole app is broken — bail out.
            if (isMainBinary) return e;
            // Extension binary timed out or failed — find which .appex it belongs to and
            // remove that extension entirely so codesigning doesn't trip over a half-decrypted
            // binary. The app will work fine without its extensions.
            NSString *desc = e.localizedDescription ?: @"";
            BOOL timedOut = [desc containsString:@"timed out"];
            SHLog(@"  %@ %@ (%@), stripping extension",
                  timedOut ? @"skipped" : @"failed", rel, desc);
            // Walk up the path to find the PlugIns/Foo.appex component
            NSString *extDir = nil;
            NSArray *comps = [rel pathComponents];
            for (NSUInteger i = 0; i < comps.count; i++) {
                if ([comps[i] hasSuffix:@".appex"]) {
                    extDir = [[outApp stringByAppendingPathComponent:
                              [[comps subarrayWithRange:NSMakeRange(0, i + 1)] componentsJoinedByString:@"/"]] copy];
                    break;
                }
            }
            if (extDir) {
                [fm removeItemAtPath:extDir error:nil];
                [skippedExts addObject:rel];
            }
            continue;
        }
        if (enc) { count++; isMainBinary = NO; SHLog(@"  decrypted %@", rel); }
        else isMainBinary = NO;
    }
    if (skippedExts.count)
        SHLog(@"  stripped %lu extension(s) that couldn't be decrypted (app works without them)", (unsigned long)skippedExts.count);
    if (decryptedCount) *decryptedCount = count;
    if (count == 0) SHLog(@"  note: no encrypted binaries found (already decrypted app?)");
    return nil;
}
