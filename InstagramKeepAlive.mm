//
//  InstagramKeepAlive.mm
//  InstagramKeepAlive
//
//  Keeps Instagram where you left it when you come back from the background.
//
//  How Instagram 445.0.0 reacts to a warm start (verified in the binary):
//   1. FBSharedFramework's IGGlobalWarmStartAnnouncer observes UIApplicationWillEnterForegroundNotification,
//      computes "seconds since background" and sends -applicationWillWarmStartWithTimeIntervalSinceBackgrounded:
//      to ~20 listeners (feed, reels, explore, DMs, ...). Each compares that interval to server thresholds
//      to decide whether to refresh / scroll to top.            -> we clamp the interval to 1s per listener.
//   2. IGAppStartCriticalPathHandlerPlugin (entered from -[IGAppDelegate applicationWillEnterForeground:])
//      asks IGAppResetViewManager whether to "reset to feed" (Swift, direct calls, not hookable), which then
//      switches tabs via -[IGTabBarController setSelectedTabBarSurface:animated:] and sends
//      -ig_resetAnimated:completion: (pop to root / dismiss).   -> we block those two during resume.
//  Going to background is untouched, so video pauses and iOS suspends the app as usual (no heat).
//

#import "InstagramKeepAlive.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <atomic>
#import <string>

#define KEEP_ALIVE_LOG(fmt, ...) NSLog(@"[InstagramKeepAlive] " fmt, ##__VA_ARGS__)

// Interval reported to warm-start listeners. Must be > 0: some listeners treat 0 as "unknown" and fall back
// to a default (e.g. IGSundialRootTabViewController: fcmp d8,#0.0 ; fcsel).
static const double kSpoofedSecondsSinceBackground = 1.0;

// Window after returning during which automated tab resets / view resets / scroll-to-top are blocked
static const NSTimeInterval kResumeWindow = 3.0;

// shortcut: on-screen diagnostics are always on; set false once the hooks are confirmed on device
static const bool kShowDiagnostics = true;

// State flags & timestamps
static std::atomic<bool> s_isActive{false};
static std::atomic<bool> s_hasEnteredBackground{false};
static std::atomic<bool> s_isAppBackgrounded{false};
static std::atomic<bool> s_isRestoringFromWarmStart{false};
static std::atomic<NSTimeInterval> s_backgroundTimestamp{0.0};

// Telemetry counters
static std::atomic<NSUInteger> s_suppressedPurgeCount{0};
static std::atomic<NSUInteger> s_suppressedRefreshCount{0};
static std::atomic<NSUInteger> s_suppressedScrollCount{0};
static std::atomic<NSUInteger> s_spoofedTimerCount{0};
static std::atomic<NSUInteger> s_blockedTabResetCount{0};
static std::atomic<NSUInteger> s_blockedViewResetCount{0};
static std::atomic<NSUInteger> s_installedHookCount{0};

// Main-queue only
static unsigned s_resumeGeneration = 0;
static bool s_reportedLaunch = false;

#pragma mark - Public Telemetry & Status API

BOOL InstagramKeepAlive_IsActive(void) {
    return s_isActive.load();
}

BOOL InstagramKeepAlive_IsBackgrounded(void) {
    return s_isAppBackgrounded.load();
}

BOOL InstagramKeepAlive_HasEnteredBackground(void) {
    return s_hasEnteredBackground.load();
}

BOOL InstagramKeepAlive_IsRestoringFromWarmStart(void) {
    return s_isRestoringFromWarmStart.load();
}

NSUInteger InstagramKeepAlive_SuppressedPurgeCount(void) {
    return s_suppressedPurgeCount.load();
}

NSUInteger InstagramKeepAlive_SuppressedRefreshCount(void) {
    return s_suppressedRefreshCount.load();
}

NSUInteger InstagramKeepAlive_SuppressedScrollCount(void) {
    return s_suppressedScrollCount.load();
}

NSUInteger InstagramKeepAlive_SpoofedTimerCount(void) {
    return s_spoofedTimerCount.load();
}

#pragma mark - Hooking Helpers

// Compact return + argument type codes, e.g. "d" for -(double)x, "vB" for -(void)x:(BOOL)y.
static std::string ShortSig(Method m) {
    char t[16];
    method_getReturnType(m, t, sizeof t);
    std::string sig(1, t[0]);
    for (unsigned i = 2; i < method_getNumberOfArguments(m); i++) {
        method_getArgumentType(m, i, t, sizeof t);
        sig += t[0];
    }
    return sig;
}

// The method to hook, or NULL if cls lacks sel or its types differ from the hook's
// (a mismatched hook would read and return values in the wrong registers).
static Method HookableMethod(Class cls, SEL sel, const char *sig) {
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (m && ShortSig(m) != sig) {
        KEEP_ALIVE_LOG("Skipped -[%s %s]: encoding %s does not match hook (%s)",
                       class_getName(cls), sel_getName(sel), method_getTypeEncoding(m), sig);
        return NULL;
    }
    return m;
}

// Replaces sel on cls itself (adding it when inherited). Each hook block captures the IMP it replaced,
// so subclass/superclass hooks and [super ...] calls chain correctly instead of recursing.
static void Install(Class cls, Method m, id block) {
    class_replaceMethod(cls, method_getName(m), imp_implementationWithBlock(block), method_getTypeEncoding(m));
    s_installedHookCount.fetch_add(1);
}

#pragma mark - Resume Window

// Opened when Instagram starts handling a return from background; closes kResumeWindow later.
static void OpenResumeWindow(void) {
    if (!s_hasEnteredBackground.load()) return;  // cold start: leave untouched
    s_isRestoringFromWarmStart.store(true);
    unsigned generation = ++s_resumeGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kResumeWindow * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (generation != s_resumeGeneration || s_isAppBackgrounded.load()) return;
        s_isRestoringFromWarmStart.store(false);
        KEEP_ALIVE_LOG("Resume window closed.");
    });
}

#pragma mark - Diagnostics

static UIWindow *KeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return nil;
}

static void ShowDiagnostic(NSString *text) {
    KEEP_ALIVE_LOG("%@", text);
    UIWindow *window = KeyWindow();
    if (!kShowDiagnostics || !window) return;
    UILabel *label = [UILabel new];
    label.text = text;
    label.numberOfLines = 0;
    label.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    label.textColor = UIColor.whiteColor;
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
    label.textAlignment = NSTextAlignmentCenter;
    label.layer.cornerRadius = 8;
    label.layer.masksToBounds = YES;
    CGFloat width = window.bounds.size.width - 32;
    CGSize size = [label sizeThatFits:CGSizeMake(width - 16, CGFLOAT_MAX)];
    label.frame = CGRectMake(16, window.safeAreaInsets.top + 8, width, size.height + 16);
    [window addSubview:label];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [label removeFromSuperview];
    });
}

#pragma mark - Hook Implementations

// 1. Warm-start listeners: report a 1s absence so no "been away long" threshold fires.
static void HookWarmStartListener(Class cls) {
    SEL sel = @selector(applicationWillWarmStartWithTimeIntervalSinceBackgrounded:);
    Method m = HookableMethod(cls, sel, "vd");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^(id obj, double interval) {
        if (interval > kSpoofedSecondsSinceBackground) {
            s_spoofedTimerCount.fetch_add(1);
            KEEP_ALIVE_LOG("Warm start -[%s]: %.0fs since background -> %.0fs",
                           class_getName(object_getClass(obj)), interval, kSpoofedSecondsSinceBackground);
            interval = kSpoofedSecondsSinceBackground;
        }
        ((void (*)(id, SEL, double))orig)(obj, sel, interval);
    });
}

// 2. Automatic tab switch to the default (Home) tab while resuming. User taps (isTabBarAction) pass,
// and so do switches to any other tab (e.g. a notification deep link).
static void HookTabSurfaceSwitch(Class cls) {
    SEL sel = @selector(_setSelectedTabBarSurface:isTabBarAction:animated:navigationAction:skipMainFeedFetch:animateIndicator:);
    Method m = HookableMethod(cls, sel, "v@BBQBB");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    SEL currentSel = @selector(selectedTabBarSurface);
    SEL defaultSel = NSSelectorFromString(@"_resolvedDefaultSurfaceIntentInTabSet");
    Install(cls, m, ^(id tbc, id surface, BOOL isTabBarAction, BOOL animated, NSUInteger action, BOOL skipFetch, BOOL animateIndicator) {
        if (!isTabBarAction && s_isRestoringFromWarmStart.load()
            && [tbc respondsToSelector:currentSel] && [tbc respondsToSelector:defaultSel]) {
            id current = ((id (*)(id, SEL))objc_msgSend)(tbc, currentSel);
            id home = ((id (*)(id, SEL))objc_msgSend)(tbc, defaultSel);
            if (current && ![current isEqual:surface] && [surface isEqual:home]) {
                NSUInteger count = s_blockedTabResetCount.fetch_add(1) + 1;
                KEEP_ALIVE_LOG("Blocked automatic reset to home tab while resuming (Count: %lu)", (unsigned long)count);
                return;
            }
        }
        ((void (*)(id, SEL, id, BOOL, BOOL, NSUInteger, BOOL, BOOL))orig)(tbc, sel, surface, isTabBarAction, animated,
                                                                         action, skipFetch, animateIndicator);
    });
}

// 3. -ig_resetAnimated:completion: (pop to root / dismiss / scroll to top) sent by the reset-to-feed engine.
// Completion is a no-argument block (it is handed to UIKit's dismissViewControllerAnimated:completion:).
static void HookViewReset(Class cls) {
    SEL sel = @selector(ig_resetAnimated:completion:);
    Method m = HookableMethod(cls, sel, "vB@");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^(id obj, BOOL animated, void (^completion)(void)) {
        if (!s_isRestoringFromWarmStart.load()) {
            ((void (*)(id, SEL, BOOL, id))orig)(obj, sel, animated, completion);
            return;
        }
        NSUInteger count = s_blockedViewResetCount.fetch_add(1) + 1;
        KEEP_ALIVE_LOG("Blocked -[%s ig_resetAnimated:] while resuming (Count: %lu)",
                       class_getName(object_getClass(obj)), (unsigned long)count);
        if (completion) completion();
    });
}

// 4. Main feed hot-start refresh flag: original on cold start, NO on warm start
static void HookShouldRefreshFeedOnHotStart(Class cls) {
    SEL sel = @selector(shouldRefreshFeedOnHotStart);
    Method m = HookableMethod(cls, sel, "B");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^BOOL(id obj) {
        if (!s_hasEnteredBackground.load()) return ((BOOL (*)(id, SEL))orig)(obj, sel);
        s_suppressedRefreshCount.fetch_add(1);
        return NO;
    });
}

// 5. scrollToTopAnimated: blocked only while resuming; user taps outside the window pass through
static void HookScrollToTop(Class cls) {
    SEL sel = @selector(scrollToTopAnimated:);
    Method m = HookableMethod(cls, sel, "vB");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^(id obj, BOOL animated) {
        if (!s_isRestoringFromWarmStart.load()) {
            ((void (*)(id, SEL, BOOL))orig)(obj, sel, animated);
            return;
        }
        NSUInteger count = s_suppressedScrollCount.fetch_add(1) + 1;
        KEEP_ALIVE_LOG("Suppressed warm-start scrollToTopAnimated: on %s (Count: %lu)",
                       class_getName(object_getClass(obj)), (unsigned long)count);
    });
}

// 6. Image cache purge while backgrounded. MOSImageDownloaderCache's argument is a block (@?).
static void HookClearMemoryCache(Class cls) {
    SEL sel = @selector(clearMemoryCache:);
    Method m = HookableMethod(cls, sel, "v@");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^(id obj, id arg) {
        if (s_isAppBackgrounded.load()) {
            s_suppressedPurgeCount.fetch_add(1);
            return;
        }
        ((void (*)(id, SEL, id))orig)(obj, sel, arg);
    });
}

// 7. Entry of Instagram's own warm-start handling (reset-to-feed engine runs inside it): open the window first.
static void HookAppDelegateWillEnterForeground(Class cls) {
    SEL sel = @selector(applicationWillEnterForeground:);
    Method m = HookableMethod(cls, sel, "v@");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^(id obj, UIApplication *app) {
        OpenResumeWindow();
        ((void (*)(id, SEL, id))orig)(obj, sel, app);
    });
}

#pragma mark - Lifecycle Observers

static void SetupLifecycleObservers(void) {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
        s_hasEnteredBackground.store(true);
        s_isAppBackgrounded.store(true);
        s_isRestoringFromWarmStart.store(false);
        s_backgroundTimestamp.store([NSDate timeIntervalSinceReferenceDate]);
        KEEP_ALIVE_LOG("=== App Minimized to Background ===");
    }];

    [center addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
        s_isAppBackgrounded.store(false);
        if (!s_hasEnteredBackground.load()) return;
        if (!s_isRestoringFromWarmStart.load()) OpenResumeWindow();  // fallback if the app delegate hook didn't run

        NSTimeInterval elapsed = [NSDate timeIntervalSinceReferenceDate] - s_backgroundTimestamp.load();
        KEEP_ALIVE_LOG("=== App Maximized to Foreground (Resuming after %.1fs) ===", elapsed);
        NSUInteger spoofed = s_spoofedTimerCount.load(), tabs = s_blockedTabResetCount.load();
        NSUInteger views = s_blockedViewResetCount.load(), scrolls = s_suppressedScrollCount.load();
        unsigned generation = s_resumeGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (generation != s_resumeGeneration || s_isAppBackgrounded.load()) return;
            ShowDiagnostic([NSString stringWithFormat:
                @"KeepAlive: resumed after %.0fs\nwarm-start spoofed %lu | tab resets blocked %lu | view resets blocked %lu | scrolls blocked %lu | %lu hooks",
                elapsed, (unsigned long)(s_spoofedTimerCount.load() - spoofed),
                (unsigned long)(s_blockedTabResetCount.load() - tabs), (unsigned long)(s_blockedViewResetCount.load() - views),
                (unsigned long)(s_suppressedScrollCount.load() - scrolls), (unsigned long)s_installedHookCount.load()]);
        });
    }];

    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
        if (!s_reportedLaunch && !s_hasEnteredBackground.load()) {
            s_reportedLaunch = true;
            ShowDiagnostic([NSString stringWithFormat:@"KeepAlive: cold start | %lu hooks installed",
                            (unsigned long)s_installedHookCount.load()]);
        }
    }];
}

#pragma mark - Hook Registration

// Class names below are taken from the Instagram 445.0.0 binary; missing classes are skipped.
static void ApplyHooks(void) {
    // Listeners of IGWarmStartListener that change content or position (data services like
    // IGBadgeManager / IGRankingPrefetchPredictService are left alone so badges stay fresh).
    for (NSString *name in @[
        @"IGMainFeedViewController_objc",
        @"_TtC15IGMainFeedSwift30IGMainFeedViewController_swift",
        @"_TtC16IGHomeFeedHeader30IGHomeFeedHeaderViewController",
        @"IGSundialFeedViewController",
        @"_TtC13IGSundialTabs30IGSundialRootTabViewController",
        @"_TtC22IGHomeSundialFeedSound34IGHomeSundialFeedSoundOrchestrator",
        @"_TtC31IGSundialFeedSoundNuxController31IGSundialFeedSoundNuxController",
        @"IGExploreViewController",
        @"IGActivityFeedViewController",
        @"_TtC32IGDirectInboxViewControllerSwift33IGDirectInboxLifecycleCoordinator",
        @"_TtC36IGDirectInboxFilterActionsController36IGDirectInboxFilterActionsController",
        @"IGNotificationBarRootViewController",
        @"IGDSPartialModalSheetBackgroundResizingController",
        @"_TtC27BCNBaseNotificationsControl41BCNNotificationsControlBaseViewController",
        @"_TtC22BCNTextEventStyleUtils25BCNEventStyleAnimatedView",
    ]) {
        HookWarmStartListener(objc_getClass(name.UTF8String));
    }

    Class tabBar = objc_getClass("IGTabBarController");
    HookTabSurfaceSwitch(tabBar);

    // Every class with its own -ig_resetAnimated:completion: (UIViewController/UINavigationController via FBShared category)
    for (NSString *name in @[
        @"UIViewController", @"UINavigationController", @"IGTabBarController",
        @"_TtC28IGSearchNavigationController28IGSearchNavigationController",
        @"IGDirectInboxViewController",
        @"_TtC32IGDirectInboxSwiftViewController32IGDirectInboxSwiftViewController",
    ]) {
        HookViewReset(objc_getClass(name.UTF8String));
    }

    HookShouldRefreshFeedOnHotStart(objc_getClass("IGMainFeedViewModel"));

    for (NSString *name in @[@"IGMainFeedViewController_objc", @"_TtC15IGMainFeedSwift30IGMainFeedViewController_swift"]) {
        HookScrollToTop(objc_getClass(name.UTF8String));
    }

    HookClearMemoryCache(objc_getClass("MOSImageDownloaderCache"));

    HookAppDelegateWillEnterForeground(objc_getClass("IGAppDelegate"));

    KEEP_ALIVE_LOG("Hooks installed: %lu", (unsigned long)s_installedHookCount.load());
}

#pragma mark - Initialization

void InstagramKeepAlive_Init(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        KEEP_ALIVE_LOG("Initializing InstagramKeepAlive");
        SetupLifecycleObservers();
        ApplyHooks();
        s_isActive.store(true);
    });
}

#pragma mark - Constructor Entry Point

__attribute__((constructor)) static void InstagramKeepAlive_Ctor(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        InstagramKeepAlive_Init();
    });
}
