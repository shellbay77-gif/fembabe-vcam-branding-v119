#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static IMP originalButtonSetTitle;
static IMP originalVersionViewDidAppear;

static UIColor *FemBabePurple(void) {
    return [UIColor colorWithRed:0.59 green:0.22 blue:0.91 alpha:1.0];
}

static NSString *FemBabeTitle(NSString *title) {
    if (!title) return title;
    if ([title isEqualToString:@"UF"]) return @"FB";
    if ([title hasPrefix:@"UFATM APP"]) {
        title = [@"FemBabeCam" stringByAppendingString:[title substringFromIndex:9]];
    }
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

static void labelVersionInView(UIView *view) {
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        if ([label.text isEqualToString:@"FemBabeCam  v0.0.2-52"] ||
            [label.text isEqualToString:@"FemBabeCam  v0.0.2-52.7"]) {
            label.text = @"FemBabeCam  v1.1.9";
        }
    }
    for (UIView *subview in view.subviews) labelVersionInView(subview);
}

static void brandedVersionViewDidAppear(UIViewController *controller, SEL command, BOOL animated) {
    ((void (*)(id, SEL, BOOL))originalVersionViewDidAppear)(controller, command, animated);
    labelVersionInView(controller.view);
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

        Class versionController = NSClassFromString(@"iMswGsfawYfewewUfdsmn");
        Method appearanceMethod = class_getInstanceMethod(versionController, @selector(viewDidAppear:));
        if (appearanceMethod) {
            originalVersionViewDidAppear = method_setImplementation(appearanceMethod, (IMP)brandedVersionViewDidAppear);
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            brandExistingWindows();
        });
    }
}
