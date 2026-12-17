// PTIntercept.m — watch-URL interception for ProTube NativePlayer+EQ.
// Pure ObjC+C, ARC, iOS 16.4+. No substrate: plain runtime method replacement.
//
// Three nets, because no single one catches every navigation style:
//   1. -[WKWebView loadRequest:] replacement — programmatic loads.
//   2. Navigation-delegate class replacement — link clicks etc. Delegates are
//      app objects, so when the app calls setNavigationDelegate: we replace
//      webView:decidePolicyForNavigationAction:decisionHandler: (and
//      webView:didFinishNavigation:) ON THE DELEGATE'S CLASS, once per class,
//      chaining to the original IMP for everything we don't intercept. If the
//      delegate doesn't implement a method at all, we install ours and allow
//      non-matching navigations ourselves.
//   3. SPA fallback (PT_FLAG_SPA): KVO on WKWebView.URL (registered from the
//      swizzled init) plus a JS route observer injected after
//      didFinishNavigation that reports pushState/replaceState/popstate URL
//      changes through a script message handler. SPA navigations often fire
//      neither loadRequest: nor decidePolicy, hence this net.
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
// implemented anywhere in the hierarchy; in that case `types` must be
// supplied so the method can be added fresh.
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

// ------------------------------------------- navigation-delegate class hook
//
// Original IMPs per delegate class, keyed by class pointer. Value is an
// NSValue-wrapped IMP, or NSNull when the delegate never implemented the
// method (our hook then supplies the default behaviour itself).
static NSMutableDictionary *PTDecidePolicyOriginals(void) {
    static NSMutableDictionary *dict;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dict = [NSMutableDictionary dictionary]; });
    return dict;
}
static NSMutableDictionary *PTDidFinishOriginals(void) {
    static NSMutableDictionary *dict;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dict = [NSMutableDictionary dictionary]; });
    return dict;
}
static NSMutableSet *PTSwizzledDelegateClasses(void) {
    static NSMutableSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSMutableSet set]; });
    return set;
}

// Walk the class hierarchy: the stored original for the nearest swizzled
// class wins (handles subclass instances of a swizzled delegate class).
static IMP PTLookupOriginal(NSDictionary *dict, id object) {
    @synchronized (dict) {
        for (Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls)) {
            id value = dict[[NSValue valueWithPointer:(__bridge void *)cls]];
            if (value) {
                return value == [NSNull null] ? NULL : (IMP)[value pointerValue];
            }
        }
    }
    return NULL;
}

static void PTStoreOriginal(NSMutableDictionary *dict, Class cls, IMP imp) {
    @synchronized (dict) {
        dict[[NSValue valueWithPointer:(__bridge void *)cls]] =
            imp ? [NSValue valueWithPointer:(void *)imp] : [NSNull null];
    }
}

// If a superclass was swizzled first, class_getInstanceMethod on the subclass
// returns OUR hook IMP as the "original" — storing that would recurse.
// Resolve through to the superclass's stored original instead.
static IMP PTResolveOriginal(NSDictionary *dict, Class cls, IMP candidate, IMP hookIMP) {
    if (!candidate || candidate != hookIMP) return candidate;
    @synchronized (dict) {
        for (Class c = class_getSuperclass(cls); c; c = class_getSuperclass(c)) {
            id value = dict[[NSValue valueWithPointer:(__bridge void *)c]];
            if (value) return value == [NSNull null] ? NULL : (IMP)[value pointerValue];
        }
    }
    return NULL;
}

// JS route observer injected after didFinishNavigation (SPA net). Reports
// location changes to the ptRoute script message handler registered at
// webview creation. Idempotent per page via the __ptRouteObserver guard.
static NSString *const kPTRouteObserverJS =
    @"(function(){if(window.__ptRouteObserver)return;window.__ptRouteObserver=true;"
    @"var last=location.href;"
    @"function notify(){if(location.href!==last){last=location.href;"
    @"try{window.webkit.messageHandlers.ptRoute.postMessage(location.href);}catch(e){}}}"
    @"var ps=history.pushState,rs=history.replaceState;"
    @"history.pushState=function(){ps.apply(this,arguments);notify();};"
    @"history.replaceState=function(){rs.apply(this,arguments);notify();};"
    @"window.addEventListener('popstate',notify);"
    @"setInterval(notify,1000);})();";

// Hook implementations. These run with `self` = the app's delegate object;
// they must not touch ivars. Originals are recovered per-class above.
@interface PTDelegateHookImpl : NSObject <WKNavigationDelegate>
@end

@implementation PTDelegateHookImpl

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = navigationAction.request.URL;
    // targetFrame is nil for new-window navigations (target=_blank): treat
    // those as main-frame intent so watch links still intercept.
    BOOL isMainFrame = !navigationAction.targetFrame ||
                       navigationAction.targetFrame.isMainFrame;
    // decisionHandler must be called exactly once: by us on intercept or
    // when there is no original, otherwise by the original implementation.
    if (isMainFrame && PTEvaluateURL(url, @"delegate", YES)) {
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    if (!isMainFrame && PTIsYouTubeHost(url)) {
        PTLogEvaluation(@"delegate-subframe", url, nil);
    }
    IMP original = PTLookupOriginal(PTDecidePolicyOriginals(), self);
    if (original) {
        ((void (*)(id, SEL, WKWebView *, WKNavigationAction *,
                   void (^)(WKNavigationActionPolicy)))original)
            (self, _cmd, webView, navigationAction, decisionHandler);
    } else {
        decisionHandler(WKNavigationActionPolicyAllow);
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    IMP original = PTLookupOriginal(PTDidFinishOriginals(), self);
    if (original) {
        ((void (*)(id, SEL, WKWebView *, WKNavigation *))original)
            (self, _cmd, webView, navigation);
    }
    if (PT_FLAG_SPA && PT_FLAG_INTERCEPT && !PTIsAuthURL(webView.URL)) {
        [webView evaluateJavaScript:kPTRouteObserverJS
                  completionHandler:^(id _Nullable result, NSError * _Nullable error) {
            if (error) {
                [PTDiagnostics log:@"spa JS observer inject failed code=%ld %@",
                 (long)error.code, error.localizedDescription];
            }
        }];
    }
}

@end

// Replace the two delegate methods on this exact class, once per class.
static void PTSwizzleDelegateClass(Class cls) {
    if (!cls) return;
    NSMutableSet *done = PTSwizzledDelegateClasses();
    NSValue *key = [NSValue valueWithPointer:(__bridge void *)cls];
    @synchronized (done) {
        if ([done containsObject:key]) return;
        [done addObject:key];
    }
    SEL decideSel = @selector(webView:decidePolicyForNavigationAction:decisionHandler:);
    SEL finishSel = @selector(webView:didFinishNavigation:);
    Method decideHook = class_getInstanceMethod([PTDelegateHookImpl class], decideSel);
    Method finishHook = class_getInstanceMethod([PTDelegateHookImpl class], finishSel);
    IMP decideHookIMP = method_getImplementation(decideHook);
    IMP finishHookIMP = method_getImplementation(finishHook);

    IMP decideOriginal = PTReplaceMethod(cls, decideSel, decideHookIMP,
                                         method_getTypeEncoding(decideHook));
    decideOriginal = PTResolveOriginal(PTDecidePolicyOriginals(), cls,
                                       decideOriginal, decideHookIMP);
    PTStoreOriginal(PTDecidePolicyOriginals(), cls, decideOriginal);

    IMP finishOriginal = PTReplaceMethod(cls, finishSel, finishHookIMP,
                                         method_getTypeEncoding(finishHook));
    finishOriginal = PTResolveOriginal(PTDidFinishOriginals(), cls,
                                       finishOriginal, finishHookIMP);
    PTStoreOriginal(PTDidFinishOriginals(), cls, finishOriginal);

    [PTDiagnostics log:@"intercept delegate class hooked: %@ (decideOriginal=%d finishOriginal=%d)",
     NSStringFromClass(cls), decideOriginal != NULL, finishOriginal != NULL];
}

// ------------------------------------------------------- WKWebView hooks

static IMP PTOrigLoadRequest;
static IMP PTOrigSetNavigationDelegate;
static IMP PTOrigInitFrameConfig;
static IMP PTOrigInitCoder;
static IMP PTOrigDealloc;
static BOOL PTDeallocDefinedOnWKWebView;

static char kPTKVORegisteredKey;
static char kPTKVOContext;

// SPA net observer: KVO on WKWebView.URL + ptRoute script messages.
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

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != &kPTKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if (!PT_FLAG_SPA) return;
    WKWebView *webView = (WKWebView *)object;
    NSURL *url = webView.URL;
    if (PTEvaluateURL(url, @"kvo", PTIsYouTubeHost(url))) {
        [webView stopLoading]; // halt the web watch page behind our player
    }
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (!PT_FLAG_SPA) return;
    NSString *href = [message.body isKindOfClass:[NSString class]] ? message.body : nil;
    NSURL *url = href.length ? [NSURL URLWithString:href] : nil;
    if (!url) return;
    if (PTEvaluateURL(url, @"js-route", PTIsYouTubeHost(url))) {
        [message.webView stopLoading];
    }
}

@end

// Register the ptRoute handler on a configuration. Mutates the caller's
// configuration object (shared userContentController) — pragmatic and
// name-namespaced; a duplicate registration throws and is caught, which
// also covers configurations reused across webviews.
static void PTAddRouteHandler(WKWebViewConfiguration *configuration) {
    if (!configuration) return;
    @try {
        [configuration.userContentController
            addScriptMessageHandler:[PTURLObserver shared] name:@"ptRoute"];
    } @catch (NSException *e) {
        [PTDiagnostics log:@"spa route handler registration skipped: %@", e.name];
    }
}

static void PTRegisterKVO(WKWebView *webView) {
    if (!webView) return;
    if (objc_getAssociatedObject(webView, &kPTKVORegisteredKey)) return;
    objc_setAssociatedObject(webView, &kPTKVORegisteredKey, @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [webView addObserver:[PTURLObserver shared] forKeyPath:@"URL"
                 options:NSKeyValueObservingOptionNew context:&kPTKVOContext];
}

static WKNavigation *PTLoadRequest(id self, SEL _cmd, NSURLRequest *request) {
    if (PTEvaluateURL(request.URL, @"loadRequest", YES)) {
        return nil; // intercepted: do not load the watch page
    }
    return ((WKNavigation * (*)(id, SEL, NSURLRequest *))PTOrigLoadRequest)
        (self, _cmd, request);
}

static void PTSetNavigationDelegate(id self, SEL _cmd, id<WKNavigationDelegate> delegate) {
    // Hook the delegate's class regardless of the current flag value: the
    // hooks themselves honour PT_FLAG_INTERCEPT at evaluation time, so a
    // runtime flag flip works without re-setting the delegate.
    if (delegate) PTSwizzleDelegateClass([delegate class]);
    ((void (*)(id, SEL, id))PTOrigSetNavigationDelegate)(self, _cmd, delegate);
}

static id PTInitFrameConfig(id self, SEL _cmd, CGRect frame,
                            WKWebViewConfiguration *configuration) {
    // Handler must be on the configuration BEFORE init copies it.
    PTAddRouteHandler(configuration);
    id webView = ((id (*)(id, SEL, CGRect, WKWebViewConfiguration *))PTOrigInitFrameConfig)
        (self, _cmd, frame, configuration);
    PTRegisterKVO(webView);
    return webView;
}

static id PTInitCoder(id self, SEL _cmd, NSCoder *coder) {
    id webView = ((id (*)(id, SEL, NSCoder *))PTOrigInitCoder)(self, _cmd, coder);
    if (webView) {
        // Configuration already copied; adding the handler now usually still
        // takes effect via the shared userContentController, and KVO covers
        // SPA changes even if it doesn't.
        PTAddRouteHandler([(WKWebView *)webView configuration]);
        PTRegisterKVO(webView);
    }
    return webView;
}

// KVO observers must be removed before dealloc or KVO raises. Installed only
// on WKWebView itself (PTReplaceMethod never touches a superclass), chaining
// to the original dealloc IMP.
static void PTDealloc(id self, SEL _cmd) {
    if (objc_getAssociatedObject(self, &kPTKVORegisteredKey)) {
        objc_setAssociatedObject(self, &kPTKVORegisteredKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try {
            [self removeObserver:[PTURLObserver shared] forKeyPath:@"URL"
                         context:&kPTKVOContext];
        } @catch (NSException *e) {
            // Already removed; never block dealloc.
        }
    }
    if (PTDeallocDefinedOnWKWebView) {
        ((void (*)(id, SEL))PTOrigDealloc)(self, _cmd);
    } else {
        struct objc_super superInfo = {
            self, class_getSuperclass([WKWebView class])
        };
        ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)
            (&superInfo, _cmd);
    }
}

static void PTInstallInterceptHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = [WKWebView class];
        PTOrigLoadRequest = PTReplaceMethod(cls, @selector(loadRequest:),
                                            (IMP)PTLoadRequest, NULL);
        PTOrigSetNavigationDelegate = PTReplaceMethod(cls, @selector(setNavigationDelegate:),
                                                      (IMP)PTSetNavigationDelegate, NULL);
        PTOrigInitFrameConfig = PTReplaceMethod(cls, @selector(initWithFrame:configuration:),
                                                (IMP)PTInitFrameConfig, NULL);
        PTOrigInitCoder = PTReplaceMethod(cls, @selector(initWithCoder:),
                                          (IMP)PTInitCoder, NULL);
        {
            unsigned int count = 0;
            Method *methods = class_copyMethodList(cls, &count);
            for (unsigned int i = 0; i < count; i++)
                if (method_getName(methods[i]) == NSSelectorFromString(@"dealloc"))
                    PTDeallocDefinedOnWKWebView = YES;
            free(methods);
        }
        PTOrigDealloc = PTReplaceMethod(cls, NSSelectorFromString(@"dealloc"), (IMP)PTDealloc, NULL);
        [PTDiagnostics log:@"intercept hooks installed loadRequest=%d setDelegate=%d "
         "initFrameConfig=%d initCoder=%d dealloc=%d",
         PTOrigLoadRequest != NULL, PTOrigSetNavigationDelegate != NULL,
         PTOrigInitFrameConfig != NULL, PTOrigInitCoder != NULL,
         PTOrigDealloc != NULL];
        [PTDiagnostics log:@"intercept dealloc chain: wkOwnDealloc=%d (super-send otherwise)",
         PTDeallocDefinedOnWKWebView];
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
