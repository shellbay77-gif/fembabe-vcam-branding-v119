// FemBabeDaemonFPS - part of the FemBabe package (same .deb). Loaded into cameracaptured/applecamerad, next to
// FemBabeCamFix (same process filter).
//
// Universal camera frame-rate floor. Every app's camera request reaches this daemon as a
// FigCaptureSourceConfiguration; its -requiredMinFrameRate flows down to BWMultiStreamCameraSourceNodeConfiguration
// -setMinFrameRate: and BWFigVideoCaptureStream -setMinimumFrameRate:. Apps without app-side SteadyFPS
// (RootHide/Choicy-hidden apps, e.g. DoorDash's photo camera) ask for 15, so in normal indoor light the sensor runs
// ~22 fps with uneven gaps and the injected stream stutters. Traced live (2026-12-11): DoorDash camera open ->
// FigCaptureSourceConfiguration setRequiredMinFrameRate:15 / setRequiredMaxFrameRate:30. With the minimum at 30
// the same session renders a steady 30.3 frames/s.
//
// So while FemBabe injection is on, a requested minimum below 30 is raised to 30 AT THE MOMENT the app's own
// configuration sets it - before the capture graph is built. Nothing else is touched: no timer, no re-apply, no
// calls from outside the app's own configuration path, no exposure/format/colour change, the maximum is never
// changed. A minimum of 0 ("no requirement") is left alone. The floor never exceeds the configuration's maximum.
//
// Safety:
//  - Only swizzles if both setters/getters exist with the exact expected type encodings.
//  - Acts only while the injection heartbeat (com.apple.avfcache.inj, posted by FemBabe in SpringBoard) is fresh.
//  - Skips the floor under serious thermal pressure, so it never fights the system's heat protection.
//  - Limitation by design: a camera session configured before injection was turned on keeps the app's value until
//    the app reconfigures it (close and reopen the camera).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <notify.h>
#include <time.h>
#include <os/log.h>

#define FB_MIN_FPS 30.0f
#define FB_SET_TYPES "v20@0:8f16"
#define FB_GET_TYPES "f16@0:8"

static IMP gOrigSetMin, gOrigSetMax;
static SEL gGetMin, gGetMax;
static int gToken = -1;
static os_log_t gLog;
static const void *kLiftedKey = &kLiftedKey;   // associated NSNumber: the minimum the app asked for, if we raised it

// com.apple.avfcache.inj: high 32 bits = 0xFFFFFFFF marker, low 32 bits = uptime in 0.1 s. Fresh within 3 s.
static BOOL FBInjecting(void) {
    if (gToken < 0 && notify_register_check("com.apple.avfcache.inj", &gToken) != NOTIFY_STATUS_OK) { gToken = -1; return NO; }
    uint64_t state = 0;
    if (notify_get_state(gToken, &state) != NOTIFY_STATUS_OK) return NO;
    if ((state >> 32) != 0xFFFFFFFFull) return NO;
    uint32_t stamp = (uint32_t)state;
    uint32_t now = (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 100000000ull);
    return (uint32_t)(now - stamp) <= 30;
}

static BOOL FBShouldHold(void) {
    if (!FBInjecting()) return NO;
    return NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateSerious;
}

static float FBGet(id config, SEL getter) {
    return ((float (*)(id, SEL))objc_msgSend)(config, getter);
}

// The minimum we feed the configuration for an app request: raised to 30, never above a set maximum.
static float FBFloorFor(id config, float requested) {
    if (!(requested > 0.0f) || requested >= FB_MIN_FPS || !FBShouldHold()) return requested;
    float target = FB_MIN_FPS;
    float maximum = 0.0f;
    @try { maximum = FBGet(config, gGetMax); } @catch (__unused NSException *e) { return requested; }
    if (maximum > 0.0f && target > maximum) target = maximum;
    return target > requested ? target : requested;
}

static void FBSetRequiredMin(id self, SEL _cmd, float requested) {
    float target = FBFloorFor(self, requested);
    objc_setAssociatedObject(self, kLiftedKey, target != requested ? @(requested) : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (target != requested) os_log(gLog, "FemBabeDaemonFPS: camera minimum %.0f -> %.0f fps", (double)requested, (double)target);
    ((void (*)(id, SEL, float))gOrigSetMin)(self, _cmd, target);
}

// If the app sets its maximum after we raised the minimum, keep minimum <= maximum (never above what it allows).
static void FBSetRequiredMax(id self, SEL _cmd, float maximum) {
    ((void (*)(id, SEL, float))gOrigSetMax)(self, _cmd, maximum);
    NSNumber *asked = objc_getAssociatedObject(self, kLiftedKey);
    if (!asked || !(maximum > 0.0f)) return;
    @try {
        float current = FBGet(self, gGetMin);
        if (current <= maximum) return;
        float target = maximum > asked.floatValue ? maximum : asked.floatValue;
        ((void (*)(id, SEL, float))gOrigSetMin)(self, @selector(setRequiredMinFrameRate:), target);
        if (target == asked.floatValue) objc_setAssociatedObject(self, kLiftedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused NSException *e) {}
}

static BOOL FBTypesAre(Method m, const char *types) {
    const char *t = m ? method_getTypeEncoding(m) : NULL;
    return t && strcmp(t, types) == 0;
}

__attribute__((constructor)) static void FBDaemonFPSInit(void) {
    @autoreleasepool {
        Class cls = NSClassFromString(@"FigCaptureSourceConfiguration");
        if (!cls) return;
        gGetMin = @selector(requiredMinFrameRate);
        gGetMax = @selector(requiredMaxFrameRate);
        Method setMin = class_getInstanceMethod(cls, @selector(setRequiredMinFrameRate:));
        Method setMax = class_getInstanceMethod(cls, @selector(setRequiredMaxFrameRate:));
        if (!FBTypesAre(setMin, FB_SET_TYPES) || !FBTypesAre(setMax, FB_SET_TYPES)) return;
        if (!FBTypesAre(class_getInstanceMethod(cls, gGetMin), FB_GET_TYPES) ||
            !FBTypesAre(class_getInstanceMethod(cls, gGetMax), FB_GET_TYPES)) return;
        gLog = os_log_create("com.fembabe.daemonfps", "fps");
        gOrigSetMin = method_setImplementation(setMin, (IMP)FBSetRequiredMin);
        gOrigSetMax = method_setImplementation(setMax, (IMP)FBSetRequiredMax);
        os_log(gLog, "FemBabeDaemonFPS: installed on FigCaptureSourceConfiguration");
    }
}
