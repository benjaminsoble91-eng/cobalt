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

// Decrypts one slice of `srcPath` and writes it as a thin Mach-O to `dstPath`.
// *wasEncrypted tells the caller whether anything needed decrypting.
static NSError *SHDecryptFile(NSString *srcPath, NSString *dstPath, BOOL *wasEncrypted) {
    *wasEncrypted = NO;
    int fd = open(srcPath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return SHErr(@"open %@: %s", srcPath.lastPathComponent, strerror(errno));
    struct stat st; fstat(fd, &st);

    SHSlice slices[16]; int n = SHSlices(fd, st.st_size, slices, 16);
    if (n == 0) { close(fd); return nil; } // not Mach-O, leave as-is
    int pick = SHPickSlice(slices, n);
    if (pick < 0) { close(fd); return nil; } // no arm64 slice (e.g. watch binary) — leave it
    SHSlice sl = slices[pick];

    NSMutableData *slice = [NSMutableData dataWithLength:(NSUInteger)sl.size];
    if (pread(fd, slice.mutableBytes, (size_t)sl.size, (off_t)sl.offset) != (ssize_t)sl.size) {
        close(fd); return SHErr(@"short read %@", srcPath.lastPathComponent);
    }

    struct mach_header_64 *mh = slice.mutableBytes;
    if (mh->magic != MH_MAGIC_64) { close(fd); return SHErr(@"%@: bad slice magic", srcPath.lastPathComponent); }

    struct encryption_info_command_64 *enc = NULL;
    uint8_t *p = (uint8_t *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        struct load_command *lc = (struct load_command *)p;
        if ((uint8_t *)lc + sizeof *lc > (uint8_t *)slice.mutableBytes + slice.length) break;
        if (lc->cmd == LC_ENCRYPTION_INFO_64) { enc = (struct encryption_info_command_64 *)lc; break; }
        p += lc->cmdsize;
    }

    BOOL thinNeeded = (n > 1);
    if (!enc || enc->cryptid == 0) {
        close(fd);
        if (thinNeeded) { [slice writeToFile:dstPath atomically:NO]; chmod(dstPath.fileSystemRepresentation, st.st_mode & 0777); }
        return nil;
    }

    *wasEncrypted = YES;
    uint32_t cryptoff = enc->cryptoff, cryptsize = enc->cryptsize, cryptid = enc->cryptid;
    if ((uint64_t)cryptoff + cryptsize > sl.size) { close(fd); return SHErr(@"%@: crypt range past end of slice", srcPath.lastPathComponent); }

    long pg = getpagesize();
    off_t mapOff = (off_t)(sl.offset + cryptoff);
    off_t aligned = mapOff & ~((off_t)pg - 1);
    size_t delta = (size_t)(mapOff - aligned);

    void *base = mmap(NULL, cryptsize + delta, PROT_READ | PROT_EXEC, MAP_PRIVATE, fd, aligned);
    if (base == MAP_FAILED) { close(fd); return SHErr(@"%@: mmap: %s", srcPath.lastPathComponent, strerror(errno)); }

    // The kernel's FairPlay hook decrypts the mapping in place.
    int rc = mremap_encrypted(base, cryptsize + delta, cryptid, (uint32_t)sl.type, (uint32_t)sl.subtype);
    if (rc != 0) {
        int e = errno; munmap(base, cryptsize + delta); close(fd);
        return SHErr(@"%@: mremap_encrypted failed (%s). Is the app fully installed and owned by this Apple ID?",
                     srcPath.lastPathComponent, strerror(e));
    }

    memcpy((uint8_t *)slice.mutableBytes + cryptoff, (uint8_t *)base + delta, cryptsize);
    munmap(base, cryptsize + delta);
    close(fd);

    enc->cryptid = 0;

    NSString *tmp = [dstPath stringByAppendingString:@".shelf-tmp"];
    if (![slice writeToFile:tmp atomically:NO]) return SHErr(@"write %@ failed", dstPath.lastPathComponent);
    chmod(tmp.fileSystemRepresentation, st.st_mode & 0777);
    if (rename(tmp.fileSystemRepresentation, dstPath.fileSystemRepresentation) != 0)
        return SHErr(@"rename %@: %s", dstPath.lastPathComponent, strerror(errno));
    return nil;
}

NSError *SHDecryptBundle(NSString *installedApp, NSString *outApp, NSUInteger *decryptedCount) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:outApp error:nil];
    [fm createDirectoryAtPath:outApp.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *err = nil;
    if (![fm copyItemAtPath:installedApp toPath:outApp error:&err])
        return SHErr(@"copy bundle: %@", err.localizedDescription);

    // Watch apps are arm64_32 and can't be decrypted on an iPad; Benstore can't sign them usefully either.
    [fm removeItemAtPath:[outApp stringByAppendingPathComponent:@"Watch"] error:nil];
    [fm removeItemAtPath:[outApp stringByAppendingPathComponent:@"com.apple.WatchPlaceholder"] error:nil];

    NSUInteger count = 0;
    NSDirectoryEnumerator *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:outApp]
                         includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey]
                                            options:0 errorHandler:nil];
    for (NSURL *u in en) {
        NSNumber *reg, *lnk, *size;
        [u getResourceValue:&reg forKey:NSURLIsRegularFileKey error:nil];
        [u getResourceValue:&lnk forKey:NSURLIsSymbolicLinkKey error:nil];
        [u getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        if (!reg.boolValue || lnk.boolValue || size.unsignedLongLongValue < 0x4000) continue;

        NSString *rel = [u.path substringFromIndex:outApp.length];
        NSString *src = [installedApp stringByAppendingString:rel];
        BOOL enc = NO;
        NSError *e = SHDecryptFile(src, u.path, &enc);
        if (e) return e;
        if (enc) { count++; SHLog(@"  decrypted %@", rel); }
    }
    if (decryptedCount) *decryptedCount = count;
    if (count == 0) SHLog(@"  note: no encrypted binaries found (already decrypted app?)");
    return nil;
}
