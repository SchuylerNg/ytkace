// Feeds squeezed into a narrow column in the middle of the screen.
//
// On a wide screen YouTube centers a feed by adding side margins worked out from the feed's
// width (YTInnerTubeCollectionViewController, prepareForWidthChangeIfNeeded:height:). It skips
// that while the app is in the background. When the screen turns back to portrait there, such as
// after leaving a landscape video for PiP, the feed keeps landscape's margins: the width doesn't
// change again once the app is open, so nothing works them out again. This does.
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP OriginalFeedWillLayout;
static const void *YTKACEFeedMissedWidthKey = &YTKACEFeedMissedWidthKey;

static NSHashTable<UIViewController *> *YTKACEFeeds(void) {
    static NSHashTable<UIViewController *> *feeds;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ feeds = [NSHashTable weakObjectsHashTable]; });
    return feeds;
}

// The width YouTube last worked the margins out for; 0 when it hasn't yet.
static double YTKACEFeedPreparedWidth(id feed) {
    Ivar ivar = class_getInstanceVariable(object_getClass(feed), "_lastLayoutWidth");
    const char *type = ivar != NULL ? ivar_getTypeEncoding(ivar) : NULL;
    if (type == NULL || type[0] != 'd') return 0.0;
    return *(double *)((uint8_t *)(__bridge void *)feed + ivar_getOffset(ivar));
}

static BOOL YTKACEFeedWidthIsStale(UIViewController *feed) {
    const double prepared = YTKACEFeedPreparedWidth(feed);
    const double width = CGRectGetWidth(feed.viewIfLoaded.bounds);
    return prepared > 0.0 && width > 0.0 && fabs(prepared - width) > 0.5;
}

// New margins alone don't move anything: the layout keeps its positions, and the videos the
// size they were measured at.
static void YTKACEFeedRelayout(UIViewController *feed) {
    SEL getter = NSSelectorFromString(@"collectionView");
    if (![feed respondsToSelector:getter]) return;
    UICollectionView *list = ((id (*)(id, SEL))objc_msgSend)(feed, getter);
    if (![list isKindOfClass:UICollectionView.class]) return;
    [list.collectionViewLayout invalidateLayout];
    SEL relayout = NSSelectorFromString(@"relayoutItems");
    if ([list respondsToSelector:relayout]) ((void (*)(id, SEL))objc_msgSend)(list, relayout);
}

static void YTKACEFeedWillLayout(UIViewController *receiver, SEL selector) {
    const double before = YTKACEFeedPreparedWidth(receiver);
    ((void (*)(id, SEL))OriginalFeedWillLayout)(receiver, selector);
    [YTKACEFeeds() addObject:receiver];

    const BOOL missed = objc_getAssociatedObject(receiver, YTKACEFeedMissedWidthKey) != nil;
    const CGSize size = receiver.view.bounds.size;
    if (YTKACEFeedWidthIsStale(receiver)) {
        // During a rotation YouTube can prepare for the new width before the view has it.
        if (receiver.transitionCoordinator != nil) return;
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
            objc_setAssociatedObject(receiver, YTKACEFeedMissedWidthKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        SEL prepare = NSSelectorFromString(@"prepareForWidthChangeIfNeeded:height:");
        if (![receiver respondsToSelector:prepare]) return;
        ((void (*)(id, SEL, double, double))objc_msgSend)(receiver, prepare, size.width, size.height);
    } else if (!missed) {
        return;
    }
    objc_setAssociatedObject(receiver, YTKACEFeedMissedWidthKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEDebugLog(@"feedwidth", @"%@ margins were for %.0f, view is %.0f", NSStringFromClass(receiver.class),
                   before, size.width);
    // Not in the middle of this layout pass.
    __weak UIViewController *weakFeed = receiver;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *feed = weakFeed;
        if (feed != nil) YTKACEFeedRelayout(feed);
    });
}

void YTKACEInstallFeedWidthHooks(void) {
    if (!YTKACEInstallInstanceHook(@"YTInnerTubeCollectionViewController", @"viewWillLayoutSubviews",
                                   (IMP)YTKACEFeedWillLayout, &OriginalFeedWillLayout)) return;
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
                                                    object:nil
                                                     queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *note) {
        for (UIViewController *feed in YTKACEFeeds().allObjects) {
            if (YTKACEFeedWidthIsStale(feed) || objc_getAssociatedObject(feed, YTKACEFeedMissedWidthKey) != nil) {
                [feed.viewIfLoaded setNeedsLayout];
            }
        }
    }];
}
