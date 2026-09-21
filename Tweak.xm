#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP originalButtonSetTitle;
static IMP originalLabelSetText;
static IMP originalStartHeartbeat;
static const void *FemBabeExpiryTimer = &FemBabeExpiryTimer;

static UIColor *FemBabePurple(void) {
    return [UIColor colorWithRed:0.59 green:0.22 blue:0.91 alpha:1.0];
}

static NSString *FemBabeTitle(NSString *title) {
    if ([title isEqualToString:@"UF"]) return @"FB";
    if ([title hasPrefix:@"UFATM APP"]) {
        title = [@"FemBabeCam" stringByAppendingString:[title substringFromIndex:9]];
    }
    if ([title isEqualToString:@"FemBabeCam  v0.0.2-52"]) return @"FemBabeCam  v1.2.0";
    return title;
}

static void brandedSetTitle(UIButton *button, SEL command, NSString *title, UIControlState state) {
    NSString *brandedTitle = FemBabeTitle(title);
    ((void (*)(id, SEL, NSString *, UIControlState))originalButtonSetTitle)(button, command, brandedTitle, state);
    if ([title isEqualToString:@"UF"]) {
        button.backgroundColor = FemBabePurple();
    }
}

static void brandExistingViews(UIView *view) {
    if ([view isKindOfClass:[UIButton class]]) {
        UIButton *button = (UIButton *)view;
        NSString *title = [button titleForState:UIControlStateNormal];
        if ([title isEqualToString:@"UF"]) {
            [button setTitle:@"FB" forState:UIControlStateNormal];
            button.backgroundColor = FemBabePurple();
        }
    } else if ([view isKindOfClass:[UILabel class]]) {
        UILabel *label = (UILabel *)view;
        NSString *title = FemBabeTitle(label.text);
        if (title != label.text) label.text = title;
    }

    for (UIView *subview in view.subviews) {
        brandExistingViews(subview);
    }
}

static void brandedSetText(UILabel *label, SEL command, NSString *text) {
    ((void (*)(id, SEL, NSString *))originalLabelSetText)(label, command, FemBabeTitle(text));
}

typedef NSString *(*FemBabeSessionExpirationFunction)(void);

static NSString *FemBabeSessionExpiration(void) {
    static FemBabeSessionExpirationFunction function;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        function = (FemBabeSessionExpirationFunction)dlsym(RTLD_DEFAULT, "vcam_auth_session_exp");
    });
    return function ? function() : nil;
}

static void FemBabeExpireSession(UIViewController *controller, NSString *expectedExpiration) {
    NSString *currentExpiration = FemBabeSessionExpiration();
    if (!currentExpiration || ![currentExpiration isEqualToString:expectedExpiration]) return;
    if (controller && [controller respondsToSelector:@selector(logout:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, @selector(logout:), nil);
        return;
    }

    void (*logoutFunction)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "vcam_auth_logout");
    if (logoutFunction) logoutFunction();
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"shareInstance");
    if (engineClass && [engineClass respondsToSelector:singletonSelector]) {
        id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
        if ([engine respondsToSelector:@selector(setLive:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, @selector(setLive:), NO);
        }
        if ([engine respondsToSelector:@selector(setFloatWindow:)]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, @selector(setFloatWindow:), NO);
        }
    }
}

static void FemBabeScheduleExpiry(UIViewController *controller) {
    NSTimer *oldTimer = objc_getAssociatedObject(controller, FemBabeExpiryTimer);
    [oldTimer invalidate];
    objc_setAssociatedObject(controller, FemBabeExpiryTimer, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    NSString *expirationText = [FemBabeSessionExpiration() copy];
    if (!expirationText.length || ![controller respondsToSelector:@selector(parseSessionExp:)]) return;
    NSDate *expiration = ((id (*)(id, SEL, id))objc_msgSend)(controller, @selector(parseSessionExp:), expirationText);
    if (![expiration isKindOfClass:NSDate.class]) return;

    NSTimeInterval delay = expiration.timeIntervalSinceNow;
    __weak UIViewController *weakController = controller;
    void (^expire)(void) = ^{
        FemBabeExpireSession(weakController, expirationText);
    };
    if (delay <= 0) {
        dispatch_async(dispatch_get_main_queue(), expire);
        return;
    }

    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(__unused NSTimer *firedTimer) {
        expire();
    }];
    objc_setAssociatedObject(controller, FemBabeExpiryTimer, timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void brandedStartHeartbeat(UIViewController *controller, SEL command) {
    ((void (*)(id, SEL))originalStartHeartbeat)(controller, command);
    FemBabeScheduleExpiry(controller);
}

static BOOL installExpiryHook(void) {
    static BOOL installed;
    if (installed) return YES;
    Class controllerClass = NSClassFromString(@"iMswGsfawYfewewUfdsmn");
    Method method = class_getInstanceMethod(controllerClass, @selector(startHeartbeat));
    if (!method) return NO;
    originalStartHeartbeat = method_setImplementation(method, (IMP)brandedStartHeartbeat);
    installed = originalStartHeartbeat != NULL;
    return installed;
}

static void installExpiryHookWhenReady(NSUInteger attempt) {
    if (installExpiryHook() || attempt >= 40) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        installExpiryHookWhenReady(attempt + 1);
    });
}

static void brandExistingWindows(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            brandExistingViews(window);
        }
    }
}

__attribute__((constructor)) static void initializeBranding(void) {
    @autoreleasepool {
        Method buttonMethod = class_getInstanceMethod(UIButton.class, @selector(setTitle:forState:));
        originalButtonSetTitle = method_setImplementation(buttonMethod, (IMP)brandedSetTitle);

        Method labelMethod = class_getInstanceMethod(UILabel.class, @selector(setText:));
        originalLabelSetText = method_setImplementation(labelMethod, (IMP)brandedSetText);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            installExpiryHookWhenReady(0);
            brandExistingWindows();
        });
    }
}
