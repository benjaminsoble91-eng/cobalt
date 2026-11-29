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
#include <spawn.h>
#include <sys/wait.h>
#include <signal.h>
#include <mach-o/dyld.h>
extern char **environ;
#include <mach/mach.h>
// mach_vm.h is marked unsupported in the iOS SDK; these are exported by libsystem_kernel.
extern kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
extern kern_return_t mach_vm_region(vm_map_t, mach_vm_address_t *, mach_vm_size_t *, vm_region_flavor_t,
                                    vm_region_info_t, mach_msg_type_number_t *, mach_port_t *);
#ifndef POSIX_SPAWN_START_SUSPENDED
#define POSIX_SPAWN_START_SUSPENDED 0x0080
#endif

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
#define SH_CRYPT_CHUNK (2u << 20)   // small windows so the helper can report steady progress

// Set in the decrypt helper: called after each decrypted window (bytes done, bytes total).
static void (*gDecryptProgress)(uint64_t done, uint64_t total);

// Second decrypt method, for binaries FairPlay won't release through mremap_encrypted.
// Start the binary SUSPENDED: the kernel execs it and maps its encrypted __TEXT with the FairPlay
// decrypter attached the same way a real launch does, and it stops before dyld (so no app code
// and no "needs newer iOS" check). Then read the encrypted range out of that process's memory with
// task_for_pid + mach_vm_read; each page is decrypted by the kernel as it's read. Executables only
// (an app's main binary or an .appex); frameworks can't be started on their own.
static BOOL gUseTaskDump;

static NSError *SHTaskDumpRange(NSString *srcPath, int out, uint64_t cryptoff, uint64_t cryptsize) {
    posix_spawnattr_t at;
    if (posix_spawnattr_init(&at) != 0) return SHErr(@"%@: spawnattr failed", srcPath.lastPathComponent);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_START_SUSPENDED);
    char *args[] = { (char *)srcPath.fileSystemRepresentation, NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, srcPath.fileSystemRepresentation, NULL, &at, args, environ);
    posix_spawnattr_destroy(&at);
    if (rc != 0) return SHErr(@"%@: couldn't start it suspended: %s", srcPath.lastPathComponent, strerror(rc));

    NSError *err = nil;
    mach_port_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    if (kr != KERN_SUCCESS) {
        err = SHErr(@"%@: task_for_pid failed (%d)", srcPath.lastPathComponent, kr);
    } else {
        // find the main executable's Mach-O header (dyld is MH_DYLINKER, so filter on MH_EXECUTE)
        mach_vm_address_t addr = 0, base = 0;
        for (int guard = 0; guard < 4096 && !base; guard++) {
            mach_vm_size_t size = 0;
            vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t obj = MACH_PORT_NULL;
            if (mach_vm_region(task, &addr, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) break;
            struct mach_header_64 h; mach_vm_size_t got = 0;
            if ((info.protection & VM_PROT_READ) &&
                mach_vm_read_overwrite(task, addr, sizeof h, (mach_vm_address_t)&h, &got) == KERN_SUCCESS &&
                got == sizeof h && h.magic == MH_MAGIC_64 && h.filetype == MH_EXECUTE)
                base = addr;
            addr += size;
        }
        if (!base) err = SHErr(@"%@: couldn't find its image in the suspended process", srcPath.lastPathComponent);
        else {
            void *buf = malloc(SH_CRYPT_CHUNK);
            for (uint64_t done = 0; done < cryptsize && !err; ) {
                uint64_t len = MIN((uint64_t)SH_CRYPT_CHUNK, cryptsize - done);
                mach_vm_size_t got = 0;
                kr = mach_vm_read_overwrite(task, base + cryptoff + done, len, (mach_vm_address_t)buf, &got);
                if (kr != KERN_SUCCESS || got != len) { err = SHErr(@"%@: reading decrypted pages failed (%d)", srcPath.lastPathComponent, kr); break; }
                if (pwrite(out, buf, (size_t)len, (off_t)(cryptoff + done)) != (ssize_t)len) {
                    err = SHErr(@"%@: write failed: %s", srcPath.lastPathComponent, strerror(errno)); break;
                }
                done += len;
                if (gDecryptProgress) gDecryptProgress(done, cryptsize);
            }
            free(buf);
        }
        mach_port_deallocate(mach_task_self(), task);
    }
    kill(pid, SIGKILL);
    for (int i = 0; i < 30; i++) { if (waitpid(pid, NULL, WNOHANG) != 0) break; usleep(100000); }
    return err;
}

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
    if (encrypted && gUseTaskDump) {
        NSError *de = SHTaskDumpRange(srcPath, out, enc.cryptoff, enc.cryptsize);
        if (de) { close(out); close(fd); unlink(tmp.fileSystemRepresentation); return de; }
        uint32_t zero = 0;
        pwrite(out, &zero, sizeof zero, encCmdOffset + (off_t)offsetof(struct encryption_info_command_64, cryptid));
        close(out); close(fd);
        if (rename(tmp.fileSystemRepresentation, dstPath.fileSystemRepresentation) != 0)
            return SHErr(@"rename %@: %s", dstPath.lastPathComponent, strerror(errno));
        return nil;
    }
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
            if (gDecryptProgress) gDecryptProgress(done, enc.cryptsize);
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

#pragma mark - isolated decrypt (one child process per binary)

static void HelperProgress(uint64_t done, uint64_t total) {
    char line[64];
    int n = snprintf(line, sizeof line, "P %llu %llu\n", (unsigned long long)done, (unsigned long long)total);
    if (n > 0) write(STDERR_FILENO, line, (size_t)n);
}

int SHDecryptOneMain(const char *src, const char *dst, int taskDump) {
    gDecryptProgress = HelperProgress;
    gUseTaskDump = taskDump != 0;
    @autoreleasepool {
        BOOL enc = NO;
        NSError *e = SHDecryptFile(@(src), @(dst), &enc);
        if (e) { fprintf(stderr, "%s", e.localizedDescription.UTF8String ?: "decrypt failed"); return 1; }
        return enc ? 0 : 10;
    }
}

// Helpers we SIGKILLed but couldn't reap yet (stuck in a FairPlay page fault, the kernel lets
// them go eventually). Reaped opportunistically so they don't pile up as zombies.
static NSMutableArray<NSNumber *> *gStrayHelpers;
static void ReapStrayHelpers(void) {
    for (NSNumber *n in [gStrayHelpers copy])
        if (waitpid(n.intValue, NULL, WNOHANG) != 0) [gStrayHelpers removeObject:n];
}

// Why a child process: mremap_encrypted only attaches FairPlay's decrypting pager; the actual
// decryption happens on page faults when the mapped pages are read (the pwrite after it). For an
// extension iOS has never launched, FairPlay never supplies the keys and that fault blocks forever
// in the kernel. A timeout around the syscall can't catch it, and a thread stuck in the fault can
// hold VM locks the next mmap needs. In a child, a hang costs only the child: we SIGKILL it,
// report "timed out", and SHDecryptBundle strips that extension and carries on.
// Quick check: Mach-O or fat binary? Everything else (images, plists, fonts) skips the helper.
static BOOL SHLooksMachO(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    uint32_t m = 0;
    BOOL ok = pread(fd, &m, sizeof m, 0) == sizeof m;
    close(fd);
    return ok && (m == MH_MAGIC_64 || m == MH_CIGAM_64 || m == FAT_MAGIC || m == FAT_CIGAM ||
                  m == FAT_MAGIC_64 || m == FAT_CIGAM_64);
}

// MH_EXECUTE in the slice we'd decrypt (main binary or .appex); frameworks/dylibs can't be started.
static BOOL SHIsExecutable(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    struct stat st; fstat(fd, &st);
    SHSlice sl[16]; int n = SHSlices(fd, st.st_size, sl, 16);
    int pick = n ? SHPickSlice(sl, n) : -1;
    struct mach_header_64 mh;
    BOOL exe = pick >= 0 && pread(fd, &mh, sizeof mh, (off_t)sl[pick].offset) == sizeof mh &&
               mh.magic == MH_MAGIC_64 && mh.filetype == MH_EXECUTE;
    close(fd);
    return exe;
}

// Runs one decrypt in a helper process and kills it only when it STALLS: no progress for
// `stallSec`. A slow decrypt of a big binary keeps going; a FairPlay hang (no pages coming back)
// is killed after stallSec. *mb / *secs report how much was decrypted and how long it took.
static NSError *SHDecryptFileIsolated(NSString *src, NSString *dst, BOOL *wasEncrypted, int stallSec,
                                      double *mb, double *secs, BOOL taskDump) {
    *wasEncrypted = NO; if (mb) *mb = 0; if (secs) *secs = 0;
    if (!SHLooksMachO(src)) return SHDecryptFile(src, dst, wasEncrypted);   // not a binary: plain copy path
    if (!gStrayHelpers) gStrayHelpers = [NSMutableArray array];
    ReapStrayHelpers();

    char exe[PATH_MAX]; uint32_t exeLen = sizeof exe;
    if (_NSGetExecutablePath(exe, &exeLen) != 0) return SHDecryptFile(src, dst, wasEncrypted);
    int fds[2];
    if (pipe(fds) != 0) return SHDecryptFile(src, dst, wasEncrypted);

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    posix_spawn_file_actions_addclose(&fa, fds[1]);
    char *args[] = { exe, taskDump ? (char *)"--dump-one" : (char *)"--decrypt-one",
                     (char *)src.fileSystemRepresentation, (char *)dst.fileSystemRepresentation, NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, exe, &fa, NULL, args, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    if (rc != 0) { close(fds[0]); return SHErr(@"%@: couldn't start the decrypt helper: %s", src.lastPathComponent, strerror(rc)); }

    fcntl(fds[0], F_SETFL, O_NONBLOCK);
    NSMutableData *raw = [NSMutableData data];          // everything the helper wrote
    NSMutableString *errText = [NSMutableString string]; // non-progress lines = its error message
    NSUInteger parsed = 0;
    unsigned long long done = 0, total = 0;
    char b[512]; ssize_t r;
    int status = 0;
    BOOL exited = NO;
    NSDate *start = [NSDate date], *lastProgress = start;
    for (;;) {
        while ((r = read(fds[0], b, sizeof b)) > 0) [raw appendBytes:b length:(NSUInteger)r];
        // parse complete lines since last time
        const char *bytes = raw.bytes;
        NSUInteger len = raw.length, i = parsed;
        while (i < len) {
            const char *nl = memchr(bytes + i, '\n', len - i);
            if (!nl) break;
            NSUInteger L = (NSUInteger)(nl - (bytes + i));
            if (L > 2 && bytes[i] == 'P' && bytes[i + 1] == ' ') {
                unsigned long long d = 0, t = 0;
                char tmp[64]; NSUInteger cl = MIN(L, sizeof tmp - 1);
                memcpy(tmp, bytes + i, cl); tmp[cl] = 0;
                if (sscanf(tmp, "P %llu %llu", &d, &t) == 2 && d > done) { done = d; total = t; lastProgress = [NSDate date]; }
            } else if (L) {
                [errText appendString:[[NSString alloc] initWithBytes:bytes + i length:L encoding:NSUTF8StringEncoding] ?: @""];
            }
            i += L + 1;
        }
        parsed = i;
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) { exited = YES; break; }
        if (w < 0 && errno != EINTR) break;
        if (-lastProgress.timeIntervalSinceNow >= stallSec) {
            kill(pid, SIGKILL);
            BOOL reaped = NO;
            for (int k = 0; k < 20 && !reaped; k++) {          // give it ~2 s, never block on it
                if (waitpid(pid, &status, WNOHANG) == pid) reaped = YES; else usleep(100000);
            }
            if (!reaped) [gStrayHelpers addObject:@(pid)];
            close(fds[0]);
            unlink([dst stringByAppendingString:@".shelf-tmp"].fileSystemRepresentation);
            return SHErr(@"%@: decrypt timed out, no progress for %ds (stuck at %.1f of %.1f MB, FairPlay stopped returning pages)",
                         src.lastPathComponent, stallSec, done / 1e6, total / 1e6);
        }
        usleep(200000);
    }
    while ((r = read(fds[0], b, sizeof b)) > 0) [raw appendBytes:b length:(NSUInteger)r];
    // any trailing text without a newline is part of the error message
    if (raw.length > parsed) {
        NSString *tail = [[NSString alloc] initWithBytes:(const char *)raw.bytes + parsed length:raw.length - parsed encoding:NSUTF8StringEncoding];
        if (tail.length && ![tail hasPrefix:@"P "]) [errText appendString:tail];
    }
    close(fds[0]);
    if (mb) *mb = total / 1e6;
    if (secs) *secs = -start.timeIntervalSinceNow;
    if (!exited) return SHErr(@"%@: lost track of the decrypt helper: %s", src.lastPathComponent, strerror(errno));
    if (WIFSIGNALED(status)) {
        unlink([dst stringByAppendingString:@".shelf-tmp"].fileSystemRepresentation);
        return SHErr(@"%@: decrypt helper was killed (signal %d)", src.lastPathComponent, WTERMSIG(status));
    }
    int code = WEXITSTATUS(status);
    if (code == 0) { *wasEncrypted = YES; return nil; }
    if (code == 10) return nil;
    return SHErr(@"%@", errText.length ? errText : [NSString stringWithFormat:@"%@: decrypt helper failed (exit %d)", src.lastPathComponent, code]);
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
    NSMutableArray<NSString *> *strippedDirs = [NSMutableArray array];   // "PlugIns/Foo.appex/"
    SHLog(@"  copied app in %.0fs", -[t0 timeIntervalSinceNow]);
    // relative paths (iOS reports /var as /private/var, so never slice absolute paths), and
    // symlinks are never followed (a symlinked folder could make the walk go in circles)
    NSURL *root = [NSURL fileURLWithPath:outApp isDirectory:YES];
    NSArray *keys = @[NSURLIsRegularFileKey, NSURLIsSymbolicLinkKey, NSURLFileSizeKey];
    NSDirectoryEnumerator *en = [fm enumeratorAtURL:root includingPropertiesForKeys:keys
                                            options:NSDirectoryEnumerationProducesRelativePathURLs errorHandler:nil];
    // Extension binaries (anything inside a .appex) may never decrypt if iOS never launched them
    // (FairPlay never releases their keys). That's fine: the app works without its notification/
    // widget/share extensions, so a failed extension is stripped from the bundle and we move on.
    // A failure anywhere else (the main binary, a framework) still fails the app.
    // This is decided by path: the walk is directory order, not main-binary-first (Spotify's
    // PlugIns/NotificationContentExtension came up before Spotify itself), so "first binary
    // = main binary" made an optional extension's timeout fail the whole app.
    for (NSURL *u in en) {
        NSNumber *reg = nil, *lnk = nil, *size = nil;
        [u getResourceValue:&reg forKey:NSURLIsRegularFileKey error:nil];
        [u getResourceValue:&lnk forKey:NSURLIsSymbolicLinkKey error:nil];
        [u getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
        if (lnk.boolValue) { [en skipDescendants]; continue; }
        if (!reg.boolValue || size.unsignedLongLongValue < 0x4000) continue;
        NSString *rel = u.relativePath;
        if (!rel.length) continue;
        // inside an extension we already stripped: its folder is gone from the copy
        BOOL inStripped = NO;
        for (NSString *x in strippedDirs) if ([rel hasPrefix:x]) { inStripped = YES; break; }
        if (inStripped) continue;
        NSString *dst = [outApp stringByAppendingPathComponent:rel];
        NSString *src = [installedApp stringByAppendingPathComponent:rel];
        SHStep([@"decrypting " stringByAppendingString:rel]);
        BOOL enc = NO;
        // Killed only when it stops making progress: 60 s for extensions (optional, and where
        // FairPlay hangs are common), 3 min for the main binary and frameworks. A slow but working
        // decrypt of a big binary runs to the end.
        int stall = [rel containsString:@".appex/"] ? 60 : 180;
        double mb = 0, secs = 0;
        NSError *e = SHDecryptFileIsolated(src, dst, &enc, stall, &mb, &secs, NO);
        // mremap_encrypted stalled: read it out of a suspended copy of the binary instead.
        if (e && [e.localizedDescription containsString:@"timed out"] && SHIsExecutable(src)) {
            SHLog(@"  %@ stalled the normal way, dumping it from a suspended process instead", rel);
            NSError *e2 = SHDecryptFileIsolated(src, dst, &enc, stall, &mb, &secs, YES);
            if (!e2) { e = nil; SHLog(@"  dumped %@ (%.1f MB in %.0fs)", rel, mb, secs); enc = NO; count++; }
            else e = SHErr(@"%@ / then: %@", e.localizedDescription, e2.localizedDescription);
        }
        if (e) {
            // Outside an extension: the app can't run without it, so fail the app.
            if (![rel containsString:@".appex/"]) {
                SHLog(@"  failed %@ (%@)", rel, e.localizedDescription);
                return e;
            }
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
                NSString *relExt = [extDir substringFromIndex:outApp.length];
                while ([relExt hasPrefix:@"/"]) relExt = [relExt substringFromIndex:1];
                [strippedDirs addObject:[relExt stringByAppendingString:@"/"]];
            }
            continue;
        }
        if (enc) { count++; SHLog(@"  decrypted %@ (%.1f MB in %.0fs)", rel, mb, secs); }
    }
    if (skippedExts.count)
        SHLog(@"  stripped %lu extension(s) that couldn't be decrypted (app works without them)", (unsigned long)skippedExts.count);
    if (decryptedCount) *decryptedCount = count;
    if (count == 0) SHLog(@"  note: no encrypted binaries found (already decrypted app?)");
    return nil;
}
