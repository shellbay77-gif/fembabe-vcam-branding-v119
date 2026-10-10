#import <Foundation/Foundation.h>
#import <notify.h>
#import <objc/message.h>
#import <mach/mach_time.h>

static double leaseDeadline;

static double FemBabeMonotonicTime(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&timebase); });
    return (double)mach_continuous_time() * timebase.numer / timebase.denom / 1e9;
}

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
        static int leaseToken;
        static dispatch_source_t watchdog;
        dispatch_queue_t queue = dispatch_queue_create("com.fembabe.vcam.live-validation", DISPATCH_QUEUE_SERIAL);
        notify_register_dispatch("com.fembabe.vcam.validation.lease", &leaseToken, queue, ^(int token) {
            uint64_t milliseconds = 0;
            if (notify_get_state(token, &milliseconds) != NOTIFY_STATUS_OK) milliseconds = 0;
            leaseDeadline = FemBabeMonotonicTime() + MIN(milliseconds, (uint64_t)60000) / 1000.0;
            if (!milliseconds) FemBabeSetProcessLive(NO);
        });
        notify_register_dispatch("com.x.obsvcamera.live.on", &onToken, queue, ^(__unused int token) {
            FemBabeSetProcessLive(leaseDeadline > FemBabeMonotonicTime());
        });
        notify_register_dispatch("com.x.obsvcamera.live.off", &offToken, queue, ^(__unused int token) {
            FemBabeSetProcessLive(NO);
        });
        watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                                  NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(watchdog, ^{
            if (leaseDeadline <= FemBabeMonotonicTime()) FemBabeSetProcessLive(NO);
        });
        dispatch_resume(watchdog);
    }
}
