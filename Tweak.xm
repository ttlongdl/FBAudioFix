#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <atomic>
#include <cstring>
#include "AudioFocusPolicy.h"
#import <substrate.h>
#import <math.h>
#import <stdarg.h>
#import <unistd.h>

// Diagnostic build: bounded, asynchronous log in the app's shareable Documents folder.
// Avoid synchronous file I/O on the audio/UI hook path.
static dispatch_queue_t gFBDiagnosticQueue;
static NSString *gFBDiagnosticPath;
static void FBLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    if (!message || !gFBDiagnosticQueue || !gFBDiagnosticPath) return;
    NSTimeInterval uptime = NSProcessInfo.processInfo.systemUptime;
    NSString *line = [NSString stringWithFormat:@"%.6f %@\n", uptime, message];
    dispatch_async(gFBDiagnosticQueue, ^{
        @autoreleasepool {
            NSFileManager *fm = NSFileManager.defaultManager;
            NSDictionary *attributes = [fm attributesOfItemAtPath:gFBDiagnosticPath error:nil];
            if ([attributes fileSize] > 2 * 1024 * 1024) {
                NSString *oldPath = [gFBDiagnosticPath stringByAppendingString:@".previous"];
                [fm removeItemAtPath:oldPath error:nil];
                [fm moveItemAtPath:gFBDiagnosticPath toPath:oldPath error:nil];
            }
            if (![fm fileExistsAtPath:gFBDiagnosticPath])
                [fm createFileAtPath:gFBDiagnosticPath contents:nil attributes:nil];
            NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:gFBDiagnosticPath];
            if (!handle) return;
            @try {
                [handle seekToEndOfFile];
                [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            } @catch (NSException *exception) {
                (void)exception;
            } @finally {
                [handle closeFile];
            }
        }
    });
}

static __weak UIViewController *gStoryProbeViewer = nil;
static std::atomic<bool> gStoryVisibleSnapshot{false};
static std::atomic<bool> gAppActive{true};
static std::atomic<bool> gPiPHoldingAudio{false};
static NSUInteger gBackgroundGeneration = 0;
static void FBInstallLateHooks(void);
static BOOL FBStoryIntentTapRecent(void);
static void FBStoryIntentClear(NSString *reason);
static std::atomic<bool> gStoryAudioIntentActive{false};
static BOOL FBStoryViewerVisible(void);
static std::atomic<double> gStoryEntryIntentUntil{0.0};
static std::atomic<bool> gStoryMuteObserved{false};
// v2.1: Story tile tap may trigger Playback before viewer viewDidAppear.
static std::atomic<double> gStoryOpenIntentUntil{0.0};
static std::atomic<bool> gStoryOpenPlaybackObserved{false};

// Experimental: generic touches are diagnostic only, not proof of media playback intent.
static std::atomic<double> gPhotoTapUntil{0.0};
static std::atomic<double> gReelsIntentUntil{0.0};
// Explicit Feed video taps may bypass the short post-release autoplay guard.
static std::atomic<double> gFeedVideoOpenIntentUntil{0.0};
static NSMapTable<UITouch *, NSValue *> *gTouchStarts = nil;
static NSMapTable<UITouch *, NSNumber *> *gTouchStartTimes = nil;
static std::atomic<bool> gAllowedExclusivePlayback{false};
static std::atomic<bool> gIntentExclusive{false};
static std::atomic<double> gLastExclusivePlayback{0.0};
static std::atomic<double> gSuppressPlaybackUntil{0.0};
static std::atomic<bool> gMediaControllerAppearedAfterPlayback{false};
static std::atomic<bool> gExclusiveBeforeResignActive{false};
static std::atomic<bool> gEnteredBackgroundAfterResign{false};
static std::atomic<double> gResumeExclusiveIntentUntil{0.0};
static std::atomic<double> gExternalDeepLinkIntentUntil{0.0};
static std::atomic<bool> gExternalDeepLinkPlaybackObserved{false};
static std::atomic<double> gInboundReelIntentUntil{0.0};
static BOOL (*oContinueUserActivity)(id, SEL, UIApplication *, NSUserActivity *, id) = NULL;
static BOOL (*oOpenURLWithOptions)(id, SEL, UIApplication *, NSURL *, NSDictionary *) = NULL;
static BOOL FBAudioURLLooksLikeReel(NSURL *url);
static BOOL hOpenURLWithOptions(id delegate, SEL cmd, UIApplication *app,
                                NSURL *url, NSDictionary *options) {
    NSString *scheme = url.scheme.lowercaseString ?: @"(none)";
    NSString *host = url.host.lowercaseString ?: @"(none)";
    NSString *path = url.path ?: @"(none)";
    FBLog(@"INBOUND openURL scheme=%@ host=%@ path=%@ optionsKeys=%@",
          scheme, host, path, options.allKeys ?: @[]);

    // Facebook's native fullscreen-video route bypasses Universal Link callbacks.
    // Arm the same one-shot media intent, but only for this exact video route.
    if ([scheme isEqualToString:@"fb"] &&
        [host isEqualToString:@"fullscreen_video"] &&
        path.length > 1) {
        gInboundReelIntentUntil = NSProcessInfo.processInfo.systemUptime + 12.0;
        FBLog(@"INBOUND VIDEO openURL intent=12s host=%@ path=%@", host, path);
    }
    if (FBAudioURLLooksLikeReel(url)) {
        gInboundReelIntentUntil = NSProcessInfo.processInfo.systemUptime + 12.0;
        FBLog(@"INBOUND VIDEO route intent=12s");
    }
    return oOpenURLWithOptions(delegate, cmd, app, url, options);
}

static BOOL FBAudioURLLooksLikeReel(NSURL *url) {
    // Recognize bridge/FaceWeb/LinkShim before another hook normalizes it.
    for (NSUInteger depth = 0; url && depth < 3; ++depth) {
        NSString *scheme = url.scheme.lowercaseString ?: @"";
        NSString *host = url.host.lowercaseString ?: @"";
        NSString *path = url.path.lowercaseString ?: @"";
        BOOL facebookHost = [host isEqualToString:@"facebook.com"] || [host hasSuffix:@".facebook.com"];
        if ([scheme isEqualToString:@"fb"] && [host isEqualToString:@"fullscreen_video"] && path.length > 1) return YES;
        BOOL bridge = [scheme isEqualToString:@"fb"] &&
            [@[@"fbplusbridge", @"faceweb", @"facewebmodal", @"web"] containsObject:host];
        BOOL web = [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"];
        BOOL shim = web && facebookHost && ([path isEqualToString:@"/l.php"] || [path hasPrefix:@"/l/"]);
        if (bridge || shim) {
            NSURL *inner = nil;
            for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
                if ([@[@"url", @"href", @"u"] containsObject:item.name.lowercaseString] && item.value.length) {
                    inner = [NSURL URLWithString:item.value];
                    break;
                }
            }
            url = inner;
            continue;
        }
        if (!web) return NO;
        if ([host isEqualToString:@"fb.watch"] || [host isEqualToString:@"fbwat.ch"]) return path.length > 1;
        if (!facebookHost) return NO;
        return [path containsString:@"/reel/"] || [path containsString:@"/reels/"] ||
            [path containsString:@"/share/r/"] || [path containsString:@"/share/v/"] ||
            [path containsString:@"/watch/"] || [path isEqualToString:@"/watch"] || [path containsString:@"/videos/"];
    }
    return NO;
}
static BOOL hContinueUserActivity(id delegate, SEL cmd, UIApplication *app,
                                  NSUserActivity *activity, id restorationHandler) {
    NSURL *url = activity.webpageURL;
    if (FBAudioURLLooksLikeReel(url)) {
        gInboundReelIntentUntil = NSProcessInfo.processInfo.systemUptime + 12.0;
        FBLog(@"INBOUND REEL universalLink intent=12s host=%@ path=%@", url.host, url.path);
    } else {
        FBLog(@"INBOUND universalLink ignored host=%@ path=%@", url.host, url.path);
    }
    return oContinueUserActivity(delegate, cmd, app, activity, restorationHandler);
}

static NSString * const FBPExternalDeepLinkNotification = @"FBPExternalDeepLinkDidOpenNotification";

static void (*oSendEvent)(UIApplication *, SEL, UIEvent *) = NULL;
static BOOL (*oCategoryError)(AVAudioSession *, SEL, AVAudioSessionCategory, NSError **) = NULL;
static BOOL (*oCategoryOptions)(AVAudioSession *, SEL, AVAudioSessionCategory, AVAudioSessionCategoryOptions, NSError **) = NULL;
static BOOL (*oCategoryModeOptions)(AVAudioSession *, SEL, AVAudioSessionCategory, AVAudioSessionMode, AVAudioSessionCategoryOptions, NSError **) = NULL;
static BOOL (*oCategoryModeRouteOptions)(AVAudioSession *, SEL, AVAudioSessionCategory, AVAudioSessionMode, AVAudioSessionRouteSharingPolicy, AVAudioSessionCategoryOptions, NSError **) = NULL;

static void (*oVCViewDidAppear)(UIViewController *, SEL, BOOL) = NULL;
static void (*oVCViewDidDisappear)(UIViewController *, SEL, BOOL) = NULL;
static void (*oStoryBucketViewDidDisappear)(UIViewController *, SEL, BOOL) = NULL;

static inline BOOL FBIsPlayback(AVAudioSessionCategory category) {
    return [category isEqualToString:AVAudioSessionCategoryPlayback];
}

static inline BOOL FBIsAmbient(AVAudioSessionCategory category) {
    return [category isEqualToString:AVAudioSessionCategoryAmbient];
}

static void FBExternalDeepLinkDidOpen(NSNotification *note) {
    id candidate = note.userInfo[@"url"] ?: note.object;
    NSURL *url = [candidate isKindOfClass:NSURL.class] ? candidate :
        ([candidate isKindOfClass:NSString.class] ? [NSURL URLWithString:candidate] : nil);
    if (!FBAudioURLLooksLikeReel(url)) {
        FBLog(@"DEEPLINK notification ignored (no recognized video URL)");
        return;
    }
    gExternalDeepLinkIntentUntil = NSProcessInfo.processInfo.systemUptime + 6.0;
    gExternalDeepLinkPlaybackObserved = NO;
}
static inline BOOL FBPostReleaseGuardActive(void) {
    return NSProcessInfo.processInfo.systemUptime < gSuppressPlaybackUntil;
}
static inline void FBArmPostReleaseGuard(NSTimeInterval seconds) {
    gSuppressPlaybackUntil = NSProcessInfo.processInfo.systemUptime + seconds;
}
static void FBClearMediaIntent(void) {

    gFeedVideoOpenIntentUntil = 0.0;
    gReelsIntentUntil = 0.0;
    gExternalDeepLinkIntentUntil = 0.0;
    gInboundReelIntentUntil = 0.0;
    gResumeExclusiveIntentUntil = 0.0;
    gStoryOpenIntentUntil = 0.0;
    gStoryEntryIntentUntil = 0.0;
}
// Ask the native manager only on main. An armed candidate is not active PiP.
static BOOL FBReadPiPBool(id target, SEL selector) {
    if (!target || ![target respondsToSelector:selector]) return NO;
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments != 2 ||
        (strcmp(signature.methodReturnType, @encode(BOOL)) != 0 &&
         strcmp(signature.methodReturnType, "B") != 0 &&
         strcmp(signature.methodReturnType, "c") != 0)) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(target, selector);
}
static BOOL FBPiPProtectsAudio(void) {
    if (![NSThread isMainThread]) return gPiPHoldingAudio.load();
    BOOL holding = NO;
    Class managerClass = NSClassFromString(@"_TtC23FBVideoPictureInPicture30FBVideoPictureInPictureManager");
    SEL shared = @selector(shared);
    if (managerClass && [managerClass respondsToSelector:shared]) {
        NSMethodSignature *signature = [(id)managerClass methodSignatureForSelector:shared];
        if (signature && signature.numberOfArguments == 2 && signature.methodReturnType[0] == '@') {
            id manager = ((id (*)(id, SEL))objc_msgSend)(managerClass, shared);
            holding = FBReadPiPBool(manager, @selector(isPictureInPictureActive)) ||
                      FBReadPiPBool(manager, @selector(isPictureInPictureCommitting));
        }
    }
    gPiPHoldingAudio = holding;
    return holding;
}
static FBAudioDecision FBDecidePlayback(AVAudioSession *session) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL storyVisible = FBStoryViewerVisible();
    FBAudioInputs input{};
    input.pip = FBPiPProtectsAudio();
    input.appActive = gAppActive.load();
    input.guard = FBPostReleaseGuardActive();
    input.otherAudio = session.isOtherAudioPlaying;
    input.inbound = gInboundReelIntentUntil > now || gExternalDeepLinkIntentUntil > now;
    input.resume = gResumeExclusiveIntentUntil > now;
    input.reels = gReelsIntentUntil > now;
    input.feed = gFeedVideoOpenIntentUntil > now;
    input.story = gStoryOpenIntentUntil > now ||
        (storyVisible && (gStoryAudioIntentActive || FBStoryIntentTapRecent() ||
          (!gStoryMuteObserved && gStoryEntryIntentUntil > now)));
    FBAudioDecision decision = FBChooseAudio(input);
    FBLog(@"DECISION policy=%s reason=%s otherAudio=%d active=%d guard=%d pip=%d photoTap=%d",
          FBPolicyName(decision.policy), decision.reason, (int)input.otherAudio,
          (int)input.appActive, (int)input.guard, (int)input.pip, (int)(gPhotoTapUntil > now));
    return decision;
}

static NSString *FBViewChain(UIView *view) {
    if (!view) return @"(null)";

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    UIView *cursor = view;

    for (NSUInteger i = 0; cursor && i < 8; i++) {
        NSString *name = NSStringFromClass([cursor class]);
        if (name.length == 0) name = @"(unknown)";
        [parts addObject:name];
        cursor = cursor.superview;
    }

    return [parts componentsJoinedByString:@" <- "];
}

static BOOL FBIsMenuNavigationTap(UIView *view) {
    UIView *cursor = view;
    for (NSUInteger i = 0; cursor && i < 12; i++) {
        NSString *identifier = cursor.accessibilityIdentifier;
        if ([identifier isEqualToString:@"left-nav-button"] ||
            [identifier isEqualToString:@"side-panel-left-nav-button"]) {
            return YES;
        }
        cursor = cursor.superview;
    }
    return NO;
}

static BOOL FBIsReelsBottomTab(UIView *view) {
    UIView *cursor = view;
    for (NSUInteger i = 0; cursor && i < 8; i++) {
        NSString *name = NSStringFromClass([cursor class]);
        if ([name isEqualToString:@"FBTabBarItemDefaultView"] ||
            [name isEqualToString:@"FBFloatingTabBar.FBFloatingTabBarItemView"]) {
            NSString *identifier = cursor.accessibilityIdentifier;
            NSString *label = cursor.accessibilityLabel ?: @"";
            if ([identifier isEqualToString:@"tab-bar-item-2392950137"]) return YES;
            if ([label rangeOfString:@"reel" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                [label rangeOfString:@"video" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
        }
        cursor = cursor.superview;
    }
    return NO;
}

static BOOL FBIsBottomTabTap(UIView *view) {
    UIView *cursor = view;
    for (NSUInteger i = 0; cursor && i < 8; i++) {
        NSString *name = NSStringFromClass([cursor class]);
        if ([name isEqualToString:@"FBTabBarItemDefaultView"] ||
            [name isEqualToString:@"FBFloatingTabBar.FBFloatingTabBarItemView"] ||
            [name isEqualToString:@"FBFloatingTabBar"] ||
            [name isEqualToString:@"FBTabBar"]) {
            return YES;
        }
        cursor = cursor.superview;
    }
    return NO;
}

static void FBRecordTouchBegan(UITouch *touch) {
    CGPoint point = [touch locationInView:nil];
    [gTouchStarts setObject:[NSValue valueWithCGPoint:point] forKey:touch];
    [gTouchStartTimes setObject:@(NSProcessInfo.processInfo.systemUptime) forKey:touch];
}

// Phase 4: read-only, bounded Story mute-control discovery.
// v1: explicit unmute intent scoped to the Story viewer; never inferred from swipes.
static std::atomic<double> gStoryAudioLastTap{0.0};
static std::atomic<double> gStoryAudioLastPlayback{0.0};
static BOOL FBStoryViewerVisible(void) {
    if (![NSThread isMainThread]) return gStoryVisibleSnapshot.load();
    UIViewController *viewer = gStoryProbeViewer;
    BOOL visible = viewer && viewer.viewIfLoaded.window != nil;
    gStoryVisibleSnapshot = visible;
    return visible;
}
static void FBStoryIntentClear(NSString *reason) {
    if (gStoryAudioIntentActive)
        FBLog(@"STORY INTENT clear reason=%@", reason);
    gStoryAudioIntentActive = NO;
    gStoryMuteObserved = NO;
    gStoryEntryIntentUntil = 0.0;
    gStoryOpenIntentUntil = 0.0;
    gStoryOpenPlaybackObserved = NO;
    gStoryAudioLastTap = 0.0;
}
static BOOL FBStoryIntentTapRecent(void) {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    return gStoryAudioLastTap > 0.0 && now - gStoryAudioLastTap <= 0.85;
}
static void FBStoryIntentPlaybackAllowed(void) {
    if (!FBStoryViewerVisible()) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL tapped = FBStoryIntentTapRecent();
    BOOL entry = (gStoryEntryIntentUntil > now || gStoryOpenIntentUntil > now) && !gStoryMuteObserved;
    if (!tapped && !entry) return;
    if (!gStoryAudioIntentActive)
        FBLog(@"STORY INTENT arm reason=%@", tapped ? @"tapPlayback" : @"entryPlayback");
    gStoryEntryIntentUntil = 0.0;
    gStoryOpenIntentUntil = 0.0;
    gStoryAudioIntentActive = YES;
    gStoryAudioLastPlayback = NSProcessInfo.processInfo.systemUptime;
}
static void FBStoryIntentAmbientAllowed(void) {
    if (!FBStoryViewerVisible() || !gStoryAudioIntentActive) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    // Facebook may defer the Ambient setter after a mute tap.
    if (gStoryAudioLastTap > 0 && now - gStoryAudioLastTap <= 1.75 &&
        now - gStoryAudioLastPlayback > 0.20) {
        FBStoryIntentClear(@"tapAmbient");
        gStoryMuteObserved = YES;
    }
}

static void FBFinishTouch(UITouch *touch) {
    NSValue *startValue = [gTouchStarts objectForKey:touch];
    NSNumber *startTimeValue = [gTouchStartTimes objectForKey:touch];

    [gTouchStarts removeObjectForKey:touch];
    [gTouchStartTimes removeObjectForKey:touch];

    if (!startValue || !startTimeValue) return;

    CGPoint start = startValue.CGPointValue;
    CGPoint end = [touch locationInView:nil];
    CGFloat dx = end.x - start.x;
    CGFloat dy = end.y - start.y;
    CGFloat distanceSquared = dx * dx + dy * dy;

    NSTimeInterval duration = NSProcessInfo.processInfo.systemUptime - startTimeValue.doubleValue;

    const CGFloat maxDistance = 14.0;
    const NSTimeInterval maxDuration = 0.45;

    if (touch.phase == UITouchPhaseEnded) {
        if (gStoryProbeViewer && gStoryProbeViewer.viewIfLoaded.window) {
            FBLog(@"STORY AUDIO TOUCH kind=%@ target=%@",
                  (duration <= maxDuration && distanceSquared <= maxDistance * maxDistance) ? @"tap" : @"swipe",
                  touch.view ? NSStringFromClass(touch.view.class) : @"(null)");
            if (duration <= maxDuration && distanceSquared <= maxDistance * maxDistance &&
                ![touch.view.accessibilityIdentifier isEqualToString:@"close_story_button"]) {
                gStoryAudioLastTap = NSProcessInfo.processInfo.systemUptime;
                FBLog(@"STORY INTENT tap pending active=%@",
                      gStoryAudioIntentActive ? @"YES" : @"NO");
            }
        }
    }

    if (touch.phase == UITouchPhaseEnded &&
        duration <= maxDuration &&
        distanceSquared <= maxDistance * maxDistance) {
        UIView *targetView = touch.view;
        // Diagnose still-photo taps without granting them audio intent.
        BOOL photoTap = NO;
        for (UIView *v = targetView; v; v = v.superview) {
            if ([NSStringFromClass(v.class) isEqualToString:@"FBPhotoComponentView"]) {
                photoTap = YES;
                break;
            }
        }
        if (photoTap) {
            FBClearMediaIntent();
            gPhotoTapUntil = NSProcessInfo.processInfo.systemUptime + 1.0;
            FBLog(@"PHOTO TAP diagnostic nonMedia=YES target=%@ chain=%@",
                  NSStringFromClass(targetView.class), FBViewChain(targetView));
        }
        // A feed Story tile is distinct from passive feed autoplay.
        // Match the actual touch ancestry, not generic taps.
        BOOL storyTile = NO;
        for (UIView *v = targetView, *root = nil; v && v != root; v = v.superview) {
            NSString *name = NSStringFromClass(v.class);
            if ([name isEqualToString:@"FDSStoriesTileInternalPressStateBackingView"]) {
                storyTile = YES;
                break;
            }
        }
        // Match only the actual video surface; do not grant an exception to
        // arbitrary Feed taps, Story tiles, tab changes, or passive autoplay.
        BOOL feedVideoTap = NO;
        for (UIView *v = targetView; v; v = v.superview) {
            if ([NSStringFromClass(v.class) isEqualToString:@"FBVideoPlaybackContainerView"]) {
                feedVideoTap = YES;
                break;
            }
        }
        if (feedVideoTap && !FBStoryViewerVisible() &&
            UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            gFeedVideoOpenIntentUntil = NSProcessInfo.processInfo.systemUptime + 1.5;
            FBLog(@"FEED VIDEO OPEN intent armed window=1.5s guard=%@",
                  FBPostReleaseGuardActive() ? @"YES" : @"NO");
        }
        if (storyTile && !FBStoryViewerVisible()) {
            gStoryOpenIntentUntil = NSProcessInfo.processInfo.systemUptime + 3.0;
            gStoryOpenPlaybackObserved = NO;
            FBLog(@"STORY OPEN tileTap window=3s guard=%@",
                  FBPostReleaseGuardActive() ? @"YES" : @"NO");
        }
        if (FBIsBottomTabTap(targetView)) {
            if (FBIsReelsBottomTab(targetView)) {
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

                gReelsIntentUntil = now + 3.0;
                FBLog(@"REELS TAB media intent duration=%.3f distance=%.1f target=%@ chain=%@",
                      duration,
                      sqrt(distanceSquared),
                      targetView ? NSStringFromClass([targetView class]) : @"(null)",
                      FBViewChain(targetView));
            } else {
                FBClearMediaIntent();
                FBStoryIntentClear(@"tabNavigation");
                FBLog(@"TAB TAP ignored duration=%.3f distance=%.1f target=%@ chain=%@",
                      duration,
                      sqrt(distanceSquared),
                      targetView ? NSStringFromClass([targetView class]) : @"(null)",
                      FBViewChain(targetView));
            }
        } else if (FBIsMenuNavigationTap(targetView)) {
            FBClearMediaIntent();
            FBStoryIntentClear(@"menuNavigation");
            FBLog(@"MENU TAP ignored duration=%.3f distance=%.1f target=%@ chain=%@",
                  duration,
                  sqrt(distanceSquared),
                  targetView ? NSStringFromClass([targetView class]) : @"(null)",
                  FBViewChain(targetView));
        } else {

            FBLog(@"TAP confirmed duration=%.3f distance=%.1f target=%@ chain=%@",
                  duration,
                  sqrt(distanceSquared),
                  targetView ? NSStringFromClass([targetView class]) : @"(null)",
                  FBViewChain(targetView));
        }
    } else {
        FBLog(@"GESTURE rejected phase=%ld duration=%.3f distance=%.1f",
              (long)touch.phase, duration, sqrt(distanceSquared));
    }
}

static void hSendEvent(UIApplication *app, SEL cmd, UIEvent *event) {
    if (event.type == UIEventTypeTouches) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseBegan) {
                FBRecordTouchBegan(touch);
            } else if (touch.phase == UITouchPhaseEnded ||
                       touch.phase == UITouchPhaseCancelled) {
                FBFinishTouch(touch);
            }
        }
    }
    oSendEvent(app, cmd, event);
}

// A single policy and completion path across all four overloads. Nested
// forwarding between Apple's setters must not decide or mutate intent twice.
static thread_local unsigned gCategoryDepth = 0;
struct FBCategoryScope {
    FBCategoryScope() { ++gCategoryDepth; }
    ~FBCategoryScope() { --gCategoryDepth; }
};
static constexpr AVAudioSessionCategoryOptions kMixingOptions =
    AVAudioSessionCategoryOptionMixWithOthers |
    AVAudioSessionCategoryOptionDuckOthers |
    AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers;

static BOOL FBSessionExclusive(AVAudioSession *session) {
    return FBIsPlayback(session.category) && !(session.categoryOptions & kMixingOptions);
}
static FBAudioDecision FBCategoryDecision(AVAudioSession *session, AVAudioSessionCategory category) {
    if (FBIsPlayback(category)) return FBDecidePlayback(session);
    return {FBAudioPolicy::Preserve, "nonPlayback"};
}
static AVAudioSessionCategoryOptions FBCategoryOptionsFor(FBAudioDecision decision, AVAudioSessionCategoryOptions options) {
    if (decision.policy == FBAudioPolicy::Yield) return 0;
    if (decision.policy == FBAudioPolicy::Exclusive) return options & ~kMixingOptions;
    return options;
}
static void FBCategoryComplete(AVAudioSession *session, FBAudioDecision decision,
                               AVAudioSessionCategory requested, AVAudioSessionCategoryOptions requestedOptions,
                               BOOL ok, NSError **error, const char *setter) {
    BOOL exclusive = FBSessionExclusive(session);
    gAllowedExclusivePlayback = exclusive;
    if (!exclusive) gIntentExclusive = false;
    if (ok && FBIsPlayback(requested) && decision.policy != FBAudioPolicy::Yield && exclusive) {
        gLastExclusivePlayback = NSProcessInfo.processInfo.systemUptime;
        if (decision.policy == FBAudioPolicy::Exclusive) {
            gIntentExclusive = true;
            if (gInboundReelIntentUntil.load() > gLastExclusivePlayback.load() || gExternalDeepLinkIntentUntil.load() > gLastExclusivePlayback.load())
                gExternalDeepLinkPlaybackObserved = YES;
            if (gStoryOpenIntentUntil.load() > gLastExclusivePlayback.load() && !FBStoryViewerVisible())
                gStoryOpenPlaybackObserved = YES;
            if (strcmp(decision.reason, "resume") == 0 && FBStoryViewerVisible() && !gStoryMuteObserved)
                gStoryAudioIntentActive = true;
            FBStoryIntentPlaybackAllowed();
        }
    } else if (ok && FBIsAmbient(session.category)) {
        // The policy's own Ambient rewrite is not a user mute gesture.
        if (FBIsAmbient(requested)) FBStoryIntentAmbientAllowed();
    }
    if (ok && decision.policy == FBAudioPolicy::Exclusive && !exclusive)
        FBLog(@"SESSION MISMATCH explicit intent did not establish exclusive Playback");
    FBLog(@"SESSION setter=%s policy=%s reason=%s requested=%@ requestedOptions=0x%lx actual=%@ actualOptions=0x%lx mode=%@ exclusive=%d otherAudio=%d ok=%d error=%@",
          setter, FBPolicyName(decision.policy), decision.reason, requested,
          (unsigned long)requestedOptions, session.category, (unsigned long)session.categoryOptions,
          session.mode, (int)exclusive, (int)session.isOtherAudioPlaying, (int)ok,
          (!ok && error && *error) ? *error : nil);
}
static BOOL hCategoryError(AVAudioSession *session, SEL cmd,
                           AVAudioSessionCategory category, NSError **error) {
    if (gCategoryDepth) return oCategoryError(session, cmd, category, error);
    FBCategoryScope scope;
    FBAudioDecision decision = FBCategoryDecision(session, category);
    AVAudioSessionCategory effective = decision.policy == FBAudioPolicy::Yield ? AVAudioSessionCategoryAmbient : category;
    BOOL ok;
    if (decision.policy != FBAudioPolicy::Preserve && oCategoryOptions) {
        // An explicit zero option mask makes intent exclusive even on the
        // overload that has no options parameter. Ambient mixes inherently.
        ok = oCategoryOptions(session, @selector(setCategory:withOptions:error:), effective, 0, error);
    } else {
        ok = oCategoryError(session, cmd, effective, error);
    }
    FBCategoryComplete(session, decision, category, 0, ok, error, "category1");
    return ok;
}
static BOOL hCategoryOptions(AVAudioSession *session, SEL cmd,
                             AVAudioSessionCategory category,
                             AVAudioSessionCategoryOptions options, NSError **error) {
    if (gCategoryDepth) return oCategoryOptions(session, cmd, category, options, error);
    FBCategoryScope scope;
    FBAudioDecision decision = FBCategoryDecision(session, category);
    AVAudioSessionCategory effective = decision.policy == FBAudioPolicy::Yield ? AVAudioSessionCategoryAmbient : category;
    BOOL ok = oCategoryOptions(session, cmd, effective, FBCategoryOptionsFor(decision, options), error);
    FBCategoryComplete(session, decision, category, options, ok, error, "category2");
    return ok;
}
static BOOL hCategoryModeOptions(AVAudioSession *session, SEL cmd,
                                 AVAudioSessionCategory category, AVAudioSessionMode mode,
                                 AVAudioSessionCategoryOptions options, NSError **error) {
    if (gCategoryDepth) return oCategoryModeOptions(session, cmd, category, mode, options, error);
    FBCategoryScope scope;
    FBAudioDecision decision = FBCategoryDecision(session, category);
    BOOL yield = decision.policy == FBAudioPolicy::Yield;
    BOOL ok = oCategoryModeOptions(session, cmd, yield ? AVAudioSessionCategoryAmbient : category,
                                   yield ? AVAudioSessionModeDefault : mode,
                                   FBCategoryOptionsFor(decision, options), error);
    FBCategoryComplete(session, decision, category, options, ok, error, "categoryMode");
    return ok;
}
static BOOL hCategoryModeRouteOptions(AVAudioSession *session, SEL cmd,
                                      AVAudioSessionCategory category, AVAudioSessionMode mode,
                                      AVAudioSessionRouteSharingPolicy policy,
                                      AVAudioSessionCategoryOptions options, NSError **error) {
    if (gCategoryDepth) return oCategoryModeRouteOptions(session, cmd, category, mode, policy, options, error);
    FBCategoryScope scope;
    FBAudioDecision decision = FBCategoryDecision(session, category);
    BOOL yield = decision.policy == FBAudioPolicy::Yield;
    BOOL ok = oCategoryModeRouteOptions(session, cmd, yield ? AVAudioSessionCategoryAmbient : category,
                                        yield ? AVAudioSessionModeDefault : mode,
                                        yield ? AVAudioSessionRouteSharingPolicyDefault : policy,
                                        FBCategoryOptionsFor(decision, options), error);
    FBCategoryComplete(session, decision, category, options, ok, error, "categoryModeRoute");
    return ok;
}

static void FBRestoreAmbientAndRelease(NSString *reason) {
    if (FBPiPProtectsAudio()) {
        FBLog(@"RELEASE skipped PiP reason=%@", reason);
        return;
    }
    AVAudioSession *session = AVAudioSession.sharedInstance;
    // Reconcile the bookkeeping with actual category/options, including
    // native requests made through an overload we never saw.
    if (!gAllowedExclusivePlayback && !FBSessionExclusive(session)) {
        FBLog(@"RELEASE skip reason=%@ exclusiveState=NO", reason);
        return;
    }
    FBArmPostReleaseGuard(3.0);
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - gLastExclusivePlayback;
    NSError *__autoreleasing categoryError = nil;
    BOOL categoryOK = [session setCategory:AVAudioSessionCategoryAmbient
                               withOptions:0 error:&categoryError];
    NSError *__autoreleasing activeError = nil;
    BOOL activeOK = [session setActive:NO
                           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                 error:&activeError];
    gAllowedExclusivePlayback = FBSessionExclusive(session) && !activeOK;
    if (activeOK || !gAllowedExclusivePlayback) gIntentExclusive = false;
    gMediaControllerAppearedAfterPlayback = NO;
    FBLog(@"RELEASE reason=%@ age=%.3f categoryOK=%d categoryError=%@ activeOK=%d activeError=%@ actual=%@ actualOptions=0x%lx",
          reason, age, (int)categoryOK, categoryError, (int)activeOK, activeError,
          session.category, (unsigned long)session.categoryOptions);
}
static void FBWillResignActive(NSNotification *note) {
    (void)note;
    gExclusiveBeforeResignActive = gIntentExclusive && FBSessionExclusive(AVAudioSession.sharedInstance);
    gEnteredBackgroundAfterResign = false;
    (void)FBPiPProtectsAudio();
    FBLog(@"APP willResignActive exclusiveState=%d", (int)gExclusiveBeforeResignActive.load());
}
static void FBDidEnterBackground(NSNotification *note) {
    (void)note;
    gAppActive = false;
    gEnteredBackgroundAfterResign = true;
    FBClearMediaIntent();
    FBStoryIntentClear(@"background");
    NSUInteger generation = ++gBackgroundGeneration;
    // Give native PiP its transition, then protect only active/committing PiP.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != gBackgroundGeneration || gAppActive) return;
        FBRestoreAmbientAndRelease(@"didEnterBackground");
        if (FBPiPProtectsAudio()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (generation == gBackgroundGeneration && !gAppActive)
                    FBRestoreAmbientAndRelease(@"PiP transition recheck");
            });
        }
    });
}
static void FBWillEnterForeground(NSNotification *note) {
    (void)note;
    // Universal links and the returning player can request Playback during
    // foreground transition, before didBecomeActive. Cancel pending release.
    ++gBackgroundGeneration;
    gAppActive = true;
    FBInstallLateHooks();
    if (gExclusiveBeforeResignActive && !FBSessionExclusive(AVAudioSession.sharedInstance))
        gResumeExclusiveIntentUntil = NSProcessInfo.processInfo.systemUptime + 2.0;
    FBLog(@"APP willEnterForeground");
}
static void FBDidBecomeActive(NSNotification *note) {
    (void)note;
    gAppActive = true;
    ++gBackgroundGeneration;
    (void)FBPiPProtectsAudio();
    FBInstallLateHooks();
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL reclaim = gExclusiveBeforeResignActive && !FBSessionExclusive(AVAudioSession.sharedInstance);
    if (reclaim) gResumeExclusiveIntentUntil = now + 2.0;
    FBLog(@"APP didBecomeActive reclaimExclusive=%d pip=%d", (int)reclaim, (int)gPiPHoldingAudio.load());
    gExclusiveBeforeResignActive = false;
    gEnteredBackgroundAfterResign = false;
}

static BOOL FBInterestingControllerName(NSString *name) {
    if (name.length == 0) return NO;
    NSArray<NSString *> *needles = @[
        @"Video", @"Reel", @"Short", @"Story", @"Stories",
        @"Feed", @"Home", @"Watch", @"Media", @"Player"
    ];
    for (NSString *needle in needles) {
        if ([name rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}


static void FBReleaseOnNewsFeedReturn(NSString *reason) {
    FBStoryIntentClear(@"newsFeedReturn");
    gStoryVisibleSnapshot = false;
    FBClearMediaIntent();
    FBArmPostReleaseGuard(3.0);
    FBRestoreAmbientAndRelease(reason);
}

static void hVCViewDidAppear(UIViewController *vc, SEL cmd, BOOL animated) {
    oVCViewDidAppear(vc, cmd, animated);

    NSString *storyProbeName = NSStringFromClass([vc class]);
    if ([storyProbeName isEqualToString:@"FBSnacksViewerViewController"]) {
        BOOL playbackBeforeViewer = gStoryOpenPlaybackObserved.load();
        if (gStoryProbeViewer != vc) FBStoryIntentClear(@"newViewer");
        gStoryProbeViewer = vc;
        gStoryVisibleSnapshot = vc.viewIfLoaded.window != nil;
        if (playbackBeforeViewer) {
            gStoryAudioIntentActive = true;
            FBLog(@"STORY OPEN playbackBeforeViewer observed=YES");
        }
        gStoryOpenIntentUntil = 0.0;
        gStoryOpenPlaybackObserved = NO;
        // Opening a Story is explicit navigation; permit initial Playback if
        // Facebook is configured to start Stories with sound.
        // A muted Story normally requests Ambient and does not arm continuity.
        gStoryEntryIntentUntil = playbackBeforeViewer ? 0.0 : NSProcessInfo.processInfo.systemUptime + 5.0;
        FBLog(@"STORY INTENT entry window=5s");
    }
    NSString *name = NSStringFromClass([vc class]);

    if ([name isEqualToString:@"FBNewsFeedViewController"]) {
        NSString *parent = vc.parentViewController ? NSStringFromClass([vc.parentViewController class]) : @"(null)";
        NSString *presenting = vc.presentingViewController ? NSStringFromClass([vc.presentingViewController class]) : @"(null)";
        NSString *navTop = vc.navigationController.topViewController ? NSStringFromClass([vc.navigationController.topViewController class]) : @"(null)";
        FBLog(@"VC APPEAR class=%@ parent=%@ presenting=%@ navTop=%@ exclusive=%d",
              name, parent, presenting, navTop, (int)gAllowedExclusivePlayback.load());
        // A cold-start Home appearance is not a media exit. Inbound intent
        // may already be armed while the media destination is being resolved.
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        BOOL routing = (gInboundReelIntentUntil > now || gExternalDeepLinkIntentUntil > now) &&
                       !gMediaControllerAppearedAfterPlayback;
        if (!routing && (gAllowedExclusivePlayback || FBSessionExclusive(AVAudioSession.sharedInstance) || gMediaControllerAppearedAfterPlayback))
            FBReleaseOnNewsFeedReturn(@"FBNewsFeedViewController viewDidAppear");
        return;
    }

    if (!FBInterestingControllerName(name)) return;
    if (!gAllowedExclusivePlayback && !gIntentExclusive) return;

    gMediaControllerAppearedAfterPlayback = YES;

    NSString *parent = vc.parentViewController ? NSStringFromClass([vc.parentViewController class]) : @"(null)";
    NSString *presenting = vc.presentingViewController ? NSStringFromClass([vc.presentingViewController class]) : @"(null)";
    NSString *navTop = vc.navigationController.topViewController ? NSStringFromClass([vc.navigationController.topViewController class]) : @"(null)";

    FBLog(@"VC APPEAR class=%@ parent=%@ presenting=%@ navTop=%@ exclusive=YES",
          name, parent, presenting, navTop);
}

static void hVCViewDidDisappear(UIViewController *vc, SEL cmd, BOOL animated) {
    if (vc == gStoryProbeViewer) {
        if (vc.isBeingDismissed) {
            FBStoryIntentClear(@"viewerDismissed");
            gStoryProbeViewer = nil;
            gStoryVisibleSnapshot = false;
        }
    }
    oVCViewDidDisappear(vc, cmd, animated);
    (void)FBStoryViewerVisible();

    if (!gAllowedExclusivePlayback) return;

    NSString *name = NSStringFromClass([vc class]);
    if (!FBInterestingControllerName(name)) return;

    NSString *parent = vc.parentViewController ? NSStringFromClass([vc.parentViewController class]) : @"(null)";
    NSString *presenting = vc.presentingViewController ? NSStringFromClass([vc.presentingViewController class]) : @"(null)";
    NSString *navTop = vc.navigationController.topViewController ? NSStringFromClass([vc.navigationController.topViewController class]) : @"(null)";

    FBLog(@"VC DISAPPEAR class=%@ parent=%@ presenting=%@ navTop=%@ exclusive=YES",
          name, parent, presenting, navTop);
}

static void hStoryBucketViewDidDisappear(UIViewController *vc, SEL cmd, BOOL animated) {
    oStoryBucketViewDidDisappear(vc, cmd, animated);

    if (!gAllowedExclusivePlayback) return;

    // Switching between Story items only replaces media/container children.
    // The bucket viewer itself disappearing means the Story surface is closing.
    // Defer one run-loop turn so UIKit has finished the dismissal before releasing
    // Facebook's exclusive audio session and notifying background audio to resume.
    __weak UIViewController *weakVC = vc;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *strongVC = weakVC;
        if (!strongVC || !gAllowedExclusivePlayback) return;

        BOOL stillVisible = strongVC.viewIfLoaded.window != nil;
        BOOL beingDismissed = strongVC.isBeingDismissed ||
                              strongVC.navigationController.isBeingDismissed;
        BOOL detached = strongVC.presentingViewController == nil &&
                        strongVC.parentViewController == nil;

        FBLog(@"STORY BUCKET DISAPPEAR visible=%@ beingDismissed=%@ detached=%@",
              stillVisible ? @"YES" : @"NO",
              beingDismissed ? @"YES" : @"NO",
              detached ? @"YES" : @"NO");

        // A bucket may become detached while Facebook swaps Story internals.
        // Only an actual UIKit dismissal is authoritative enough to release audio.
        if (!stillVisible && beingDismissed) {
            FBReleaseOnNewsFeedReturn(@"FBSnacksBucketViewController dismissed");
        }
    });
}

static void FBHook(Class cls, SEL sel, IMP replacement, IMP *original) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    MSHookMessageEx(cls, sel, replacement, original);
}

static void FBInstallLateHooks(void) {
    Class storyBucketClass = objc_getClass("FBSnacksBucketViewController");
    if (storyBucketClass && !oStoryBucketViewDidDisappear)
        FBHook(storyBucketClass, @selector(viewDidDisappear:),
               (IMP)hStoryBucketViewDidDisappear, (IMP *)&oStoryBucketViewDidDisappear);
    Class delegateClass = objc_getClass("FBBaseAppDelegate");
    if (!delegateClass) return;
    if (!oContinueUserActivity)
        FBHook(delegateClass, @selector(application:continueUserActivity:restorationHandler:),
               (IMP)hContinueUserActivity, (IMP *)&oContinueUserActivity);
    if (!oOpenURLWithOptions)
        FBHook(delegateClass, @selector(application:openURL:options:),
               (IMP)hOpenURLWithOptions, (IMP *)&oOpenURLWithOptions);
}
__attribute__((constructor))
static void InitFBAudioFix(void) {
    @autoreleasepool {
        // Diagnostic probe: shareable Documents/FBAudioFix-Diagnostic.log.
        gFBDiagnosticQueue = dispatch_queue_create("com.ttlongdl.fbaudiofix.diagnostic", DISPATCH_QUEUE_SERIAL);
        NSString *documents = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        [NSFileManager.defaultManager createDirectoryAtPath:documents
                                withIntermediateDirectories:YES attributes:nil error:nil];
        gFBDiagnosticPath = [documents stringByAppendingPathComponent:@"FBAudioFix-Diagnostic.log"];
        FBLog(@"DIAGNOSTIC START version=0.3.21-audio-policy pid=%d fb=%@", getpid(), NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"]);

        gTouchStarts = [NSMapTable weakToStrongObjectsMapTable];
        gTouchStartTimes = [NSMapTable weakToStrongObjectsMapTable];

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:FBPExternalDeepLinkNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            FBExternalDeepLinkDidOpen(note);
        }];
        [nc addObserverForName:UIApplicationWillResignActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            FBWillResignActive(note);
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            FBDidEnterBackground(note);
        }];
        [nc addObserverForName:UIApplicationWillEnterForegroundNotification
                         object:nil
                          queue:NSOperationQueue.mainQueue
                     usingBlock:^(NSNotification *note) {
             FBWillEnterForeground(note);
         }];
        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                         object:nil queue:NSOperationQueue.mainQueue
                     usingBlock:^(__unused NSNotification *note) {
             FBInstallLateHooks();
         }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
            FBDidBecomeActive(note);
        }];

        Class appClass = objc_getClass("UIApplication");
        if (appClass) {
            FBHook(appClass, @selector(sendEvent:),
                   (IMP)hSendEvent, (IMP *)&oSendEvent);
        }

        Class vcClass = objc_getClass("UIViewController");
        if (vcClass) {
            FBHook(vcClass, @selector(viewDidAppear:),
                   (IMP)hVCViewDidAppear, (IMP *)&oVCViewDidAppear);
            FBHook(vcClass, @selector(viewDidDisappear:),
                   (IMP)hVCViewDidDisappear, (IMP *)&oVCViewDidDisappear);
        }

        FBInstallLateHooks();

        Class audioClass = objc_getClass("AVAudioSession");
        if (!audioClass) return;

        FBHook(audioClass, @selector(setCategory:error:),
               (IMP)hCategoryError, (IMP *)&oCategoryError);
        FBHook(audioClass, @selector(setCategory:withOptions:error:),
               (IMP)hCategoryOptions, (IMP *)&oCategoryOptions);
        FBHook(audioClass, @selector(setCategory:mode:options:error:),
               (IMP)hCategoryModeOptions, (IMP *)&oCategoryModeOptions);
        FBHook(audioClass, @selector(setCategory:mode:routeSharingPolicy:options:error:),
               (IMP)hCategoryModeRouteOptions, (IMP *)&oCategoryModeRouteOptions);
    }
}
