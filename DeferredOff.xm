#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef void (*FemBabeHookMessageFunction)(Class, SEL, IMP, IMP *);
typedef BOOL (*BooleanGetterIMP)(id, SEL);

static BooleanGetterIMP originalDeferredProcessingEnabled;

static BOOL FemBabeVirtualLiveEnabled(void) {
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"sharedInstance");
    SEL liveSelector = NSSelectorFromString(@"getLive");
    if (![engineClass respondsToSelector:singletonSelector]) return NO;
    id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
    return [engine respondsToSelector:liveSelector]
        && ((BOOL (*)(id, SEL))objc_msgSend)(engine, liveSelector);
}

static BOOL FemBabeDeferredProcessingEnabled(id self, SEL command) {
    return FemBabeVirtualLiveEnabled() ? NO : originalDeferredProcessingEnabled(self, command);
}

static BOOL FemBabeInstallDeferredHook(void) {
    static BOOL installed;
    if (installed) return YES;
    FemBabeHookMessageFunction hookMessage = (FemBabeHookMessageFunction)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
    Class settingsClass = NSClassFromString(@"FigCaptureStillImageSettings");
    SEL selector = NSSelectorFromString(@"autoDeferredProcessingEnabled");
    if (!hookMessage || !class_getInstanceMethod(settingsClass, selector)) return NO;
    hookMessage(settingsClass, selector, (IMP)FemBabeDeferredProcessingEnabled,
                (IMP *)&originalDeferredProcessingEnabled);
    installed = originalDeferredProcessingEnabled != NULL;
    return installed;
}

static void FemBabeInstallDeferredHookWhenReady(NSUInteger attempt) {
    if (FemBabeInstallDeferredHook() || attempt >= 40) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FemBabeInstallDeferredHookWhenReady(attempt + 1);
    });
}

__attribute__((constructor)) static void initializeDeferredOff(void) {
    @autoreleasepool {
        FemBabeInstallDeferredHookWhenReady(0);
    }
}
