// FemBabeSteadyFPS - part of the FemBabe package (same .deb).
//
// While FemBabe injection is active (Stream, USB or Gallery), keep the capture device at >= 30 fps.
// VCCamGraph swaps in a FemBabe frame each time the real sensor emits one, so a sensor that slows
// down in low light (Photo mode allows down to 15 fps) makes the injected stream stutter.
//
// Safety: plain ObjC runtime (no substrate), app processes only (never SpringBoard), inert unless an
// AVCaptureSession is running, only uses the public activeVideoMaxFrameDuration API, only when the
// active format supports 30 fps, and restores the camera's own value when injection stops.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <notify.h>
#import <os/log.h>
#import <time.h>
#import "Gate.h"

static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static NSHashTable *gSessions;      // weak AVCaptureSession refs
static NSMapTable *gSaved;          // weak AVCaptureDevice -> NSValue(CMTime) original max frame duration
static int gToken = -1;
static int gHaveLast;
static uint64_t gLastState;
static uint64_t gTick;
static uint64_t gLastChangeTick;
static int gHaveChange;
static BOOL gWasActive;
static os_log_t gLog;
static IMP gOrigStartRunning;

static BOOL FBInjectionActive(void) {
    if (gToken < 0 && notify_register_check("com.apple.avfcache.inj", &gToken) != NOTIFY_STATUS_OK) {
        gToken = -1;
        return NO;
    }
    uint64_t state = 0;
    if (notify_get_state(gToken, &state) != NOTIFY_STATUS_OK) return NO;
    if (gHaveLast && state != gLastState) {
        gLastChangeTick = gTick;
        gHaveChange = 1;
    }
    gLastState = state;
    gHaveLast = 1;
    uint64_t uptime_ds = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 100000000ull;
    uint64_t monotonic_ds = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 100000000ull;
    return FBInjectionActiveDecision(state, uptime_ds, monotonic_ds, gTick, gLastChangeTick, gHaveChange) != 0;
}

static BOOL FBFormatSupports30(AVCaptureDevice *device) {
    for (AVFrameRateRange *range in device.activeFormat.videoSupportedFrameRateRanges) {
        if (range.minFrameRate <= 30.0 && range.maxFrameRate >= 30.0) return YES;
    }
    return NO;
}

static void FBApply(AVCaptureDevice *device, BOOL active) {
    CMTime cap = CMTimeMake(1, 30);
    NSValue *saved = [gSaved objectForKey:device];
    if (active) {
        CMTime current = device.activeVideoMaxFrameDuration;
        if (CMTIME_IS_VALID(current) && CMTimeCompare(current, cap) <= 0) return;   // already >= 30 fps
        if (!FBFormatSupports30(device)) return;
        if (CMTimeCompare(device.activeVideoMinFrameDuration, cap) > 0) return;      // format cannot reach 30
        if (![device lockForConfiguration:NULL]) return;
        @try {
            if (!saved) [gSaved setObject:[NSValue valueWithCMTime:current] forKey:device];
            device.activeVideoMaxFrameDuration = cap;
        } @catch (__unused NSException *exception) {
            [gSaved removeObjectForKey:device];
        }
        [device unlockForConfiguration];
    } else if (saved) {
        CMTime original = saved.CMTimeValue;
        [gSaved removeObjectForKey:device];
        if (CMTimeCompare(device.activeVideoMaxFrameDuration, cap) != 0) return;    // app changed it since; leave it
        if (![device lockForConfiguration:NULL]) return;
        @try {
            device.activeVideoMaxFrameDuration = CMTIME_IS_VALID(original) ? original : kCMTimeInvalid;
        } @catch (__unused NSException *exception) {
        }
        [device unlockForConfiguration];
    }
}

static void FBTick(void) {
    gTick++;
    BOOL active = FBInjectionActive();
    BOOL anyRunning = NO;
    for (AVCaptureSession *session in gSessions.allObjects) {
        if (!session.isRunning) continue;
        anyRunning = YES;
        for (AVCaptureInput *input in session.inputs) {
            if (![input isKindOfClass:[AVCaptureDeviceInput class]]) continue;
            AVCaptureDevice *device = ((AVCaptureDeviceInput *)input).device;
            if (device && [device hasMediaType:AVMediaTypeVideo]) FBApply(device, active);
        }
    }
    if (active != gWasActive) {
        os_log(gLog, "FemBabeSteadyFPS: injection %{public}s", active ? "active, holding >= 30 fps" : "inactive, camera default restored");
        gWasActive = active;
    }
    if (!anyRunning) {
        [gSaved removeAllObjects];
        dispatch_source_cancel(gTimer);
        gTimer = nil;
        gHaveLast = 0;
        gHaveChange = 0;
        gWasActive = NO;
    }
}

static void FBEnsureTimer(void) {
    if (gTimer) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(gTimer, ^{ FBTick(); });
    dispatch_resume(gTimer);
}

// --- Camera app: Night mode permanently off while FemBabe is installed --------------------------------
// In Photo mode the Camera app switches to Night mode when the real sensor is dark (e.g. covered lens);
// Night-mode preview processing makes injected frames stutter. Night mode is "low light" internally.
// Each hook is installed only if the method exists with exactly the expected type encoding.
static IMP gOrigSetDesiredLowLight, gOrigUserChangedNight, gOrigChangeToLowLight;
static void FBSetDesiredLowLight(id self, SEL _cmd, unsigned long long mode) {
    ((void (*)(id, SEL, unsigned long long))gOrigSetDesiredLowLight)(self, _cmd, 0);      // 0 = Off
}
static void FBUserChangedNight(id self, SEL _cmd, unsigned long long mode) {
    ((void (*)(id, SEL, unsigned long long))gOrigUserChangedNight)(self, _cmd, 0);
}
// If the Camera app turned Night mode on before our hooks were installed (it restores its saved setting
// during launch), switch it off once per viewfinder through the app's own handler - the same call a
// user tap makes, which is what fully fixes it. Triggered by the app's own frequent low-light checks.
static char gNightForcedKey;
static void FBForceNightOffOnce(id viewfinder) {
    if (!viewfinder || objc_getAssociatedObject(viewfinder, &gNightForcedKey)) return;
    objc_setAssociatedObject(viewfinder, &gNightForcedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak id weakViewfinder = viewfinder;
    dispatch_async(dispatch_get_main_queue(), ^{
        id v = weakViewfinder;
        SEL handler = sel_registerName("_handleUserChangedToNightMode:");
        if (v && [v respondsToSelector:handler])
            ((void (*)(id, SEL, unsigned long long))objc_msgSend)(v, handler, 0);
    });
}
static BOOL FBIsLowLightActive(id self, SEL _cmd) {
    FBForceNightOffOnce(self);
    return NO;
}
static void FBChangeToLowLight(id self, SEL _cmd, long long mode) {
    ((void (*)(id, SEL, long long))gOrigChangeToLowLight)(self, _cmd, 0);
}
static void FBReplace(Class cls, const char *name, const char *types, IMP imp, IMP *orig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel_registerName(name));
    if (!m) return;
    const char *t = method_getTypeEncoding(m);
    if (!t || strcmp(t, types) != 0) return;
    IMP previous = method_setImplementation(m, imp);
    if (orig) *orig = previous;
}
static BOOL gNightInstalled;
static void FBInstallNightModeOff(void) {
    BOOL installed = gNightInstalled;
    if (installed) return;
    Class vf = NSClassFromString(@"CAMViewfinderViewController");
    Class cc = NSClassFromString(@"CUCaptureController");
    if (!vf) return;
    gNightInstalled = YES;
    FBReplace(vf, "_setDesiredLowLightControlMode:", "v24@0:8Q16", (IMP)FBSetDesiredLowLight, &gOrigSetDesiredLowLight);
    FBReplace(vf, "_handleUserChangedToNightMode:", "v24@0:8Q16", (IMP)FBUserChangedNight, &gOrigUserChangedNight);
    FBReplace(vf, "_isLowLightActiveForCurrentSettings", "B16@0:8", (IMP)FBIsLowLightActive, NULL);
    FBReplace(cc, "changeToLowLightMode:", "v24@0:8q16", (IMP)FBChangeToLowLight, &gOrigChangeToLowLight);
    os_log(gLog, "FemBabeSteadyFPS: Night mode disabled in Camera");
}

// Install as soon as the Camera UI code is loaded (before the app restores its Night-mode setting).
static void FBImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (!gNightInstalled) FBInstallNightModeOff();
}

static void FBStartRunning(id self, SEL _cmd) {
    ((void (*)(id, SEL))gOrigStartRunning)(self, _cmd);
    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.camera"])
        dispatch_async(dispatch_get_main_queue(), ^{ FBInstallNightModeOff(); });
    __weak id weakSession = self;
    dispatch_async(gQueue, ^{
        id session = weakSession;
        if (!session) return;
        [gSessions addObject:session];
        FBEnsureTimer();
    });
}

__attribute__((constructor)) static void FBSteadyFPSInit(void) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        if (![bundle.bundlePath hasSuffix:@".app"]) return;                       // apps only, no daemons
        if ([bundle.bundleIdentifier isEqualToString:@"com.apple.springboard"]) return;
        Class sessionClass = NSClassFromString(@"AVCaptureSession");
        if (!sessionClass) return;
        Method method = class_getInstanceMethod(sessionClass, @selector(startRunning));
        if (!method) return;
        gQueue = dispatch_queue_create("com.fembabe.steadyfps", DISPATCH_QUEUE_SERIAL);
        gSessions = [NSHashTable weakObjectsHashTable];
        gSaved = [NSMapTable weakToStrongObjectsMapTable];
        gLog = os_log_create("com.fembabe.steadyfps", "lock");
        gOrigStartRunning = method_setImplementation(method, (IMP)FBStartRunning);
        if ([bundle.bundleIdentifier isEqualToString:@"com.apple.camera"]) {
            FBInstallNightModeOff();
            if (!gNightInstalled) {
                _dyld_register_func_for_add_image(FBImageAdded);              // as soon as CameraUI is loaded
                dispatch_async(dispatch_get_main_queue(), ^{ FBInstallNightModeOff(); });
            }
        }
    }
}
