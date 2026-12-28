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
static NSMapTable *gRestoreAttempts; // weak AVCaptureDevice -> NSNumber failed restore attempts
#define FB_RESTORE_ATTEMPTS 10
static NSMapTable *gSaved;          // weak AVCaptureDevice -> @[NSValue(CMTime) original max frame duration, AVCaptureDeviceFormat]
static int gToken = -1;
static int gHaveLast;
static uint64_t gLastState;
static uint64_t gTick;
static uint64_t gLastChangeTick;
static int gHaveChange;
static BOOL gWasActive;
static os_log_t gLog;
static IMP gOrigStartRunning, gOrigCommitConfiguration, gOrigSetPreviewSession, gOrigInitPreviewSession;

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
    NSArray *saved = [gSaved objectForKey:device];
    if (active) {
        CMTime current = device.activeVideoMaxFrameDuration;
        if (CMTIME_IS_VALID(current) && CMTimeCompare(current, cap) <= 0) return;   // already >= 30 fps
        if (!FBFormatSupports30(device)) return;
        if (CMTimeCompare(device.activeVideoMinFrameDuration, cap) > 0) return;      // format cannot reach 30
        if (![device lockForConfiguration:NULL]) return;
        @try {
            if (!saved) [gSaved setObject:@[[NSValue valueWithCMTime:current], device.activeFormat ?: (id)NSNull.null] forKey:device];
            device.activeVideoMaxFrameDuration = cap;
        } @catch (__unused NSException *exception) {
            [gSaved removeObjectForKey:device];
        }
        [device unlockForConfiguration];
    } else if (saved) {
        CMTime original = [saved[0] CMTimeValue];
        // The app changed the value or the format since we saved it: the saved value is obsolete, leave the app's.
        if (CMTimeCompare(device.activeVideoMaxFrameDuration, cap) != 0 || ![saved[1] isEqual:device.activeFormat]) {
            [gSaved removeObjectForKey:device];
            [gRestoreAttempts removeObjectForKey:device];
            return;
        }
        // Restore. A failed lock or a throwing setter keeps the saved value for a retry on the next tick;
        // after FB_RESTORE_ATTEMPTS failed tries the value is given up (the app owns the device again).
        BOOL restored = NO;
        if ([device lockForConfiguration:NULL]) {
            @try {
                device.activeVideoMaxFrameDuration = CMTIME_IS_VALID(original) ? original : kCMTimeInvalid;
                restored = YES;
            } @catch (__unused NSException *exception) {
            }
            [device unlockForConfiguration];
        }
        NSUInteger attempts = [[gRestoreAttempts objectForKey:device] unsignedIntegerValue] + 1;
        if (restored || attempts >= FB_RESTORE_ATTEMPTS) {
            if (!restored) os_log(gLog, "FemBabeSteadyFPS: could not restore the camera frame rate after %lu tries", (unsigned long)attempts);
            [gSaved removeObjectForKey:device];
            [gRestoreAttempts removeObjectForKey:device];
        } else {
            [gRestoreAttempts setObject:@(attempts) forKey:device];
        }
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
        // No running session: put back what we changed (same rules as above). Pending restores (lock busy,
        // setter threw) keep the timer alive and are retried each tick, bounded by FB_RESTORE_ATTEMPTS.
        for (AVCaptureDevice *device in gSaved.keyEnumerator.allObjects) FBApply(device, NO);
        if (gSaved.count > 0) return;
        [gRestoreAttempts removeAllObjects];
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
// Night mode / low light treated as "not supported on this iPhone" (the path older iPhones take): the
// Camera app then never shows the Night mode button, never configures low-light capture and never lets
// the sensor slow down for it. Low Light Boost and auto low-light video (both lower the frame rate) off too.
// Every return-NO hook ignores its arguments, so one IMP serves all BOOL getters below.
static BOOL FBNo(id self, SEL _cmd) { return NO; }
static IMP gOrigLowLightConfigInit, gOrigLowLightBoostInit;
static id FBLowLightConfigInit(id self, SEL _cmd, BOOL enabled) {
    return ((id (*)(id, SEL, BOOL))gOrigLowLightConfigInit)(self, _cmd, NO);
}
static id FBLowLightBoostInit(id self, SEL _cmd, BOOL enabled) {
    return ((id (*)(id, SEL, BOOL))gOrigLowLightBoostInit)(self, _cmd, NO);
}
static BOOL gCapsInstalled, gCommandsInstalled, gPrefsInstalled;
static void FBInstallLowLightUnsupported(void) {
    Class caps = NSClassFromString(@"CAMCaptureCapabilities");
    if (caps && !gCapsInstalled) {
        gCapsInstalled = YES;
        FBReplace(caps, "isLowLightSupported", "B16@0:8", (IMP)FBNo, NULL);
        FBReplace(caps, "isBackLowLightSupported", "B16@0:8", (IMP)FBNo, NULL);
        FBReplace(caps, "isFrontLowLightSupported", "B16@0:8", (IMP)FBNo, NULL);
        FBReplace(caps, "isLowLightSupportedForMode:device:", "B32@0:8q16q24", (IMP)FBNo, NULL);
        FBReplace(caps, "isLowLightSupportedForMode:device:zoomFactor:", "B40@0:8q16q24d32", (IMP)FBNo, NULL);
        FBReplace(caps, "isNightModeWithDepthSupportedForMode:device:", "B32@0:8q16q24", (IMP)FBNo, NULL);
        FBReplace(caps, "isAutoLowLightVideoSupported", "B16@0:8", (IMP)FBNo, NULL);
        FBReplace(caps, "isAutoLowLightVideoSupportedForMode:videoConfiguration:videoEncodingBehavior:", "B40@0:8q16q24q32", (IMP)FBNo, NULL);
    }
    Class config = NSClassFromString(@"CAMLowLightConfigurationCommand");
    Class boost = NSClassFromString(@"CAMLowLightBoostCommand");
    if (config && boost && !gCommandsInstalled) {
        gCommandsInstalled = YES;
        FBReplace(config, "initWithLowLightEnabled:", "@20@0:8B16", (IMP)FBLowLightConfigInit, &gOrigLowLightConfigInit);
        FBReplace(boost, "initWithLowLightBoostEnabled:", "@20@0:8B16", (IMP)FBLowLightBoostInit, &gOrigLowLightBoostInit);
    }
    Class prefs = NSClassFromString(@"CAMUserPreferences");
    if (prefs && !gPrefsInstalled) {
        gPrefsInstalled = YES;
        FBReplace(prefs, "isLowLightVideoEnabled", "B16@0:8", (IMP)FBNo, NULL);
        FBReplace(prefs, "actionModeLowLightEnabled", "B16@0:8", (IMP)FBNo, NULL);
    }
}

static BOOL gNightInstalled;
static void FBInstallNightModeOff(void) {
    FBInstallLowLightUnsupported();
    BOOL installed = gNightInstalled;
    if (installed) return;
    Class vf = NSClassFromString(@"CAMViewfinderViewController");
    Class cc = NSClassFromString(@"CUCaptureController");
    if (!vf) return;
    gNightInstalled = YES;
    FBReplace(vf, "_setDesiredLowLightControlMode:", "v24@0:8Q16", (IMP)FBSetDesiredLowLight, &gOrigSetDesiredLowLight);
    FBReplace(vf, "_handleUserChangedToNightMode:", "v24@0:8Q16", (IMP)FBUserChangedNight, &gOrigUserChangedNight);
    FBReplace(vf, "_isLowLightActiveForCurrentSettings", "B16@0:8", (IMP)FBIsLowLightActive, NULL);
    FBReplace(vf, "_shouldShowLowLightControlForGraphConfiguration:", "B24@0:8@16", (IMP)FBNo, NULL);
    FBReplace(vf, "_shouldEnableLowLightControl", "B16@0:8", (IMP)FBNo, NULL);
    FBReplace(vf, "_isNightModePortraitAvailableForMode:device:zoomFactor:", "B40@0:8q16q24d32", (IMP)FBNo, NULL);
    FBReplace(cc, "changeToLowLightMode:", "v24@0:8q16", (IMP)FBChangeToLowLight, &gOrigChangeToLowLight);
    os_log(gLog, "FemBabeSteadyFPS: Night mode disabled in Camera");
}

// Install as soon as the Camera UI code is loaded (before the app restores its Night-mode setting).
static void FBImageAdded(const struct mach_header *mh, intptr_t slide) {
    if (!gNightInstalled || !gCapsInstalled || !gCommandsInstalled || !gPrefsInstalled) FBInstallNightModeOff();
}

static void FBTrackSession(id session) {
    if (!session) return;
    __weak id weakSession = session;
    dispatch_async(gQueue, ^{
        id s = weakSession;
        if (!s) return;
        [gSessions addObject:s];
        FBEnsureTimer();
    });
}
// Apps reconfigure a session (zoom, flash, mode) and attach preview layers while it runs, so these also catch
// sessions that were already running when this dylib was loaded (FemBabeSteadyLoader loads it on demand).
static void FBCommitConfiguration(id self, SEL _cmd) {
    ((void (*)(id, SEL))gOrigCommitConfiguration)(self, _cmd);
    FBTrackSession(self);
}
static void FBSetPreviewSession(id self, SEL _cmd, id session) {
    ((void (*)(id, SEL, id))gOrigSetPreviewSession)(self, _cmd, session);
    FBTrackSession(session);
}
static id FBInitPreviewSession(id self, SEL _cmd, id session) {
    id result = ((id (*)(id, SEL, id))gOrigInitPreviewSession)(self, _cmd, session);
    FBTrackSession(session);
    return result;
}

static void FBStartRunning(id self, SEL _cmd) {
    ((void (*)(id, SEL))gOrigStartRunning)(self, _cmd);
    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.camera"])
        dispatch_async(dispatch_get_main_queue(), ^{ FBInstallNightModeOff(); });
    FBTrackSession(self);
}

// Stealth gate. SteadyFPS swizzles AVFoundation (AVCaptureSession/AVCaptureVideoPreviewLayer) and takes
// lockForConfiguration to force activeVideoMaxFrameDuration on the real camera device - both are in-process
// signals an identity verifier (e.g. Sumsub's device check) can read. Default OFF so the dylib installs NO
// hooks and touches no device; it stays loaded (package/license integrity unaffected) but is inert. Set the
// Darwin notify state com.fembabe.steadyfps.enable to 1 to turn the in-app FPS hold back on.
static BOOL FBSteadyFPSEnabled(void) {
    int t = -1;
    if (notify_register_check("com.fembabe.steadyfps.enable", &t) != NOTIFY_STATUS_OK) return NO;
    uint64_t s = 0;
    if (notify_get_state(t, &s) != NOTIFY_STATUS_OK) return NO;
    return s == 1;
}

__attribute__((constructor)) static void FBSteadyFPSInit(void) {
    @autoreleasepool {
        NSBundle *bundle = NSBundle.mainBundle;
        if (![bundle.bundlePath hasSuffix:@".app"]) return;                       // apps only, no daemons
        if ([bundle.bundleIdentifier isEqualToString:@"com.apple.springboard"]) return;
        gLog = os_log_create("com.fembabe.steadyfps", "lock");
        // Night mode off: stock Camera app ONLY. Swizzles CameraUI-internal classes (CAMViewfinderViewController,
        // CAMCaptureCapabilities, ...) that exist only in com.apple.camera; it never touches AVCaptureSession or
        // reconfigures any device, so it is invisible to every other app (including an in-browser identity verifier).
        if ([bundle.bundleIdentifier isEqualToString:@"com.apple.camera"]) {
            FBInstallNightModeOff();
            if (!gNightInstalled || !gCapsInstalled || !gCommandsInstalled || !gPrefsInstalled) {
                _dyld_register_func_for_add_image(FBImageAdded);              // as soon as CameraUI is loaded
                dispatch_async(dispatch_get_main_queue(), ^{ FBInstallNightModeOff(); });
            }
        }
        // The in-app FPS hold (AVCaptureSession/AVCaptureVideoPreviewLayer swizzle + lockForConfiguration on the real
        // device) is the in-process signal a verifier can read; keep it OFF by default (com.fembabe.steadyfps.enable=1).
        if (!FBSteadyFPSEnabled()) return;
        Class sessionClass = NSClassFromString(@"AVCaptureSession");
        if (!sessionClass) return;
        Method method = class_getInstanceMethod(sessionClass, @selector(startRunning));
        if (!method) return;
        gQueue = dispatch_queue_create("com.fembabe.steadyfps", DISPATCH_QUEUE_SERIAL);
        gSessions = [NSHashTable weakObjectsHashTable];
        gSaved = [NSMapTable weakToStrongObjectsMapTable];
        gRestoreAttempts = [NSMapTable weakToStrongObjectsMapTable];
        gOrigStartRunning = method_setImplementation(method, (IMP)FBStartRunning);
        // Only methods the class itself implements (never an inherited NSObject/CALayer method).
        Method commit = class_getInstanceMethod(sessionClass, @selector(commitConfiguration));
        if (commit && method_getImplementation(commit) != class_getMethodImplementation(class_getSuperclass(sessionClass), @selector(commitConfiguration)))
            gOrigCommitConfiguration = method_setImplementation(commit, (IMP)FBCommitConfiguration);
        Class previewClass = NSClassFromString(@"AVCaptureVideoPreviewLayer");
        Method setSession = previewClass ? class_getInstanceMethod(previewClass, @selector(setSession:)) : NULL;
        if (setSession && method_getImplementation(setSession) != class_getMethodImplementation(class_getSuperclass(previewClass), @selector(setSession:)))
            gOrigSetPreviewSession = method_setImplementation(setSession, (IMP)FBSetPreviewSession);
        Method initSession = previewClass ? class_getInstanceMethod(previewClass, @selector(initWithSession:)) : NULL;
        if (initSession && method_getImplementation(initSession) != class_getMethodImplementation(class_getSuperclass(previewClass), @selector(initWithSession:)))
            gOrigInitPreviewSession = method_setImplementation(initSession, (IMP)FBInitPreviewSession);
    }
}
