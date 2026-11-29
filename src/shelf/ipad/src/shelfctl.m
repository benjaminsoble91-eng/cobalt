// shelfctl — set up and poke shelfd from a terminal on the iPad (NewTerm / SSH).
#import "SHCommon.h"
#include <notify.h>

static NSString *Ask(NSString *prompt, NSString *def) {
    if (def.length) printf("%s [%s]: ", prompt.UTF8String, def.UTF8String);
    else printf("%s: ", prompt.UTF8String);
    fflush(stdout);
    char buf[1024];
    if (!fgets(buf, sizeof buf, stdin)) return def;
    NSString *s = [[NSString stringWithUTF8String:buf] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return s.length ? s : def;
}

static void Usage(void) {
    printf("shelfctl %s\nusage:\n", SH_VERSION.UTF8String);
    puts("  shelfctl setup            connect shelfd to your private GitHub repo");
    puts("  shelfctl add <link|id>    put an App Store app on the shelf");
    puts("  shelfctl status           show the queue and recent results");
    puts("  shelfctl log [lines]      show the shelfd log");
    puts("  shelfctl kick             make shelfd check the queue right now");
    puts("  shelfctl skip             drop the app being stocked and move on");
}

static int Setup(void) {
    SHConfig *old = [SHConfig load];
    SHConfig *c = [SHConfig new];
    puts("Shelf setup. You need a PRIVATE GitHub repo and a fine-grained token");
    puts("scoped to just that repo with  Contents: Read and write.\n");
    c.owner = Ask(@"GitHub username", old.owner);
    c.repo = Ask(@"Private repo name", old.repo ?: @"shelf");
    c.token = Ask(@"Token (github_pat_...)", old.token);
    c.country = [Ask(@"App Store country code", old.country ?: @"us") lowercaseString];
    c.pollSeconds = old.pollSeconds ?: 120;
    c.autoUpdate = old ? old.autoUpdate : YES;
    c.removeAfter = old ? old.removeAfter : YES;
    if (!c.owner.length || !c.repo.length || !c.token.length) { puts("Missing values, nothing saved."); return 1; }

    printf("Checking the repo... "); fflush(stdout);
    SHGitHub *gh = [[SHGitHub alloc] initWithConfig:c];
    NSError *e = [gh checkAccess];
    if (e) { printf("\n%s\n", e.localizedDescription.UTF8String); return 1; }
    puts("ok (private, writable)");

    // Only a real 404 means there's no catalog yet: a failed GET used to look the same, and
    // re-running setup then overwrote a full catalog with an empty one.
    NSInteger st = 0; [gh getFile:@"catalog.json" sha:NULL status:&st];
    if (st != 200 && st != 404) { printf("Couldn't read catalog.json (HTTP %ld), try again.\n", (long)st); return 1; }
    if (st == 404) {
        [gh putFile:@"README.md" data:[@"# Shelf\n\nPrivate. Stocked by shelfd on my iPad, read by the Shelf app.\n" dataUsingEncoding:4] message:@"shelf: init"];
        [gh putFile:@"catalog.json" data:SHJSON(@{ @"version": @1, @"apps": @[], @"updatedAt": SHNowISO() }) message:@"shelf: empty catalog"];
        puts("Created catalog.json");
    }
    NSError *se = nil;
    if (![c save:&se]) { printf("Couldn't save config: %s\n", se.localizedDescription.UTF8String); return 1; }
    notify_post(SH_KICK_NOTIFY);
    puts("\nSaved. shelfd is live. Add apps from the Shelf app on your phone, or:  shelfctl add <App Store link>");
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { Usage(); return 1; }
        NSString *cmd = @(argv[1]);
        if ([cmd isEqualToString:@"setup"]) return Setup();
        if ([cmd isEqualToString:@"kick"]) { notify_post(SH_KICK_NOTIFY); puts("kicked"); return 0; }
        if ([cmd isEqualToString:@"skip"]) {
            NSDictionary *c = [NSDictionary dictionaryWithContentsOfFile:SH_ROOT @"/current.plist"];
            if (![c[@"adamId"] length]) { puts("nothing is being stocked right now"); return 1; }
            notify_post(SH_SKIP_NOTIFY);
            printf("skipping %s, shelfd will restart and move on\n", [c[@"adamId"] UTF8String]);
            return 0;
        }
        if ([cmd isEqualToString:@"log"]) {
            int lines = argc > 2 ? atoi(argv[2]) : 40;
            NSString *log = [NSString stringWithContentsOfFile:SH_LOG encoding:NSUTF8StringEncoding error:nil] ?: @"(no log yet)";
            NSArray *all = [log componentsSeparatedByString:@"\n"];
            NSUInteger from = all.count > (NSUInteger)lines ? all.count - lines : 0;
            puts([[all subarrayWithRange:NSMakeRange(from, all.count - from)] componentsJoinedByString:@"\n"].UTF8String);
            return 0;
        }

        SHConfig *c = [SHConfig load];
        if (!c) { puts("Not set up. Run: shelfctl setup"); return 1; }
        SHGitHub *gh = [[SHGitHub alloc] initWithConfig:c];

        if ([cmd isEqualToString:@"add"]) {
            if (argc < 3) { puts("usage: shelfctl add <App Store link or id>"); return 1; }
            NSString *adamId = SHParseAdamId(@(argv[2]));
            if (!adamId) { puts("Couldn't find an app id in that."); return 1; }
            NSDictionary *info = SHLookup(adamId, c.country);
            if (!info) { printf("App %s isn't in the %s App Store.\n", adamId.UTF8String, c.country.UTF8String); return 1; }
            BOOL ok = [gh putFile:[NSString stringWithFormat:@"queue/%@.json", adamId]
                             data:SHJSON(@{ @"adamId": adamId, @"requestedAt": SHNowISO(), @"from": @"shelfctl" })
                          message:[NSString stringWithFormat:@"request %@", info[@"trackName"]]];
            if (!ok) { puts("Couldn't write to the repo."); return 1; }
            notify_post(SH_KICK_NOTIFY);
            printf("Queued %s %s. Watch it with: shelfctl status\n", [info[@"trackName"] UTF8String], [info[@"version"] UTF8String]);
            return 0;
        }
        if ([cmd isEqualToString:@"status"]) {
            NSArray *q = [gh listDir:@"queue"];
            printf("Queue: %lu\n", (unsigned long)q.count);
            for (NSDictionary *f in q) printf("  %s\n", [f[@"name"] UTF8String]);
            puts("Recent:");
            for (NSDictionary *f in [gh listDir:@"status"]) {
                NSData *d = [gh getFile:f[@"path"] sha:NULL];
                NSDictionary *s = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                printf("  %-28s %-8s %s\n", [s[@"name"] length] ? [s[@"name"] UTF8String] : [s[@"adamId"] UTF8String],
                       [s[@"state"] UTF8String], [s[@"message"] UTF8String]);
            }
            return 0;
        }
        Usage();
        return 1;
    }
}
