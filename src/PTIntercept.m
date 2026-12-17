// PTIntercept.m — watch-URL interception for ProTube NativePlayer+EQ.
// Pure ObjC+C, ARC, iOS 16.4+. No substrate: plain runtime method replacement.
//
// Two nets (v1.0.2 — crash-surface reduction):
//   1. -[WKWebView loadRequest:] replacement — programmatic loads. Only
//      youtube/youtu.be URLs are evaluated; everything else chains to the
//      original IMP immediately, untouched and unlogged.
//   2. SPA fallback (PT_FLAG_SPA): a JS route observer installed as a
//      WKUserScript (document-end, main frame) from the swizzled inits,
//      reporting pushState/replaceState/popstate URL changes through a
//      script message handler. The observer bails out entirely on
//      google.com hosts so auth pages run none of our JS.
// REMOVED in v1.0.2 after SIGSEGVs on device right after delegate log
// lines (external-link chain + accounts.google.com/ServiceLogin):
// navigation-delegate decidePolicy/didFinish class swizzles,
// setNavigationDelegate: swizzle, KVO on WKWebView.URL, and the
// WKWebView dealloc swizzle (only needed for KVO removal). The JS net
// caught every watch navigation the delegate net did, so nothing is lost.
//
// Matched: youtube.com/watch?v=ID (any *.youtube.com subdomain) and
// youtu.be/ID. Deliberately NOT matched (stay in web): /live/, /shorts/,
// /embed/, everything else. Live/shorts in the native player are out of
// scope for v1 and must pass through untouched.
// No bundle ID is hardcoded anywhere.
#import "PTCommon.h"
#import "PTDiagnostics.h"
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ---------------------------------------------------------------- matching

static BOOL PTIsValidVideoID(NSString *candidate) {
    if (candidate.length < 6 || candidate.length > 20) return NO;
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    });
    return [candidate rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

// Returns the videoID if this URL should be intercepted, else nil.
static NSString *PTVideoIDFromURL(NSURL *url) {
    if (!url) return nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
    NSString *host = url.host.lowercaseString;
    if (!host) return nil;
    // Exact/suffix host match (not substring): "evil-youtube.com" must not match.
    BOOL isYouTube = [host isEqualToString:@"youtube.com"] ||
                     [host hasSuffix:@".youtube.com"];
    BOOL isShortHost = [host isEqualToString:@"youtu.be"] ||
                       [host hasSuffix:@".youtu.be"];
    NSString *path = url.path ?: @"";

    if (isShortHost) {
        // youtu.be/VIDEOID — first path component is the ID.
        NSArray<NSString *> *parts = [path componentsSeparatedByString:@"/"];
        for (NSString *part in parts) {
            if (!part.length) continue;
            if ([part isEqualToString:@"live"] || [part isEqualToString:@"shorts"] ||
                [part isEqualToString:@"watch"]) return nil;
            return PTIsValidVideoID(part) ? part : nil;
        }
        return nil;
    }
    if (!isYouTube) return nil;
    // /live/ID and /shorts/ID stay in the web view (explicit pass-through),
    // as do /embed/, /channel/, /results, etc. Only /watch intercepts.
    if (![path isEqualToString:@"/watch"] && ![path isEqualToString:@"/watch/"]) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithURL:url
                                             resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *item in components.queryItems) {
        if ([item.name isEqualToString:@"v"] && PTIsValidVideoID(item.value)) {
            return item.value;
        }
    }
    return nil;
}

static BOOL PTIsYouTubeHost(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"youtube.com"] || [host hasSuffix:@".youtube.com"] ||
           [host isEqualToString:@"youtu.be"] || [host hasSuffix:@".youtu.be"];
}

// Auth pages are completely hands-off (sign-in crash on device 2026-12-16:
// accounts.google.com/ServiceLogin loaded, app died ~2s later). No delegate
// evaluation, no JS injection, no KVO/js-route handling beyond one log line.
static BOOL PTIsAuthURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    if (!host) return NO;
    NSString *path = url.path.lowercaseString ?: @"";
    if ([host isEqualToString:@"accounts.google.com"] ||
        [host isEqualToString:@"accounts.youtube.com"] ||
        [host isEqualToString:@"consent.youtube.com"] ||
        [host hasSuffix:@".google.com"] ||
        [host isEqualToString:@"google.com"])
        return YES;
    if (([host isEqualToString:@"youtube.com"] || [host hasSuffix:@".youtube.com"]) &&
        ([path hasPrefix:@"/signin"] || [path hasPrefix:@"/accounts"] ||
         [path hasPrefix:@"/o/oauth2"] || [path hasPrefix:@"/oauth"] ||
         [path containsString:@"servicelogin"]))
        return YES;
    return NO;
}

// Log an evaluated URL: host + path + videoID only, never query strings
// (they can carry tokens) and never signed stream URLs.
static void PTLogEvaluation(NSString *source, NSURL *url, NSString *videoID) {
    [PTDiagnostics log:@"intercept %@ %@ host=%@ path=%@ videoID=%@",
     videoID ? @"MATCH" : @"miss", source,
     url.host ?: @"(none)", url.path ?: @"(none)", videoID ?: @"-"];
}

// ------------------------------------------------------------ presentation

static NSString *PTLastPresentedVideoID;
static NSDate *PTLastPresentedDate;
static BOOL PTPresentationInFlight;

static UIViewController *PTTopmostViewController(void) {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive &&
            keyWindow) continue;
        for (UIWindow *window in [(UIWindowScene *)scene windows]) {
            if (window.isKeyWindow) { keyWindow = window; break; }
            if (!keyWindow && !window.hidden) keyWindow = window;
        }
        if (keyWindow.isKeyWindow) break;
    }
    UIViewController *vc = keyWindow.rootViewController;
    while (vc) {
        if (vc.presentedViewController) {
            vc = vc.presentedViewController;
        } else if ([vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *visible = [(UINavigationController *)vc visibleViewController];
            if (!visible || visible == vc) break;
            vc = visible;
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            UIViewController *selected = [(UITabBarController *)vc selectedViewController];
            if (!selected || selected == vc) break;
            vc = selected;
        } else {
            break;
        }
    }
    return vc;
}

// Main-queue only (hops if needed). Debounces repeat hits for the same
// video (the three nets can all fire for one navigation) and refuses to
// stack a second player.
static void PTPresentPlayer(NSString *videoID, NSString *source) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ PTPresentPlayer(videoID, source); });
        return;
    }
    NSDate *now = [NSDate date];
    if ([videoID isEqualToString:PTLastPresentedVideoID] &&
        [now timeIntervalSinceDate:PTLastPresentedDate] < 3.0) {
        [PTDiagnostics log:@"intercept debounced videoID=%@ source=%@", videoID, source];
        return;
    }
    if (PTPresentationInFlight) {
        [PTDiagnostics log:@"intercept skipped (presentation in flight) videoID=%@", videoID];
        return;
    }
    UIViewController *top = PTTopmostViewController();
    if (!top) {
        [PTDiagnostics log:@"intercept no topmost VC; dropping videoID=%@", videoID];
        return;
    }
    if ([top isKindOfClass:[PTPlayerViewController class]]) {
        [PTDiagnostics log:@"intercept player already presented; dropping videoID=%@", videoID];
        return;
    }
    if ([top isKindOfClass:[UIAlertController class]] && top.presentingViewController) {
        top = top.presentingViewController; // can't present from an alert
    }
    PTLastPresentedVideoID = [videoID copy];
    PTLastPresentedDate = now;
    PTPresentationInFlight = YES;
    PTPlayerViewController *player = [[PTPlayerViewController alloc] initWithVideoID:videoID];
    player.modalPresentationStyle = UIModalPresentationFullScreen;
    [PTDiagnostics log:@"intercept presenting player videoID=%@ source=%@", videoID, source];
    [top presentViewController:player animated:YES completion:^{
        PTPresentationInFlight = NO;
    }];
}

// Evaluate a candidate URL from any net. Returns YES if intercepted.
static BOOL PTEvaluateURL(NSURL *url, NSString *source, BOOL logMiss) {
    if (!PT_FLAG_INTERCEPT) return NO;
    if (PTIsAuthURL(url)) {
        [PTDiagnostics log:@"intercept auth-excluded %@ host=%@ path=%@",
         source, url.host ?: @"(none)", url.path ?: @"(none)"];
        return NO;
    }
    NSString *videoID = PTVideoIDFromURL(url);
    if (videoID || logMiss) PTLogEvaluation(source, url, videoID);
    if (!videoID) return NO;
    PTPresentPlayer(videoID, source);
    return YES;
}

// ------------------------------------------------- method replacement core

// Install newIMP for sel on cls (adding an override if sel is only inherited,
// replacing if defined directly on cls — never mutating a superclass).
// Returns the previous IMP (inherited or direct), or NULL if sel is not
// implemented anywhere in the hierarchy.
static IMP PTReplaceMethod(Class cls, SEL sel, IMP newIMP, const char *types) {
    Method existing = class_getInstanceMethod(cls, sel);
    IMP previous = existing ? method_getImplementation(existing) : NULL;
    if (!types && existing) types = method_getTypeEncoding(existing);
    if (!types) return NULL;
    if (!class_addMethod(cls, sel, newIMP, types)) {
        class_replaceMethod(cls, sel, newIMP, types);
    }
    return previous;
}

// ------------------------------------------------------- WKWebView hooks

static IMP PTOrigLoadRequest;
static IMP PTOrigInitFrameConfig;
static IMP PTOrigInitCoder;

// SPA net: ptRoute script messages from the user-script route observer.
// Singleton; holds no strong reference to any webview.
@interface PTURLObserver : NSObject <WKScriptMessageHandler>
+ (instancetype)shared;
@end

@implementation PTURLObserver

+ (instancetype)shared {
    static PTURLObserver *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[PTURLObserver alloc] init]; });
    return instance;
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (!PT_FLAG_SPA) return;
    NSString *href = [message.body isKindOfClass:[NSString class]] ? message.body : nil;
    NSURL *url = href.length ? [NSURL URLWithString:href] : nil;
    if (!url || !PTIsYouTubeHost(url)) return; // only YouTube routes matter
    if (PTEvaluateURL(url, @"js-route", YES)) {
        [message.webView stopLoading]; // halt web watch page behind player
    }
}

@end

// Route observer user script. Bails on google.com (auth) hosts so sign-in
// pages run none of our JS. Reports current URL once at document-end plus
// every pushState/replaceState/popstate change and a 1s poll fallback.
static NSString *const kPTRouteObserverJS =
    @"(function(){"
    @"if(/(^|\\.)google\\.com$/.test(location.hostname))return;"
    @"if(window.__ptRouteObserver)return;window.__ptRouteObserver=true;"
    @"var last='';"
    @"function notify(){if(location.href!==last){last=location.href;"
    @"try{window.webkit.messageHandlers.ptRoute.postMessage(location.href);}catch(e){}}}"
    @"var ps=history.pushState,rs=history.replaceState;"
    @"history.pushState=function(){ps.apply(this,arguments);notify();};"
    @"history.replaceState=function(){rs.apply(this,arguments);notify();};"
    @"window.addEventListener('popstate',notify);"
    @"setInterval(notify,1000);notify();})();";

// Register handler + user script on a configuration BEFORE init copies it.
// Configurations/userContentControllers may be shared across webviews:
// dedupe by scanning existing user scripts for our marker, and catch the
// duplicate-handler exception.
static void PTAddRouteObserver(WKWebViewConfiguration *configuration) {
    if (!configuration || !PT_FLAG_SPA) return;
    WKUserContentController *ucc = configuration.userContentController;
    if (!ucc) return;
    @try {
        [ucc addScriptMessageHandler:[PTURLObserver shared] name:@"ptRoute"];
    } @catch (NSException *e) {
        // Already registered on this controller; fine.
    }
    for (WKUserScript *script in ucc.userScripts) {
        if ([script.source containsString:@"__ptRouteObserver"]) return;
    }
    WKUserScript *script = [[WKUserScript alloc]
        initWithSource:kPTRouteObserverJS
         injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
      forMainFrameOnly:YES];
    [ucc addUserScript:script];
}

static WKNavigation *PTLoadRequest(id self, SEL _cmd, NSURLRequest *request) {
    NSURL *url = request.URL;
    // Absolute minimum for non-YouTube: chain original immediately.
    if (url && PTIsYouTubeHost(url) && PTEvaluateURL(url, @"loadRequest", YES)) {
        return nil; // intercepted: do not load the watch page
    }
    return ((WKNavigation * (*)(id, SEL, NSURLRequest *))PTOrigLoadRequest)
        (self, _cmd, request);
}

static id PTInitFrameConfig(id self, SEL _cmd, CGRect frame,
                            WKWebViewConfiguration *configuration) {
    // Observer must be on the configuration BEFORE init copies it.
    PTAddRouteObserver(configuration);
    return ((id (*)(id, SEL, CGRect, WKWebViewConfiguration *))PTOrigInitFrameConfig)
        (self, _cmd, frame, configuration);
}

static id PTInitCoder(id self, SEL _cmd, NSCoder *coder) {
    id webView = ((id (*)(id, SEL, NSCoder *))PTOrigInitCoder)(self, _cmd, coder);
    if (webView) {
        // Configuration already copied; shared userContentController means
        // the observer usually still takes effect for future navigations.
        PTAddRouteObserver([(WKWebView *)webView configuration]);
    }
    return webView;
}

static void PTInstallInterceptHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [WKWebView class];
        PTOrigLoadRequest = PTReplaceMethod(cls, @selector(loadRequest:),
                                            (IMP)PTLoadRequest, NULL);
        PTOrigInitFrameConfig = PTReplaceMethod(cls, @selector(initWithFrame:configuration:),
                                                (IMP)PTInitFrameConfig, NULL);
        PTOrigInitCoder = PTReplaceMethod(cls, @selector(initWithCoder:),
                                          (IMP)PTInitCoder, NULL);
        [PTDiagnostics log:@"intercept hooks installed loadRequest=%d "
         "initFrameConfig=%d initCoder=%d (no delegate/KVO/dealloc swizzles)",
         PTOrigLoadRequest != NULL, PTOrigInitFrameConfig != NULL,
         PTOrigInitCoder != NULL];
    });
}

// ------------------------------------------------------------------ entry

static id PTLaunchObserverToken;

__attribute__((constructor))
static void PTInterceptConstructor(void) {
    // Crash handler first (pointer swap only; no file IO until a crash or
    // the first log line). Defer everything else until the app has launched
    // so UIKit/WebKit classes are fully registered.
    [PTDiagnostics installCrashHandler];
    PTLaunchObserverToken = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        [PTDiagnostics log:@"dylib init version=%@ intercept=%d spa=%d eq=%d pip=%d "
         "captions=%d background=%d stripVP9=%d",
         PT_DYLIB_VERSION, PT_FLAG_INTERCEPT, PT_FLAG_SPA, PT_FLAG_EQ, PT_FLAG_PIP,
         PT_FLAG_CAPTIONS, PT_FLAG_BACKGROUND, PT_FLAG_STRIP_VP9];
        if (PT_FLAG_INTERCEPT) {
            PTInstallInterceptHooks();
        } else {
            [PTDiagnostics log:@"intercept disabled by flag; hooks not installed "
             "(relaunch required after enabling)"];
        }
        // One-shot: drop the observer so we don't retain the block forever.
        [[NSNotificationCenter defaultCenter] removeObserver:PTLaunchObserverToken];
        PTLaunchObserverToken = nil;
    }];
}
