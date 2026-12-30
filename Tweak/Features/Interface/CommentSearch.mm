#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"
#import "../Downloads/DownloadLog.h"
#import "../../UI/Notice.h"
#import "CommentSearchText.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString * const YTKACECommentSearchKey = @"YTKACE.Preference.Comments.Search";

// A search hides most rows, so keep loading until the list has something to scroll,
// but don't walk through every comment of a huge video.
static const NSUInteger YTKACECommentSearchEnough = 10;
static const NSInteger YTKACECommentSearchMaxPages = 15;

@interface YTKACECommentSearch : NSObject
@property (nonatomic, copy) NSString *query;
@property (nonatomic, copy) NSArray<NSString *> *terms;
@property (nonatomic) NSInteger pagesLeft;
@property (nonatomic) NSInteger waits;
@property (nonatomic) BOOL checking;
@property (nonatomic) BOOL saidNoneFound;
@end

@implementation YTKACECommentSearch
@end

static id YTKACESearchGet(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return object != nil && [object respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static BOOL YTKACESearchFlag(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    return object != nil && [object respondsToSelector:selector] &&
        ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

#pragma mark - Comment text

static NSCache<NSString *, NSString *> *YTKACECommentTexts(void) {
    static NSCache *texts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        texts = [NSCache new];
        texts.countLimit = 5000;
    });
    return texts;
}

void YTKACECommentSearchReadResponse(NSData *data) {
    if (data.length == 0 || !YTKACEFeatureEnabled(YTKACECommentSearchKey)) return;
    __block NSUInteger count = 0;
    YTKACECommentsInResponse(data, ^(NSString *commentID, NSString *text) {
        // Replies follow the comment above them, so their text isn't needed.
        if ([commentID containsString:@"."]) return;
        [YTKACECommentTexts() setObject:YTKACECommentFold(text) forKey:commentID];
        count++;
    });
    if (count != 0) YTKACEDebugLog(@"commentsearch", @"read %lu comments", (unsigned long)count);
}

#pragma mark - Filtering

// The search lives on the list it filters, so another video's comments start without one.
static const void *YTKACECommentSearchStateKey = &YTKACECommentSearchStateKey;
static NSHashTable *YTKACECommentFeeds;
static NSHashTable<UIView *> *YTKACECommentHeaders;

static YTKACECommentSearch *YTKACESearchOf(id feed) {
    return feed != nil ? objc_getAssociatedObject(feed, YTKACECommentSearchStateKey) : nil;
}

static NSString *YTKACERowCommentID(id entry) {
    id element = [entry respondsToSelector:@selector(elementRenderer)] ? YTKACESearchGet(entry, @"elementRenderer") : entry;
    NSString *target = YTKACESearchGet(YTKACESearchGet(element, @"compatibilityOptions"), @"targetId");
    return [target isKindOfClass:NSString.class] ? YTKACECommentRootID(target) : nil;
}

static void YTKACENoteFeed(id feed) {
    if ([YTKACECommentFeeds containsObject:feed]) return;
    [YTKACECommentFeeds addObject:feed];
    // The header may still show the last video's search.
    for (UIView *header in YTKACECommentHeaders.allObjects) [header setNeedsLayout];
}

static void YTKACEKeepLoading(id feed);

static IMP OriginalFilterEntries;

static id YTKACEFilterEntries(id receiver, SEL selector, id entries) {
    id kept = ((id (*)(id, SEL, id))OriginalFilterEntries)(receiver, selector, entries);
    if (!YTKACEFeatureEnabled(YTKACECommentSearchKey)) return kept;
    if (NSThread.isMainThread) YTKACENoteFeed(receiver);
    else dispatch_async(dispatch_get_main_queue(), ^{ YTKACENoteFeed(receiver); });
    YTKACECommentSearch *search = YTKACESearchOf(receiver);
    if (search == nil || ![kept isKindOfClass:NSArray.class]) return kept;
    NSMutableArray *matching = [NSMutableArray array];
    for (id entry in (NSArray *)kept) {
        NSString *commentID = YTKACERowCommentID(entry);
        NSString *text = commentID != nil ? [YTKACECommentTexts() objectForKey:commentID] : nil;
        // Rows that aren't comments stay, and so do comments whose text was never seen.
        if (text == nil || YTKACECommentTextMatches(text, search.terms)) [matching addObject:entry];
    }
    YTKACEDebugLog(@"commentsearch", @"kept %lu of %lu rows", (unsigned long)matching.count,
                   (unsigned long)((NSArray *)kept).count);
    if (NSThread.isMainThread) YTKACEKeepLoading(receiver);
    else dispatch_async(dispatch_get_main_queue(), ^{ YTKACEKeepLoading(receiver); });
    return matching;
}

static NSUInteger YTKACEMatchCount(id feed, YTKACECommentSearch *search) {
    NSArray *entries = YTKACESearchGet(YTKACESearchGet(feed, @"model"), @"entries");
    if (![entries isKindOfClass:NSArray.class]) return 0;
    NSMutableSet *found = [NSMutableSet set];
    for (id entry in entries) {
        NSString *commentID = YTKACERowCommentID(entry);
        NSString *text = commentID != nil ? [YTKACECommentTexts() objectForKey:commentID] : nil;
        if (text != nil && YTKACECommentTextMatches(text, search.terms)) [found addObject:commentID];
    }
    return found.count;
}

static UIView *YTKACEFeedView(id feed) {
    Ivar ivar = class_getInstanceVariable([feed class], "_sectionController");
    id section = ivar != NULL ? object_getIvar(feed, ivar) : nil;
    id list = YTKACESearchGet(section, @"sectionControllerDelegate");
    return [list isKindOfClass:UIViewController.class] ? ((UIViewController *)list).viewIfLoaded : nil;
}

static void YTKACEKeepLoading(id feed) {
    YTKACECommentSearch *search = YTKACESearchOf(feed);
    if (search == nil || search.checking) return;
    search.checking = YES;
    __weak id weakFeed = feed;
    // Lets YouTube put this page in the list first.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id current = weakFeed;
        search.checking = NO;
        if (current == nil || YTKACESearchOf(current) != search) return;
        UIView *view = YTKACEFeedView(current);
        // Comments were closed: stop asking for more.
        if (view.window == nil) return;
        if (YTKACESearchFlag(YTKACESearchGet(current, @"dataSource"), @"requestInProgress")) {
            if (search.waits-- > 0) YTKACEKeepLoading(current);
            return;
        }
        const NSUInteger matches = YTKACEMatchCount(current, search);
        if (matches >= YTKACECommentSearchEnough) return;
        SEL more = NSSelectorFromString(@"loadMoreWithContinuationType:completionBlock:");
        if (search.pagesLeft > 0 && YTKACESearchFlag(current, @"canLoadMore") && [current respondsToSelector:more]) {
            search.pagesLeft--;
            search.waits = 40;
            ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(current, more, 1, nil);
            YTKACEKeepLoading(current);
        } else if (matches == 0 && !search.saidNoneFound) {
            search.saidNoneFound = YES;
            YTKACEShowNotice(YTKACELocalized(@"No matching comments found"));
        }
    });
}

#pragma mark - Search button

static UIView *YTKACEPanelOf(UIView *header) {
    for (UIView *view = header.superview; view != nil; view = view.superview) {
        if ([NSStringFromClass(view.class) isEqualToString:@"YTEngagementPanelView"]) return view;
    }
    return header.superview;
}

static id YTKACEFeedFor(UIView *header) {
    UIView *panel = YTKACEPanelOf(header);
    if (panel == nil) return nil;
    for (id feed in YTKACECommentFeeds.allObjects) {
        if ([YTKACEFeedView(feed) isDescendantOfView:panel]) return feed;
    }
    return nil;
}

static BOOL YTKACEIsCommentsHeader(UIView *header) {
    id identifier = YTKACESearchGet(header, @"engagementPanelIdentifier")
        ?: YTKACESearchGet(YTKACEPanelOf(header), @"panelIdentifier");
    for (NSString *name in @[@"identifierString", @"tag"]) {
        // UIView has a numeric tag; YouTube's identifier has a text one.
        if ([identifier isKindOfClass:UIView.class]) return NO;
        NSString *value = [identifier isKindOfClass:NSString.class] ? identifier : YTKACESearchGet(identifier, name);
        if (![value isKindOfClass:NSString.class]) continue;
        for (NSString *prefix in @[@"comment-item-section", @"engagement-panel-comments-section",
                                   @"shorts-comments-panel", @"post-comments"]) {
            if ([value hasPrefix:prefix]) return YES;
        }
    }
    return NO;
}

static void YTKACEApplySearch(UIView *header, NSString *query) {
    id feed = YTKACEFeedFor(header);
    NSArray *terms = YTKACECommentTerms(query ?: @"");
    YTKACECommentSearch *previous = YTKACESearchOf(feed);
    if (terms.count == 0 && previous == nil) return;
    SEL reload = NSSelectorFromString(@"reloadData");
    if (![feed respondsToSelector:reload] || !YTKACESearchFlag(YTKACESearchGet(feed, @"dataSource"), @"canRefresh")) {
        YTKACEShowNotice(YTKACELocalized(@"Couldn't search. Close and reopen the comments."));
        return;
    }
    YTKACECommentSearch *search = nil;
    if (terms.count != 0) {
        search = [YTKACECommentSearch new];
        search.query = query;
        search.terms = terms;
        search.pagesLeft = YTKACECommentSearchMaxPages;
        search.waits = 40;
    }
    objc_setAssociatedObject(feed, YTKACECommentSearchStateKey, search, OBJC_ASSOCIATION_RETAIN);
    // Hidden rows are gone from YouTube's list, so it has to load the comments again.
    ((void (*)(id, SEL))objc_msgSend)(feed, reload);
    [header setNeedsLayout];
}

@interface YTKACECommentSearchButton : UIButton
@end

@implementation YTKACECommentSearchButton

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.accessibilityLabel = YTKACELocalized(@"Search Comments");
        [self addTarget:self action:@selector(ask) forControlEvents:UIControlEventTouchUpInside];
    }
    return self;
}

- (void)ask {
    UIView *header = self.superview;
    UIViewController *controller = self.window.rootViewController;
    if (header == nil || controller == nil) return;
    while (controller.presentedViewController != nil) controller = controller.presentedViewController;
    NSString *query = YTKACESearchOf(YTKACEFeedFor(header)).query;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:YTKACELocalized(@"Search Comments")
        message:YTKACELocalized(@"Use quotes to find an exact phrase.") preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = query;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.returnKeyType = UIReturnKeySearch;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.smartQuotesType = UITextSmartQuotesTypeNo;
    }];
    __weak UIAlertController *weakAlert = alert;
    __weak UIView *weakHeader = header;
    [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Cancel")
                                              style:UIAlertActionStyleCancel handler:nil]];
    if (query != nil) {
        [alert addAction:[UIAlertAction actionWithTitle:YTKACELocalized(@"Clear") style:UIAlertActionStyleDestructive
                                                handler:^(__unused UIAlertAction *action) {
            if (weakHeader != nil) YTKACEApplySearch(weakHeader, nil);
        }]];
    }
    UIAlertAction *go = [UIAlertAction actionWithTitle:YTKACELocalized(@"Search") style:UIAlertActionStyleDefault
                                               handler:^(__unused UIAlertAction *action) {
        if (weakHeader != nil) YTKACEApplySearch(weakHeader, weakAlert.textFields.firstObject.text);
    }];
    [alert addAction:go];
    alert.preferredAction = go;
    [controller presentViewController:alert animated:YES completion:nil];
}

@end

static const void *YTKACECommentSearchButtonKey = &YTKACECommentSearchButtonKey;

void YTKACELayoutCommentSearchButton(UIView *header) {
    YTKACECommentSearchButton *button = objc_getAssociatedObject(header, YTKACECommentSearchButtonKey);
    if (!YTKACEFeatureEnabled(YTKACECommentSearchKey) || !YTKACEIsCommentsHeader(header)) {
        button.hidden = YES;
        return;
    }
    if (button == nil) {
        button = [[YTKACECommentSearchButton alloc] initWithFrame:CGRectMake(0.0, 0.0, 40.0, 40.0)];
        objc_setAssociatedObject(header, YTKACECommentSearchButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [header addSubview:button];
        [YTKACECommentHeaders addObject:header];
    }
    const BOOL active = YTKACESearchOf(YTKACEFeedFor(header)) != nil;
    UIImageSymbolConfiguration *size = [UIImageSymbolConfiguration configurationWithPointSize:active ? 22.0 : 18.0
                                                                                       weight:UIImageSymbolWeightRegular];
    [button setImage:[UIImage systemImageNamed:active ? @"magnifyingglass.circle.fill" : @"magnifyingglass"
                             withConfiguration:size] forState:UIControlStateNormal];
    UILabel *title = YTKACESearchGet(header, @"titleLabel");
    const BOOL hasTitle = [title isKindOfClass:UILabel.class];
    button.tintColor = (hasTitle ? title.textColor : nil) ?: UIColor.labelColor;
    // Goes before the buttons YouTube puts at the end of the header, wherever they ended up.
    const BOOL rtl = header.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    const CGFloat width = CGRectGetWidth(header.bounds);
    CGFloat edge = rtl ? 8.0 : width - 8.0;
    CGFloat middle = hasTitle ? CGRectGetMidY([title convertRect:title.bounds toView:header]) : 24.0;
    for (NSString *name in @[@"closeButton", @"informationButton", @"sortFilterMenuButton", @"overflowMenuButton",
                             @"actionButton", @"actionButton2", @"actionButton3", @"elementActionButton"]) {
        UIView *other = YTKACESearchGet(header, name);
        if (![other isKindOfClass:UIView.class] || other.hidden || other.alpha < 0.01 ||
            ![other isDescendantOfView:header]) continue;
        const CGRect frame = [other convertRect:other.bounds toView:header];
        if (CGRectIsEmpty(frame) || (CGRectGetMidX(frame) > width / 2.0) == rtl) continue;
        edge = rtl ? MAX(edge, CGRectGetMaxX(frame)) : MIN(edge, CGRectGetMinX(frame));
        if ([name isEqualToString:@"closeButton"]) middle = CGRectGetMidY(frame);
    }
    button.hidden = NO;
    button.center = CGPointMake(rtl ? edge + 20.0 : edge - 20.0, middle);
    // Only when needed: reordering asks for another layout.
    if (header.subviews.lastObject != button) [header bringSubviewToFront:button];
}

void YTKACEInstallCommentSearchHooks(void) {
    YTKACECommentFeeds = [NSHashTable weakObjectsHashTable];
    YTKACECommentHeaders = [NSHashTable weakObjectsHashTable];
    YTKACEInstallInstanceHook(@"YTCommentSectionFeedController", @"filterEntries:",
                              (IMP)YTKACEFilterEntries, &OriginalFilterEntries);
    [NSNotificationCenter.defaultCenter addObserverForName:YTKACEPreferencesDidChangeNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        if (![note.userInfo[@"key"] isEqual:YTKACECommentSearchKey]) return;
        for (UIView *header in YTKACECommentHeaders.allObjects) [header setNeedsLayout];
    }];
}
