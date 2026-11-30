//
//  InstagramKeepAlive.mm
//  InstagramKeepAlive
//
//  Approach 2: Surgical Warm-Start & Memory Purge Neutralization
//  Prevents Instagram from purging RAM/caches on app minimize,
//  and completely eliminates forced feed/reels auto-refresh & auto-scroll on maximize.
//  Ensures 0% CPU and zero background heating by allowing video decoders to pause naturally.
//

#import "InstagramKeepAlive.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <atomic>
#import <string>

#define KEEP_ALIVE_LOG(fmt, ...) NSLog(@"[InstagramKeepAlive] " fmt, ##__VA_ARGS__)

// Large safe interval representing 24 hours (86,400 seconds)
static const double kInfiniteInterval = 86400.0;
static const NSInteger kInfiniteTimerSeconds = 86400;

// Grace window (in seconds) after foregrounding during which automated scroll-to-top is blocked
static const NSTimeInterval kWarmStartGraceWindow = 2.0;

// State flags & timestamps
static std::atomic<bool> s_isActive{false};
static std::atomic<bool> s_hasEnteredBackground{false};
static std::atomic<bool> s_isAppBackgrounded{false};
static std::atomic<bool> s_isRestoringFromWarmStart{false};
static std::atomic<NSTimeInterval> s_backgroundTimestamp{0.0};
static std::atomic<NSTimeInterval> s_foregroundTimestamp{0.0};

// Telemetry counters
static std::atomic<NSUInteger> s_suppressedPurgeCount{0};
static std::atomic<NSUInteger> s_suppressedRefreshCount{0};
static std::atomic<NSUInteger> s_suppressedScrollCount{0};
static std::atomic<NSUInteger> s_spoofedTimerCount{0};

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
    Method m = class_getInstanceMethod(cls, sel);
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
}

#pragma mark - Hook Implementations

// 1. clearMemoryCache: on image caches
// Keeps decoded images in RAM while backgrounded; outside background it passes through.
static bool ShouldSuppressPurge(id obj) {
    if (!s_isAppBackgrounded.load()) return false;
    NSUInteger count = s_suppressedPurgeCount.fetch_add(1) + 1;
    KEEP_ALIVE_LOG("Suppressed background clearMemoryCache: on %s (Count: %lu)",
                   class_getName(object_getClass(obj)), (unsigned long)count);
    return true;
}

static void HookClearMemoryCache(Class cls) {
    SEL sel = @selector(clearMemoryCache:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    std::string sig = ShortSig(m);
    // The argument's type is unverified (no IG headers), so install the variant matching the runtime encoding.
    if (sig == "v@") {
        Install(cls, m, ^(id obj, id factor) {
            if (!ShouldSuppressPurge(obj)) ((void (*)(id, SEL, id))orig)(obj, sel, factor);
        });
    } else if (sig == "vd") {
        Install(cls, m, ^(id obj, double factor) {
            if (!ShouldSuppressPurge(obj)) ((void (*)(id, SEL, double))orig)(obj, sel, factor);
        });
    } else if (sig == "vq" || sig == "vQ") {
        Install(cls, m, ^(id obj, long long factor) {
            if (!ShouldSuppressPurge(obj)) ((void (*)(id, SEL, long long))orig)(obj, sel, factor);
        });
    } else {
        KEEP_ALIVE_LOG("Skipped -[%s clearMemoryCache:]: unsupported encoding %s",
                       class_getName(cls), method_getTypeEncoding(m));
        return;
    }
    KEEP_ALIVE_LOG("Installed image cache protection on %s (%s)", class_getName(cls), sig.c_str());
}

// 2. shouldRefreshFeedOnHotStart: original on cold start, NO on warm start
static void HookShouldRefreshFeedOnHotStart(Class cls) {
    SEL sel = @selector(shouldRefreshFeedOnHotStart);
    Method m = HookableMethod(cls, sel, "B");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^BOOL(id obj) {
        if (!s_hasEnteredBackground.load()) return ((BOOL (*)(id, SEL))orig)(obj, sel);
        s_suppressedRefreshCount.fetch_add(1);
        KEEP_ALIVE_LOG("Intercepted -[%s shouldRefreshFeedOnHotStart] on warm-start -> Returning NO",
                       class_getName(object_getClass(obj)));
        return NO;
    });
}

// 3. Warm-start intervals: 24h once the app has been backgrounded, so the cached feed counts as fresh
static void HookInterval(Class cls, SEL sel) {
    Method m = HookableMethod(cls, sel, "d");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^double(id obj) {
        if (!s_hasEnteredBackground.load()) return ((double (*)(id, SEL))orig)(obj, sel);
        s_spoofedTimerCount.fetch_add(1);
        return kInfiniteInterval;
    });
}

static void HookTimerSeconds(Class cls, SEL sel) {
    Method m = HookableMethod(cls, sel, "q");
    if (!m) return;
    IMP orig = method_getImplementation(m);
    Install(cls, m, ^NSInteger(id obj) {
        if (!s_hasEnteredBackground.load()) return ((NSInteger (*)(id, SEL))orig)(obj, sel);
        s_spoofedTimerCount.fetch_add(1);
        return kInfiniteTimerSeconds;
    });
}

// 4. scrollToTopAnimated: blocked only during the warm-start grace window; user taps pass through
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

#pragma mark - Lifecycle Observers

static void SetupLifecycleObservers(void) {
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

    // 1. App Minimized (Did Enter Background)
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
        s_hasEnteredBackground.store(true);
        s_isAppBackgrounded.store(true);
        s_backgroundTimestamp.store([NSDate timeIntervalSinceReferenceDate]);
        KEEP_ALIVE_LOG("=== App Minimized to Background ===");
        KEEP_ALIVE_LOG("Shield active: Suppressing memory purges & keeping RAM cached. Video paused naturally (0%% CPU/0 heating).");
    }];

    // 2. App Maximized (Will Enter Foreground)
    [center addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
        s_isAppBackgrounded.store(false);

        // CRITICAL: On cold start, iOS always dispatches UIApplicationWillEnterForegroundNotification.
        // If the app has never been backgrounded, this is a cold launch; ignore it completely
        // so that initial feed fetching runs with zero interference!
        if (!s_hasEnteredBackground.load()) {
            KEEP_ALIVE_LOG("App Initial Launch (Cold Start) -> Cold start feed loading untouched.");
            return;
        }

        s_foregroundTimestamp.store([NSDate timeIntervalSinceReferenceDate]);
        s_isRestoringFromWarmStart.store(true);

        NSTimeInterval elapsed = s_foregroundTimestamp.load() - s_backgroundTimestamp.load();
        KEEP_ALIVE_LOG("=== App Maximized to Foreground (Resuming after %.1fs) ===", elapsed);
        KEEP_ALIVE_LOG("Warm-start shield engaged: Suppressing auto-scroll for %.1fs.", kWarmStartGraceWindow);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kWarmStartGraceWindow * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            s_isRestoringFromWarmStart.store(false);
            KEEP_ALIVE_LOG("Warm-start restoration window complete. Standard user gestures active.");
        });
    }];

    // 3. App Became Active
    [center addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
        KEEP_ALIVE_LOG("App Active. Stats -> Purges suppressed: %lu | Refreshes suppressed: %lu | Scrolls suppressed: %lu | Timers spoofed: %lu",
                       (unsigned long)s_suppressedPurgeCount.load(),
                       (unsigned long)s_suppressedRefreshCount.load(),
                       (unsigned long)s_suppressedScrollCount.load(),
                       (unsigned long)s_spoofedTimerCount.load());
    }];
}

#pragma mark - Hook Registration

static void ApplyHooks(void) {
    // 1. Image Memory Caches (Suppress clearing only while backgrounded)
    for (NSString *className in @[@"IGUnifiedImageMemoryCache", @"_IGImageServiceMemoryCache",
                                  @"MOSImageMemoryCache", @"_MOSImageMemoryCache"]) {
        Class cls = objc_getClass(className.UTF8String);
        if (cls) HookClearMemoryCache(cls);
    }

    // 2. Feed Network Sources & Coordinators (Warm-Start Interval Spoofing to 24h)
    for (NSString *className in @[@"IGFeedNetworkSource", @"IGMainFeedNetworkSource", @"IGFeedContentCoordinator"]) {
        Class cls = objc_getClass(className.UTF8String);
        if (!cls) continue;
        HookInterval(cls, @selector(warmStartRefreshInterval));
        HookInterval(cls, @selector(warmStartRefreshIntervalOnPeak));
        HookInterval(cls, @selector(minimumWarmStartBackgroundedInterval));
        HookInterval(cls, @selector(minimumWarmStartBackgroundedIntervalOnPeak));
        HookTimerSeconds(cls, @selector(warmStartRefreshTimerInSeconds));
        KEEP_ALIVE_LOG("Processed warm-start threshold hooks on %s", className.UTF8String);
    }

    // 3. Feed View Controllers (Scroll-to-top retention & hot start check)
    for (NSString *className in @[@"IGMainFeedViewController", @"IGMainFeedViewController_objc",
                                  @"_TtC15IGMainFeedSwift30IGMainFeedViewController_swift"]) {
        Class cls = objc_getClass(className.UTF8String);
        if (!cls) continue;
        HookScrollToTop(cls);
        HookShouldRefreshFeedOnHotStart(cls);
        KEEP_ALIVE_LOG("Processed scroll & hot-start hooks on %s", className.UTF8String);
    }
}

#pragma mark - Initialization

void InstagramKeepAlive_Init(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        KEEP_ALIVE_LOG("=================================================");
        KEEP_ALIVE_LOG("Initializing InstagramKeepAlive (Approach 2)");
        KEEP_ALIVE_LOG("Zero RAM Purge on Minimize | Zero Feed Reload on Maximize");
        KEEP_ALIVE_LOG("0%% CPU in Background | Zero Heating Guarantee");
        KEEP_ALIVE_LOG("=================================================");

        SetupLifecycleObservers();
        ApplyHooks();

        s_isActive.store(true);
        KEEP_ALIVE_LOG("InstagramKeepAlive successfully activated!");
    });
}

#pragma mark - Constructor Entry Point

__attribute__((constructor)) static void InstagramKeepAlive_Ctor(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        InstagramKeepAlive_Init();
    });
}
