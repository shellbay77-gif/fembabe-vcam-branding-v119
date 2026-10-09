#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <notify.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP originalButtonSetTitle;
static IMP originalLabelSetText;
static IMP originalStartHeartbeat;
static IMP originalSwitchLiveChanged;
static IMP originalLogout;
static IMP originalBuildLoginScreen;
static IMP originalTextFieldDidEndEditing;
static NSTimer *femBabeExpiryTimer;

static UIColor *FemBabePurple(void) {
    return [UIColor colorWithRed:0.59 green:0.22 blue:0.91 alpha:1.0];
}

static NSString *FemBabeTitle(NSString *title) {
    if ([title isEqualToString:@"UF"]) return @"FB";
    if ([title hasPrefix:@"UFATM APP"]) {
        title = [@"FemBabeCam" stringByAppendingString:[title substringFromIndex:9]];
    }
    if ([title isEqualToString:@"FemBabeCam  v0.0.2-52"]) return @"FemBabeCam  v1.2.1";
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

static void FemBabePublishLiveState(BOOL enabled) {
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"sharedInstance");
    SEL publishSelector = NSSelectorFromString(@"setLiveOverlayEnabled:");
    if (engineClass && [engineClass respondsToSelector:singletonSelector]) {
        id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
        if ([engine respondsToSelector:publishSelector]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, publishSelector, enabled);
            return;
        }
    }
    notify_post(enabled ? "com.x.obsvcamera.live.on" : "com.x.obsvcamera.live.off");
}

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
        FemBabePublishLiveState(NO);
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
    FemBabePublishLiveState(NO);
}

static NSDate *FemBabeParseExpiration(UIViewController *controller, NSString *text) {
    if (controller && [controller respondsToSelector:@selector(parseSessionExp:)]) {
        NSDate *date = ((id (*)(id, SEL, id))objc_msgSend)(controller, @selector(parseSessionExp:), text);
        if ([date isKindOfClass:NSDate.class]) return date;
    }
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [formatter dateFromString:text];
    if (date) return date;
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    return [formatter dateFromString:text];
}

static void FemBabeScheduleExpiry(UIViewController *controller, NSUInteger attempt) {
    NSString *expirationText = [FemBabeSessionExpiration() copy];
    if (!expirationText.length) {
        if (attempt < 40) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            FemBabeScheduleExpiry(controller, attempt + 1);
        });
        return;
    }
    NSDate *expiration = FemBabeParseExpiration(controller, expirationText);
    if (!expiration) return;

    [femBabeExpiryTimer invalidate];
    femBabeExpiryTimer = nil;

    NSTimeInterval delay = expiration.timeIntervalSinceNow;
    __weak UIViewController *weakController = controller;
    void (^expire)(void) = ^{
        FemBabeExpireSession(weakController, expirationText);
    };
    if (delay <= 0) {
        dispatch_async(dispatch_get_main_queue(), expire);
        return;
    }

    femBabeExpiryTimer = [[NSTimer alloc] initWithFireDate:expiration interval:0 repeats:NO block:^(__unused NSTimer *firedTimer) {
        expire();
    }];
    [[NSRunLoop mainRunLoop] addTimer:femBabeExpiryTimer forMode:NSRunLoopCommonModes];
}

static void brandedStartHeartbeat(UIViewController *controller, SEL command) {
    ((void (*)(id, SEL))originalStartHeartbeat)(controller, command);
    FemBabeScheduleExpiry(controller, 0);
}

static void brandedSwitchLiveChanged(id controller, SEL command, id sender) {
    BOOL enabled = [sender respondsToSelector:@selector(isOn)]
        ? ((BOOL (*)(id, SEL))objc_msgSend)(sender, @selector(isOn))
        : YES;
    ((void (*)(id, SEL, id))originalSwitchLiveChanged)(controller, command, sender);
    FemBabePublishLiveState(enabled);
}

static void brandedLogout(id controller, SEL command, id sender) {
    ((void (*)(id, SEL, id))originalLogout)(controller, command, sender);
    FemBabePublishLiveState(NO);
}

static void FemBabeCollectLoginFields(UIView *view, NSMutableArray<UITextField *> *fields) {
    if ([view isKindOfClass:UITextField.class]) [fields addObject:(UITextField *)view];
    for (UIView *child in view.subviews) FemBabeCollectLoginFields(child, fields);
}

static void FemBabeFillMatchingPassword(UIViewController *controller) {
    SEL usernameSelector = NSSelectorFromString(@"username");
    if (![controller respondsToSelector:usernameSelector] || !controller.isViewLoaded) return;
    NSMutableArray<UITextField *> *fields = [NSMutableArray new];
    FemBabeCollectLoginFields(controller.view, fields);
    UITextField *usernameField = nil;
    UITextField *passwordField = nil;
    NSUInteger usernameFieldCount = 0;
    NSUInteger secureFieldCount = 0;
    for (UITextField *field in fields) {
        if (field.secureTextEntry) {
            secureFieldCount++;
            passwordField = field;
        } else {
            usernameFieldCount++;
            usernameField = field;
        }
    }
    if (usernameFieldCount != 1 || secureFieldCount != 1 || passwordField.text.length) return;
    NSString *username = usernameField.text;
    if (!username.length) return;
    SEL passwordSelector = NSSelectorFromString(@"setPassword:");
    if (![controller respondsToSelector:passwordSelector]) return;
    passwordField.text = username;
    SEL setUsernameSelector = NSSelectorFromString(@"setUsername:");
    if ([controller respondsToSelector:setUsernameSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(controller, setUsernameSelector, username);
    }
    ((void (*)(id, SEL, id))objc_msgSend)(controller, passwordSelector, username);
}

static void brandedBuildLoginScreen(UIViewController *controller, SEL command,
                                    double y, double contentX, double contentW, BOOL zh) {
    ((void (*)(id, SEL, double, double, double, BOOL))originalBuildLoginScreen)(
        controller, command, y, contentX, contentW, zh);
    FemBabeFillMatchingPassword(controller);
}

static void brandedTextFieldDidEndEditing(UIViewController *controller, SEL command, UITextField *field) {
    ((void (*)(id, SEL, id))originalTextFieldDidEndEditing)(controller, command, field);
    if (!field.secureTextEntry) FemBabeFillMatchingPassword(controller);
}

static BOOL installLoginAutofillHooks(void) {
    static BOOL buildInstalled;
    static BOOL editingInstalled;
    Class controllerClass = NSClassFromString(@"iMswGsfawYfewewUfdsmn");
    if (!controllerClass) return NO;
    if (!buildInstalled) {
        Method method = class_getInstanceMethod(controllerClass,
            NSSelectorFromString(@"buildLoginScreenFromY:contentX:contentW:zh:"));
        if (method) {
            originalBuildLoginScreen = method_setImplementation(method, (IMP)brandedBuildLoginScreen);
            buildInstalled = originalBuildLoginScreen != NULL;
        }
    }
    if (!editingInstalled) {
        Method method = class_getInstanceMethod(controllerClass, @selector(textFieldDidEndEditing:));
        if (method) {
            originalTextFieldDidEndEditing = method_setImplementation(method, (IMP)brandedTextFieldDidEndEditing);
            editingInstalled = originalTextFieldDidEndEditing != NULL;
        }
    }
    return buildInstalled && editingInstalled;
}

static BOOL installExpiryHook(void) {
    static BOOL heartbeatInstalled;
    static BOOL switchInstalled;
    static BOOL logoutInstalled;
    if (heartbeatInstalled && switchInstalled && logoutInstalled) return YES;
    Class controllerClass = NSClassFromString(@"iMswGsfawYfewewUfdsmn");
    if (!controllerClass) return NO;

    if (!heartbeatInstalled) {
        Method method = class_getInstanceMethod(controllerClass, @selector(startHeartbeat));
        if (method) {
            originalStartHeartbeat = method_setImplementation(method, (IMP)brandedStartHeartbeat);
            heartbeatInstalled = originalStartHeartbeat != NULL;
            if (heartbeatInstalled) FemBabeScheduleExpiry(nil, 0);
        }
    }
    if (!switchInstalled) {
        Method method = class_getInstanceMethod(controllerClass, @selector(switchLiveChanged:));
        if (method) {
            originalSwitchLiveChanged = method_setImplementation(method, (IMP)brandedSwitchLiveChanged);
            switchInstalled = originalSwitchLiveChanged != NULL;
        }
    }
    if (!logoutInstalled) {
        Method method = class_getInstanceMethod(controllerClass, @selector(logout:));
        if (method) {
            originalLogout = method_setImplementation(method, (IMP)brandedLogout);
            logoutInstalled = originalLogout != NULL;
        }
    }
    return heartbeatInstalled && switchInstalled && logoutInstalled;
}

static void installExpiryHookWhenReady(NSUInteger attempt) {
    BOOL expiryInstalled = installExpiryHook();
    BOOL autofillInstalled = installLoginAutofillHooks();
    if ((expiryInstalled && autofillInstalled) || attempt >= 40) return;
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
        FemBabePublishLiveState(NO);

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
