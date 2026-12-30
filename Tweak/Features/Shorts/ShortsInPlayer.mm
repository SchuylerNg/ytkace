// Opens Shorts in the normal video player. A tapped Short arrives as a command with a Shorts
// endpoint; it's swapped for YouTube's own "watch this video" command before the app picks a
// tab or a player for it.
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP OriginalNavigate;

static id YTKACEReelObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static BOOL YTKACEReelBool(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] && ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

static id YTKACEReelEndpoint(id command) {
    id extension = YTKACEReelObject(NSClassFromString(@"YTIReelWatchEndpoint"), @"reelWatchEndpoint");
    SEL has = NSSelectorFromString(@"hasExtension:");
    SEL get = NSSelectorFromString(@"getExtension:");
    if (extension == nil || ![command respondsToSelector:has] || ![command respondsToSelector:get] ||
        !((BOOL (*)(id, SEL, id))objc_msgSend)(command, has, extension)) {
        return nil;
    }
    return ((id (*)(id, SEL, id))objc_msgSend)(command, get, extension);
}

static NSString *YTKACEReelVideoID(id endpoint) {
    id videoID = YTKACEReelObject(endpoint, @"videoId");
    return [videoID isKindOfClass:NSString.class] && [videoID length] != 0 ? videoID : nil;
}

// Only plain Shorts: ads, live previews and posts share the endpoint but aren't videos the
// normal player can open, and downloaded Shorts have no online video to load.
static BOOL YTKACEReelIsPlainShort(id endpoint) {
    SEL type = NSSelectorFromString(@"videoType");
    int videoType = [endpoint respondsToSelector:type] ? ((int (*)(id, SEL))objc_msgSend)(endpoint, type) : 0;
    return (videoType == 0 || videoType == 2) && !YTKACEReelBool(endpoint, @"isForShortsOffline") &&
        // Sent when the app reopens where you left off in Shorts, not by a tap.
        !YTKACEReelBool(endpoint, @"hasResumeToShortsConfig");
}

// The Shorts tab keeps the Shorts player, both when it's opened and for anything tapped in it.
static BOOL YTKACEReelBelongsToTab(id receiver, id event, NSString *videoID) {
    id pivot = YTKACEReelObject(YTKACEReelObject(receiver, @"appViewController"), @"pivotBarViewController");
    id selected = YTKACEReelObject(pivot, @"selectedPivotIdentifier");
    if ([selected isKindOfClass:NSString.class] && [selected isEqualToString:@"FEshorts"]) return YES;
    // The tab's own command can carry the first Short to play.
    id items = YTKACEReelObject(YTKACEReelObject(pivot, @"renderer"), @"itemsArray");
    if ([items isKindOfClass:NSArray.class]) {
        for (id item in items) {
            id command = YTKACEReelObject(YTKACEReelObject(item, @"yt_pivotBarItem"), @"navigationEndpoint");
            if ([YTKACEReelVideoID(YTKACEReelEndpoint(command)) isEqualToString:videoID]) return YES;
        }
    }
    id view = YTKACEReelObject(event, @"fromView");
    if (![view isKindOfClass:UIView.class]) return NO;
    for (UIView *parent = view; parent != nil; parent = parent.superview) {
        if ([NSStringFromClass(parent.class) containsString:@"PivotBar"]) return YES;
    }
    return NO;
}

static id YTKACEWatchCommandForShort(id receiver, id command, id event) {
    id endpoint = YTKACEReelEndpoint(command);
    NSString *videoID = YTKACEReelVideoID(endpoint);
    if (videoID == nil || !YTKACEReelIsPlainShort(endpoint) ||
        YTKACEReelBelongsToTab(receiver, event, videoID)) {
        return nil;
    }
    Class commandClass = NSClassFromString(@"YTICommand");
    SEL make = NSSelectorFromString(@"watchNavigationEndpointWithVideoID:");
    if (![commandClass respondsToSelector:make]) return nil;
    id watch = ((id (*)(id, SEL, id))objc_msgSend)(commandClass, make, videoID);
    if (!YTKACEReelBool(watch, @"hasWatchEndpoint")) return nil;
    YTKACEDebugLog(@"shorts", @"opening %@ in the normal player", videoID);
    return watch;
}

static BOOL YTKACENavigate(id receiver, SEL selector, id command, id event) {
    id watch = YTKACEFeatureEnabled(@"YTKACE.Preference.Shorts.NormalPlayer")
        ? YTKACEWatchCommandForShort(receiver, command, event) : nil;
    return ((BOOL (*)(id, SEL, id, id))OriginalNavigate)(receiver, selector, watch ?: command, event);
}

void YTKACEInstallShortsInPlayerHooks(void) {
    YTKACEInstallInstanceHook(@"YTNavigationCommandHandlerImpl", @"navigateWithEndpoint:event:",
                              (IMP)YTKACENavigate, &OriginalNavigate);
}
