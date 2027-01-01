// Opens links in the default browser instead of inside YouTube. Links from descriptions and
// comments go through YouTube's URL handler, which passes them to an in-app Safari sheet.
// Shopping links and links on YouTube's own web pages have separate in-app browsers.
// Sign-in and age checks aren't touched: they have to come back to the app when they finish.
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString * const YTKACEExternalLinksKey = @"YTKACE.Preference.Sharing.ExternalBrowser";

static IMP OriginalOpenExternalURL;
static IMP OriginalInAppBrowser;
static IMP OriginalWebViewSafari;
static IMP OriginalWebViewV2Safari;

static BOOL YTKACEIsWebURL(id URL) {
    if (![URL isKindOfClass:NSURL.class] || [URL host].length == 0) return NO;
    NSString *scheme = [URL scheme].lowercaseString;
    return [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];
}

static BOOL YTKACEOpensOutside(id URL) {
    return YTKACEFeatureEnabled(YTKACEExternalLinksKey) && YTKACEIsWebURL(URL);
}

static void YTKACEOpenOutside(NSURL *URL, NSString *source) {
    YTKACEDebugLog(@"links", @"%@ %@ opened outside the app", source, URL.host);
    [UIApplication.sharedApplication openURL:URL options:@{} completionHandler:nil];
}

static void YTKACEOpenExternalURL(id receiver, SEL selector, id URL, id options) {
    SEL recent = NSSelectorFromString(@"hasOpenedURLRecently:");
    SEL open = NSSelectorFromString(@"trackAndOpenExternalURL:");
    // YouTube asks before opening the same link twice in a row, which stops a link that leads
    // back to the app from going round in circles. That's left to it.
    if (!YTKACEOpensOutside(URL) || ![receiver respondsToSelector:open] ||
        ([receiver respondsToSelector:recent] &&
         ((BOOL (*)(id, SEL, id))objc_msgSend)(receiver, recent, URL))) {
        ((void (*)(id, SEL, id, id))OriginalOpenExternalURL)(receiver, selector, URL, options);
        return;
    }
    YTKACEDebugLog(@"links", @"link %@ opened outside the app", ((NSURL *)URL).host);
    ((void (*)(id, SEL, id))objc_msgSend)(receiver, open, URL);
}

static id YTKACELinkObject(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

// The page an in-app browser is about to load. Only outside pages have an untrusted URL;
// YouTube's own pages use a different field and stay in the app.
static NSURL *YTKACEInAppBrowserURL(id renderer) {
    id container = YTKACELinkObject(renderer, @"webViewRenderer");
    id extensions = YTKACELinkObject(container, @"extensionsCurrentlySet");
    SEL get = NSSelectorFromString(@"getExtension:");
    SEL untrusted = NSSelectorFromString(@"untrustedURL");
    if (![extensions isKindOfClass:NSArray.class] || ![container respondsToSelector:get]) return nil;
    for (id extension in extensions) {
        id page = ((id (*)(id, SEL, id))objc_msgSend)(container, get, extension);
        if (![page respondsToSelector:untrusted]) continue;
        id link = ((id (*)(id, SEL))objc_msgSend)(page, untrusted);
        if (![link isKindOfClass:NSString.class] || [link length] == 0) continue;
        NSURL *URL = [NSURL URLWithString:link];
        if (YTKACEIsWebURL(URL)) return URL;
    }
    return nil;
}

static BOOL YTKACEInAppBrowser(id receiver, SEL selector, id command, id view, id renderer, id replaced) {
    if (YTKACEFeatureEnabled(YTKACEExternalLinksKey)) {
        NSURL *URL = YTKACEInAppBrowserURL(renderer);
        if (URL != nil) {
            YTKACEOpenOutside(URL, @"in-app browser");
            return YES;
        }
        YTKACEDebugLog(@"links", @"in-app browser kept, no outside link");
    }
    return ((BOOL (*)(id, SEL, id, id, id, id))OriginalInAppBrowser)(receiver, selector, command, view,
                                                                   renderer, replaced);
}

#define YTKACE_WEB_VIEW_SAFARI_HOOK(name, original) \
static void name(id receiver, SEL selector, id URL) { \
    if (YTKACEOpensOutside(URL)) { \
        YTKACEOpenOutside(URL, @"web page link"); \
        return; \
    } \
    ((void (*)(id, SEL, id))original)(receiver, selector, URL); \
}

YTKACE_WEB_VIEW_SAFARI_HOOK(YTKACEWebViewSafari, OriginalWebViewSafari)
YTKACE_WEB_VIEW_SAFARI_HOOK(YTKACEWebViewV2Safari, OriginalWebViewV2Safari)

static BOOL YTKACEInstallExternalHook(NSString *className, NSString *selector, const char *expected,
                                      IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(NSClassFromString(className), NSSelectorFromString(selector));
    const char *types = method != NULL ? method_getTypeEncoding(method) : NULL;
    return types != NULL && strcmp(types, expected) == 0 &&
        YTKACEInstallInstanceHook(className, selector, replacement, original);
}

void YTKACEInstallExternalLinksHooks(void) {
    BOOL links = YTKACEInstallExternalHook(@"YTURLHandlerImpl", @"openExternalURL:linkOpenerOptions:",
        "v32@0:8@16@24", (IMP)YTKACEOpenExternalURL, &OriginalOpenExternalURL);
    BOOL browser = YTKACEInstallExternalHook(@"YTNavigationCommandHandlerImpl",
        @"handleInAppBrowserWebView:fromView:inAppBrowserRenderer:viewControllerToReplace:",
        "B48@0:8@16@24@32@40", (IMP)YTKACEInAppBrowser, &OriginalInAppBrowser);
    NSString *safari = @"presentSafariViewControllerForURL:";
    BOOL page = YTKACEInstallExternalHook(@"YTWebViewRendererViewController", safari, "v24@0:8@16",
        (IMP)YTKACEWebViewSafari, &OriginalWebViewSafari);
    BOOL pageV2 = YTKACEInstallExternalHook(@"YTWebViewRendererViewControllerV2", safari, "v24@0:8@16",
        (IMP)YTKACEWebViewV2Safari, &OriginalWebViewV2Safari);
    YTKACEDownloadLog(@"links", @"outside hooks link=%d browser=%d page=%d/%d", links, browser, page, pageV2);
}
