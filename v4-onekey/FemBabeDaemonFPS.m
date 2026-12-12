// FemBabeDaemonFPS - part of the FemBabe package (same .deb). Loaded into cameracaptured/applecamerad, next to
// FemBabeCamFix (same process filter).
//
// Universal frame-rate hold. Every app's camera session drives the ONE shared BWFigVideoCaptureDevice in this daemon.
// When an app allows a low frame rate (e.g. no app-side SteadyFPS because RootHide/Choicy blocked it), that device's
// -minimumFrameRate is set to 15, so in anything but bright light the sensor slows to ~15-24 fps and the injected
// stream stutters. Measured directly: lagging state had minimumFrameRate=15 / exposure ~24 fps; calling
// -setMinimumFrameRate:30 made exposure jump to 30 and hold, with NO exposure-mode change and NO app-side injection.
//
// So while FemBabe injection is active we hold the device's minimumFrameRate at >= 30. This is universal (one shared
// device, every app) and needs no per-app injection. It touches only the plain -setMinimumFrameRate: float setter;
// it never switches to custom exposure, never changes the maximum, format, or any colour/quality setting.
//
// Safety:
//  - Only swizzles if BWFigVideoCaptureDevice -setMinimumFrameRate: exists with the exact expected type encoding.
//  - Acts ONLY while the injection heartbeat (com.apple.avfcache.inj) is fresh - inert when FemBabe is not streaming.
//  - Records each app's requested value and restores it when injection stops.
//  - Skips the clamp under serious thermal pressure, so it never fights the system's heat protection.
//  - A short timer re-applies on injection start/stop (the setter does not fire again mid-session) and never per frame.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <notify.h>
#include <time.h>
#include <os/log.h>

#define FB_MIN_FPS 30.0f
#define FB_TYPES "v20@0:8f16"

static IMP gOrigSetMin;
static NSHashTable *gDevices;         // weak BWFigVideoCaptureDevice seen through the setter
static NSMapTable *gRequested;        // weak device -> NSNumber(float) the app actually asked for
static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static int gToken = -1;
static BOOL gWasActive;
static os_log_t gLog;

// VCCamGraph publishes com.apple.avfcache.inj as a heartbeat while injecting (high 32 bits = 0xFFFFFFFF marker,
// low 32 bits = uptime in 0.1 s). Active = marked and stamped within the last 3 s.
static BOOL FBInjecting(void) {
    if (gToken < 0 && notify_register_check("com.apple.avfcache.inj", &gToken) != NOTIFY_STATUS_OK) { gToken = -1; return NO; }
    uint64_t state = 0;
    if (notify_get_state(gToken, &state) != NOTIFY_STATUS_OK) return NO;
    if ((state >> 32) != 0xFFFFFFFFull) return NO;
    uint32_t stamp = (uint32_t)state;
    uint32_t now = (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 100000000ull);
    return (uint32_t)(now - stamp) <= 30;
}

// Kill switch: if /var/mobile/.fembabe-fpshold-off exists, pass every request through unchanged (loaded but inert).
// Cached ~2 s so it is not stat()ed on the hot path.
static BOOL FBDisabledByFile(void) {
    static uint64_t checkedAt; static BOOL disabled;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!checkedAt || now - checkedAt > 2000000000ull) {
        disabled = [NSFileManager.defaultManager fileExistsAtPath:@"/var/mobile/.fembabe-fpshold-off"] ||
                   [NSFileManager.defaultManager fileExistsAtPath:@"/var/jb/var/mobile/.fembabe-fpshold-off"];
        checkedAt = now;
    }
    return disabled;
}

// Hold frame rate only when genuinely safe: enabled, injecting and not under serious thermal pressure.
static BOOL FBShouldHold(void) {
    if (FBDisabledByFile()) return NO;
    if (!FBInjecting()) return NO;
    NSProcessInfoThermalState t = NSProcessInfo.processInfo.thermalState;
    if (t >= NSProcessInfoThermalStateSerious) return NO;   // let the system throttle; don't add heat
    return YES;
}

static void FBCallOrig(id device, float value) {
    ((void (*)(id, SEL, float))gOrigSetMin)(device, @selector(setMinimumFrameRate:), value);
}

// Swizzled -setMinimumFrameRate:. Record what the app asked for; feed the device >= 30 while holding.
static void FBSetMinimumFrameRate(id self, SEL _cmd, float requested) {
    (void)_cmd;
    @try {
        [gRequested setObject:@(requested) forKey:self];
        [gDevices addObject:self];
    } @catch (__unused NSException *e) {}
    float target = (FBShouldHold() && requested < FB_MIN_FPS) ? FB_MIN_FPS : requested;
    FBCallOrig(self, target);
}

// On injection start/stop the setter does not fire again, so re-apply to the devices we have seen.
static void FBReapply(void) {
    BOOL hold = FBShouldHold();
    for (id device in gDevices.allObjects) {
        NSNumber *req = [gRequested objectForKey:device];
        if (!req) continue;
        float requested = req.floatValue;
        float target = (hold && requested < FB_MIN_FPS) ? FB_MIN_FPS : requested;
        @try {
            float current = ((float (*)(id, SEL))objc_msgSend)(device, @selector(minimumFrameRate));
            if (current != target) FBCallOrig(device, target);
        } @catch (__unused NSException *e) {}
    }
    if (hold != gWasActive) {
        os_log(gLog, "FemBabeDaemonFPS: injection %{public}s", hold ? "active, holding >= 30 fps" : "inactive, app rate restored");
        gWasActive = hold;
    }
}

static void FBEnsureTimer(void) {
    if (gTimer) return;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 500ull * NSEC_PER_MSEC, 100ull * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gTimer, ^{ FBReapply(); });
    dispatch_resume(gTimer);
}

__attribute__((constructor)) static void FBDaemonFPSInit(void) {
    @autoreleasepool {
        Class cls = NSClassFromString(@"BWFigVideoCaptureDevice");
        if (!cls) return;
        Method m = class_getInstanceMethod(cls, @selector(setMinimumFrameRate:));
        if (!m) return;
        const char *types = method_getTypeEncoding(m);
        if (!types || strcmp(types, FB_TYPES) != 0) return;      // only the exact expected setter
        if (!class_getInstanceMethod(cls, @selector(minimumFrameRate))) return;
        gLog = os_log_create("com.fembabe.daemonfps", "fps");
        gQueue = dispatch_queue_create("com.fembabe.daemonfps", DISPATCH_QUEUE_SERIAL);
        gDevices = [NSHashTable weakObjectsHashTable];
        gRequested = [NSMapTable weakToStrongObjectsMapTable];
        gOrigSetMin = method_setImplementation(m, (IMP)FBSetMinimumFrameRate);
        FBEnsureTimer();
        os_log(gLog, "FemBabeDaemonFPS: installed on BWFigVideoCaptureDevice");
    }
}
