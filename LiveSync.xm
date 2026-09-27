#import <Foundation/Foundation.h>
#import <notify.h>
#import <objc/message.h>

static BOOL FemBabeSetProcessLive(BOOL enabled) {
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"sharedInstance");
    SEL liveSelector = NSSelectorFromString(@"setLive:");
    if (![engineClass respondsToSelector:singletonSelector]) return NO;

    id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
    if ([engine respondsToSelector:liveSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(engine, liveSelector, enabled);
        return YES;
    }
    return NO;
}

static void FemBabeSetProcessLiveOffWhenReady(NSUInteger attempt) {
    if (FemBabeSetProcessLive(NO) || attempt >= 40) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FemBabeSetProcessLiveOffWhenReady(attempt + 1);
    });
}

__attribute__((constructor)) static void initializeLiveSync(void) {
    @autoreleasepool {
        FemBabeSetProcessLiveOffWhenReady(0);

        static int onToken;
        static int offToken;
        dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        notify_register_dispatch("com.x.obsvcamera.live.on", &onToken, queue, ^(__unused int token) {
            FemBabeSetProcessLive(YES);
        });
        notify_register_dispatch("com.x.obsvcamera.live.off", &offToken, queue, ^(__unused int token) {
            FemBabeSetProcessLive(NO);
        });
    }
}
