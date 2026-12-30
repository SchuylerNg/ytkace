#import "SponsorClient.h"
#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../../UI/OverlayButtonHost.h"
#import "../Downloads/DownloadLog.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <math.h>

// Chapters written by SponsorBlock users, in place of YouTube's automatic ones.
// YouTube's macro markers controller hands one list of chapters to the player
// bar, its title, the chapter skip gestures and the previous/next buttons, so
// answering with our list there changes all of them.

static NSString * const YTKACEChaptersKey = @"YTKACE.Preference.SponsorBlock.Chapters";

static IMP OriginalVisibleChapters;
static IMP OriginalParseMarkers;
static IMP OriginalMarkersTotalTime;
static IMP OriginalBarSetChapters;
static IMP OriginalBarTitleTapEnabled;
static IMP OriginalTitleTapped;

void YTKACESponsorSeekActive(double time);

static BOOL YTKACEChaptersEnabled(void) {
    return YTKACESponsorBlockEnabled() && YTKACEFeatureEnabled(YTKACEChaptersKey);
}

static id YTKACEChapterGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static void YTKACEChapterCall(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if ([object respondsToSelector:selector]) ((void (*)(id, SEL))objc_msgSend)(object, selector);
}

static double YTKACEChapterDouble(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] ? ((double (*)(id, SEL))objc_msgSend)(object, selector) : 0.0;
}

static double YTKACEChapterDoubleIvar(id object, const char *name) {
    Ivar ivar = object == nil ? NULL : class_getInstanceVariable(object_getClass(object), name);
    const char *type = ivar == NULL ? NULL : ivar_getTypeEncoding(ivar);
    if (type == NULL || type[0] != 'd') return 0.0;
    double value = 0.0;
    memcpy(&value, (const char *)(__bridge const void *)object + ivar_getOffset(ivar), sizeof(value));
    return value;
}

// Seconds. A shorter gap between two chapters joins the one before it.
static const double YTKACEChapterShortGap = 3.0;
static const double YTKACEChapterSliver = 1.0;

// Turns submitted chapters, which can overlap, nest and leave gaps, into spans
// that cover 0 to `total` in order, as YouTube expects. Spans without a title
// are parts nobody named. nil when fewer than two chapters fit the video.
static NSArray<NSDictionary *> *YTKACEChapterSpans(NSArray<NSDictionary *> *items, double total) {
    if (!isfinite(total) || total <= 0.0 || items.count > 300) return nil;
    NSMutableArray<NSDictionary *> *chapters = [NSMutableArray array];
    NSMutableSet<NSNumber *> *points = [NSMutableSet setWithObjects:@0.0, @(total), nil];
    for (NSDictionary *item in items) {
        const double start = [item[@"start"] doubleValue];
        const double end = MIN([item[@"end"] doubleValue], total);
        const double duration = [item[@"duration"] doubleValue];
        // Written for another cut of the video, or an ad is playing.
        if (duration > 0.0 ? fabs(duration - total) > 3.0 : [item[@"end"] doubleValue] > total + 3.0) continue;
        if (end - start < YTKACEChapterSliver) continue;
        [chapters addObject:@{@"start": @(start), @"end": @(end), @"title": item[@"title"]}];
        [points addObject:@(start)];
        [points addObject:@(end)];
    }
    if (chapters.count < 2) return nil;

    NSArray<NSNumber *> *edges = [points.allObjects sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray<NSMutableDictionary *> *spans = [NSMutableArray array];
    NSDictionary *previous = nil;
    double lead = -1.0;
    NSUInteger titled = 0;
    for (NSUInteger index = 0; index + 1 < edges.count; index++) {
        const double from = edges[index].doubleValue;
        const double to = edges[index + 1].doubleValue;
        // The shortest chapter here is the most specific one.
        NSDictionary *best = nil;
        double bestLength = INFINITY;
        for (NSDictionary *chapter in chapters) {
            const double start = [chapter[@"start"] doubleValue];
            const double end = [chapter[@"end"] doubleValue];
            if (start > from || end < to || end - start >= bestLength) continue;
            best = chapter;
            bestLength = end - start;
        }
        const BOOL brief = to - from < (best == nil ? YTKACEChapterShortGap : YTKACEChapterSliver);
        if (spans.count != 0 && (brief || best == previous)) {
            spans.lastObject[@"end"] = @(to);
            continue;
        }
        if (brief) {
            if (lead < 0.0) lead = from;
            continue;
        }
        NSMutableDictionary *span = [@{@"start": @(lead >= 0.0 ? lead : from), @"end": @(to)} mutableCopy];
        lead = -1.0;
        if (best != nil) {
            span[@"title"] = best[@"title"];
            titled++;
        }
        [spans addObject:span];
        previous = best;
    }
    return titled < 2 ? nil : spans;
}

// YouTube keys its marker lists by an encoded entity key that has the list's
// name in it: AUTO_CHAPTERS, or DESCRIPTION_CHAPTERS for the creator's own.
static BOOL YTKACEChapterKeyIsAutomatic(id key) {
    if (![key isKindOfClass:NSString.class]) return NO;
    if ([key containsString:@"AUTO_CHAPTERS"]) return YES;
    NSString *encoded = [key stringByRemovingPercentEncoding] ?: key;
    encoded = [encoded stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
    encoded = [encoded stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    encoded = [encoded stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"="]];
    while (encoded.length % 4 != 0) encoded = [encoded stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
    NSData *name = [@"AUTO_CHAPTERS" dataUsingEncoding:NSUTF8StringEncoding];
    return data != nil && [data rangeOfData:name options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

static BOOL YTKACEHasCreatorChapters(NSDictionary *markers) {
    if (![markers isKindOfClass:NSDictionary.class]) return NO;
    for (id key in markers) {
        NSArray *chapters = YTKACEChapterGet(markers[key], @"chapters");
        if ([chapters isKindOfClass:NSArray.class] && chapters.count != 0 && !YTKACEChapterKeyIsAutomatic(key)) {
            return YES;
        }
    }
    return NO;
}

// Marks a chapter list as ours, and tells which player it belongs to.
@interface YTKACEChapterSource : NSObject
@property(nonatomic, weak) id controller;
@end
@implementation YTKACEChapterSource
@end

@interface YTKACEChapterState : NSObject
@property(nonatomic, copy) NSString *videoID;
@property(nonatomic) BOOL requested;
@property(nonatomic, copy) NSArray<NSDictionary *> *items;
@property(nonatomic) double total;
@property(nonatomic, copy) NSArray *list;
@property(nonatomic, strong) NSDictionary *markers;
@property(nonatomic) BOOL creatorChapters;
@property(nonatomic, strong) NSArray *shown;
@end
@implementation YTKACEChapterState
@end

static const void *YTKACEChapterStateAssociation = &YTKACEChapterStateAssociation;
static const void *YTKACEChapterSourceAssociation = &YTKACEChapterSourceAssociation;
static const void *YTKACEChapterBarAssociation = &YTKACEChapterBarAssociation;
static const void *YTKACEChapterTapAssociation = &YTKACEChapterTapAssociation;
static NSHashTable *YTKACEMarkersControllers;

static YTKACEChapterSource *YTKACEChapterSourceOf(id list) {
    return list == nil ? nil : objc_getAssociatedObject(list, YTKACEChapterSourceAssociation);
}

static NSArray *YTKACEBuildChapters(id controller, NSArray<NSDictionary *> *spans) {
    Class infoClass = NSClassFromString(@"YTPlayerBarChapterInfo");
    SEL init = NSSelectorFromString(@"initWithStartTime:endTime:index:title:onActiveCommand:isGhostChapter:");
    if (spans.count == 0 || ![infoClass instancesRespondToSelector:init]) return nil;
    NSMutableArray *chapters = [NSMutableArray array];
    for (NSDictionary *span in spans) {
        // YouTube uses the index as the position in the list, and "ghost"
        // chapters for the untitled part before a first late chapter.
        id info = ((id (*)(id, SEL, double, double, NSInteger, id, id, BOOL))objc_msgSend)(
            [infoClass alloc], init, [span[@"start"] doubleValue], [span[@"end"] doubleValue],
            (NSInteger)chapters.count, span[@"title"], nil, span[@"title"] == nil);
        if (info == nil) return nil;
        [chapters addObject:info];
    }
    NSArray *list = [chapters copy];
    YTKACEChapterSource *source = [YTKACEChapterSource new];
    source.controller = controller;
    objc_setAssociatedObject(list, YTKACEChapterSourceAssociation, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return list;
}

// Our chapters for what `controller` is playing, or nil to keep YouTube's.
// YouTube asks on every time update and compares chapters by identity, so the
// list is built once per video length.
static NSArray *YTKACEChaptersInstead(id controller, NSArray *original) {
    YTKACEChapterState *state = objc_getAssociatedObject(controller, YTKACEChapterStateAssociation);
    if (state.items.count == 0 || !YTKACEChaptersEnabled()) return nil;
    if (![state.videoID isEqual:YTKACEChapterGet(controller, @"currentContentVideoID")]) return nil;

    NSDictionary *markers = YTKACEChapterGet(controller, @"markers");
    if (markers != state.markers) {
        state.markers = markers;
        state.creatorChapters = YTKACEHasCreatorChapters(markers);
    }
    if (state.creatorChapters) return nil;
    if (original.count == 0) {
        // Another kind of marker, like Key Concepts, has the bar for now.
        NSArray *stamps = YTKACEChapterGet(YTKACEChapterGet(controller, @"currentVisibleMarkers"), @"timestampMarkers");
        if ([stamps isKindOfClass:NSArray.class] && stamps.count != 0) return nil;
    }

    const double total = YTKACEChapterDoubleIvar(controller, "_totalTime");
    if (total != state.total) {
        state.total = total;
        state.list = YTKACEBuildChapters(controller, YTKACEChapterSpans(state.items, total));
    }
    return state.list;
}

static id YTKACEVisibleChapters(id receiver, SEL selector) {
    NSArray *original = OriginalVisibleChapters == NULL
        ? nil : ((id (*)(id, SEL))OriginalVisibleChapters)(receiver, selector);
    return YTKACEChaptersInstead(receiver, original) ?: original;
}

// Has YouTube read the list again when what it should show has changed.
static void YTKACERefreshChapters(id controller) {
    YTKACEChapterState *state = objc_getAssociatedObject(controller, YTKACEChapterStateAssociation);
    if (state == nil) return;
    NSArray *list = YTKACEChapterGet(controller, @"currentVisibleChaptersList");
    NSArray *ours = YTKACEChapterSourceOf(list) == nil ? nil : list;
    if (ours != nil) {
        // Without markers of its own YouTube doesn't follow the playback time.
        SEL monitoring = NSSelectorFromString(@"monitoring");
        if ([controller respondsToSelector:monitoring] &&
            !((BOOL (*)(id, SEL))objc_msgSend)(controller, monitoring)) {
            YTKACEChapterCall(controller, @"startMonitoringActiveMarkers");
        }
    }
    if (ours == state.shown) return;
    state.shown = ours;
    YTKACEDebugLog(@"sponsor", @"chapters %@ count=%lu", state.videoID, (unsigned long)ours.count);
    YTKACEChapterCall(controller, @"notifyChaptersDidChange");
    SEL update = NSSelectorFromString(@"updateActiveChapterForTime:");
    if ([controller respondsToSelector:update]) {
        ((void (*)(id, SEL, double))objc_msgSend)(
            controller, update, YTKACEChapterDoubleIvar(controller, "_currentMediaTime"));
    }
    YTKACEChapterCall(controller, @"maybeNotifyTapCommandDidChange");
}

static void YTKACELoadChapters(id controller) {
    if (!YTKACEChaptersEnabled()) return;
    NSString *videoID = YTKACEChapterGet(controller, @"currentContentVideoID");
    if (![videoID isKindOfClass:NSString.class] || videoID.length == 0) return;
    YTKACEChapterState *state = objc_getAssociatedObject(controller, YTKACEChapterStateAssociation);
    if (![state.videoID isEqualToString:videoID]) {
        state = [YTKACEChapterState new];
        state.videoID = videoID;
        objc_setAssociatedObject(controller, YTKACEChapterStateAssociation, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (state.requested) {
        YTKACERefreshChapters(controller);
        return;
    }
    state.requested = YES;
    __weak id weakController = controller;
    [YTKACESponsorClient.sharedClient chaptersForVideoID:videoID
                                              completion:^(NSArray<NSDictionary *> *chapters) {
        id strongController = weakController;
        if (strongController == nil ||
            objc_getAssociatedObject(strongController, YTKACEChapterStateAssociation) != state) return;
        if (chapters == nil) {
            state.requested = NO;
            return;
        }
        state.items = chapters;
        YTKACERefreshChapters(strongController);
    }];
}

static void YTKACEParseMarkers(id receiver, SEL selector, id renderer, id playbackID) {
    if (OriginalParseMarkers != NULL) {
        ((void (*)(id, SEL, id, id))OriginalParseMarkers)(receiver, selector, renderer, playbackID);
    }
    [YTKACEMarkersControllers addObject:receiver];
    YTKACELoadChapters(receiver);
}

static void YTKACEMarkersTotalTime(id receiver, SEL selector, double total) {
    if (OriginalMarkersTotalTime != NULL) {
        ((void (*)(id, SEL, double))OriginalMarkersTotalTime)(receiver, selector, total);
    }
    YTKACELoadChapters(receiver);
}

#pragma mark - Chapter title

// Tapping the title opens YouTube's own list, which still has its chapters and
// doesn't exist for videos without any. Ours open in a sheet instead.
static void YTKACEBarApplyTitleTap(id bar, SEL selector) {
    const BOOL ours = [objc_getAssociatedObject(bar, YTKACEChapterBarAssociation) boolValue];
    const BOOL wanted = [objc_getAssociatedObject(bar, YTKACEChapterTapAssociation) boolValue];
    if (OriginalBarTitleTapEnabled != NULL) {
        ((void (*)(id, SEL, BOOL))OriginalBarTitleTapEnabled)(bar, selector, ours || wanted);
    }
}

static void YTKACEBarTitleTapEnabled(id receiver, SEL selector, BOOL enabled) {
    objc_setAssociatedObject(receiver, YTKACEChapterTapAssociation, @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEBarApplyTitleTap(receiver, selector);
}

static void YTKACEBarSetChapters(id receiver, SEL selector, NSArray *chapters) {
    if (OriginalBarSetChapters != NULL) {
        ((void (*)(id, SEL, id))OriginalBarSetChapters)(receiver, selector, chapters);
    }
    const BOOL ours = YTKACEChapterSourceOf(chapters) != nil;
    if (ours == [objc_getAssociatedObject(receiver, YTKACEChapterBarAssociation) boolValue]) return;
    objc_setAssociatedObject(receiver, YTKACEChapterBarAssociation, @(ours), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    YTKACEBarApplyTitleTap(receiver, NSSelectorFromString(@"setTimeTitleTapEnabled:"));
}

static NSString *YTKACEChapterTime(double seconds) {
    const long whole = (long)MAX(0.0, floor(seconds));
    return whole >= 3600
        ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", whole / 3600, whole / 60 % 60, whole % 60]
        : [NSString stringWithFormat:@"%ld:%02ld", whole / 60, whole % 60];
}

static void YTKACETitleTapped(id receiver, SEL selector) {
    NSArray *chapters = YTKACEChapterGet(receiver, @"chapters");
    YTKACEChapterSource *source = YTKACEChapterSourceOf(chapters);
    if (source == nil) {
        if (OriginalTitleTapped != NULL) ((void (*)(id, SEL))OriginalTitleTapped)(receiver, selector);
        return;
    }
    __weak id player = YTKACEChapterGet(source.controller, @"playbackController");
    const double now = YTKACEChapterDoubleIvar(source.controller, "_currentMediaTime");
    NSMutableArray<NSDictionary *> *actions = [NSMutableArray array];
    for (id chapter in chapters) {
        NSString *title = YTKACEChapterGet(chapter, @"title");
        if (title.length == 0) continue;
        const double start = YTKACEChapterDouble(chapter, @"startTime");
        const double end = YTKACEChapterDouble(chapter, @"endTime");
        dispatch_block_t handler = ^{
            id strongPlayer = player;
            SEL seek = NSSelectorFromString(@"seekToTime:");
            if ([strongPlayer respondsToSelector:seek]) {
                ((void (*)(id, SEL, double))objc_msgSend)(strongPlayer, seek, start);
            } else {
                YTKACESponsorSeekActive(start);
            }
        };
        [actions addObject:@{@"title": title, @"subtitle": YTKACEChapterTime(start),
                             @"selected": @(now + 0.5 >= start && now + 0.5 < end), @"handler": handler}];
    }
    id bar = YTKACEChapterGet(receiver, @"playerBar");
    YTKACEPresentNativeSheet(YTKACELocalized(@"Chapters"), nil,
                             [bar isKindOfClass:UIView.class] ? bar : nil, actions);
}

void YTKACEInstallSponsorChapters(void) {
    YTKACEMarkersControllers = [NSHashTable weakObjectsHashTable];
    NSString *markers = @"YTMacroMarkersControllerImpl";
    YTKACEInstallInstanceHook(markers, @"currentVisibleChaptersList",
                              (IMP)YTKACEVisibleChapters, &OriginalVisibleChapters);
    YTKACEInstallInstanceHook(markers, @"parseMarkers:contentCPN:",
                              (IMP)YTKACEParseMarkers, &OriginalParseMarkers);
    YTKACEInstallInstanceHook(markers, @"setTotalTime:",
                              (IMP)YTKACEMarkersTotalTime, &OriginalMarkersTotalTime);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView", @"setTimeTitleTapEnabled:",
                              (IMP)YTKACEBarTitleTapEnabled, &OriginalBarTitleTapEnabled);
    YTKACEInstallInstanceHook(@"YTInlinePlayerBarContainerView", @"setChapters:",
                              (IMP)YTKACEBarSetChapters, &OriginalBarSetChapters);
    YTKACEInstallInstanceHook(@"YTPlayerBarController", @"didTapCurrentTimeTitle",
                              (IMP)YTKACETitleTapped, &OriginalTitleTapped);
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification
                                                    object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(NSNotification *note) {
        NSString *key = note.userInfo[@"key"];
        if (key != nil && ![@[YTKACEChaptersKey, YTKACESponsorBlockKey, YTKACEMasterEnabledKey] containsObject:key]) {
            return;
        }
        for (id controller in YTKACEMarkersControllers.allObjects) {
            YTKACELoadChapters(controller);
            YTKACERefreshChapters(controller);
        }
    }];
}
