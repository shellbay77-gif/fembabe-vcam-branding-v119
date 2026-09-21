#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static IMP originalButtonSetTitle;
static IMP originalLabelSetText;
static const void *FemBabeExpiryTransition = &FemBabeExpiryTransition;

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

static UIViewController *FemBabeControllerForLabel(UILabel *label) {
    Class controllerClass = NSClassFromString(@"iMswGsfawYfewewUfdsmn");
    if (!controllerClass) return nil;
    UIResponder *responder = label;
    while ((responder = responder.nextResponder)) {
        if ([responder isKindOfClass:controllerClass]) return (UIViewController *)responder;
    }
    return nil;
}

static void FemBabeEnforceExpiry(UILabel *label, NSString *text) {
    if (label.tag != 0x405) return;
    UIViewController *controller = FemBabeControllerForLabel(label);
    if (!controller) return;

    if (![text hasSuffix:@"license expired"]) {
        objc_setAssociatedObject(controller, FemBabeExpiryTransition, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if ([objc_getAssociatedObject(controller, FemBabeExpiryTransition) boolValue]) return;
    if (!controller.isViewLoaded || controller.view.window == nil ||
        ![controller respondsToSelector:@selector(logout:)]) return;

    objc_setAssociatedObject(controller, FemBabeExpiryTransition, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UILabel *weakLabel = label;
    __weak UIViewController *weakController = controller;
    dispatch_async(dispatch_get_main_queue(), ^{
        UILabel *strongLabel = weakLabel;
        UIViewController *strongController = weakController;
        if (!strongLabel || !strongController || strongController.view.window == nil ||
            ![strongLabel.text hasSuffix:@"license expired"]) return;
        ((void (*)(id, SEL, id))objc_msgSend)(strongController, @selector(logout:), nil);
    });
}

static void brandedSetText(UILabel *label, SEL command, NSString *text) {
    ((void (*)(id, SEL, NSString *))originalLabelSetText)(label, command, FemBabeTitle(text));
    FemBabeEnforceExpiry(label, text);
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
            brandExistingWindows();
        });
    }
}
