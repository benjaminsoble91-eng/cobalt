// Built-in "Popular" list shared by the Shelf app and the iPad Settings page.
// Bundle IDs, not links: Apple's lookup fills in name/icon/id live, and a wrong
// entry simply doesn't show up. Paid apps only work if your Apple ID owns them.
#import <Foundation/Foundation.h>

static inline NSArray<NSDictionary *> *SHPopularSections(void) {
    return @[
        @{ @"title": @"Social", @"ids": @[
            @"com.burbn.instagram", @"com.atebits.Tweetie2", @"com.zhiliaoapp.musically", @"com.toyopagroup.picaboo",
            @"com.hammerandchisel.discord", @"net.whatsapp.WhatsApp", @"ph.telegra.Telegraph", @"com.reddit.Reddit",
            @"com.burbn.barcelona", @"com.facebook.Facebook", @"com.facebook.Messenger", @"pinterest",
            @"org.whispersystems.signal", @"AlexisBarreyat.BeReal", @"com.linkedin.LinkedIn" ] },
        @{ @"title": @"Music & Video", @"ids": @[
            @"com.google.ios.youtube", @"com.spotify.client", @"com.google.ios.youtubemusic", @"com.netflix.Netflix",
            @"tv.twitch", @"com.soundcloud.TouchApp", @"com.disney.disneyplus", @"com.amazon.aiv.AIVApp",
            @"com.hulu.plus", @"com.shazam.Shazam", @"com.lemon.lvoverseas" ] },
        @{ @"title": @"Games", @"ids": @[
            @"com.kiloo.subwaysurfers", @"com.roblox.robloxmobile", @"com.supercell.laser", @"com.supercell.magic",
            @"com.supercell.scroll", @"com.innersloth.amongus", @"com.miHoYo.GenshinImpact", @"com.activision.callofduty.shooter",
            @"com.tencent.ig", @"com.dts.freefireth", @"com.king.candycrushsaga", @"com.imangi.templerun2",
            @"com.miniclip.8ballpoolmult", @"com.chess.iphone" ] },
        @{ @"title": @"Everyday", @"ids": @[
            @"com.google.chrome.ios", @"com.google.GoogleMobile", @"com.google.Gmail", @"com.google.Maps",
            @"com.openai.chat", @"com.duolingo.DuolingoMobile", @"com.microsoft.Office.Outlook", @"com.amazon.Amazon",
            @"com.ubercab.UberClient", @"com.waze.iphone", @"us.zoom.videomeetings", @"com.getdropbox.Dropbox",
            @"com.google.Drive" ] },
    ];
}
