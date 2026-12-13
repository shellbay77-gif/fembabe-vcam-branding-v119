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
// So while FemBabe injection is on, a requested minimum below 30 READS as 30 when the camera builds its graph
// from the configuration (getter clamp, see FBRequiredMin). Nothing else is touched: no timer, no re-apply, no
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
#define FB_GET_TYPES "f16@0:8"

static IMP gOrigGetMin;
static SEL gGetMin, gGetMax;
static int gToken = -1;
static os_log_t gLog;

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

// "Gallery injection ready" (published by FemBabeOneKey before any camera opens; generation << 32 | uptime stamp in
// 0.1 s, refreshed every second, 0 when not ready). Lets the FIRST camera configuration of an app qualify too - it is
// read before injection starts, when the activity heartbeat above is still stale. Expires after 3 s.
static BOOL FBGalleryReady(void) {
    static int token = -1;
    if (token < 0 && notify_register_check("com.apple.avfcache.fbready", &token) != NOTIFY_STATUS_OK) { token = -1; return NO; }
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK || !state || !(state >> 32)) return NO;
    uint32_t stamp = (uint32_t)state;
    uint32_t now = (uint32_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 100000000ull);
    return (uint32_t)(now - stamp) <= 30;
}

static BOOL FBShouldHold(void) {
    if (!FBInjecting() && !FBGalleryReady()) return NO;
    return NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateSerious;
}


// Clamp where the camera READS the minimum. The setter alone missed configs that arrive already built from the
// app's request (live 4.0.106: DoorDash's FigCaptureSourceConfiguration read 15/30 although the setter hook was
// installed and injection was on). Every path reads -requiredMinFrameRate, so the floor is applied there: while
// injecting, a minimum between 0 and 30 reads as 30 (never above the config's maximum). Nothing is stored or
// changed; when injection stops the app's own value reads back unchanged.
static float FBRequiredMin(id self, SEL _cmd) {
    float requested = ((float (*)(id, SEL))gOrigGetMin)(self, _cmd);
    if (!(requested > 0.0f) || requested >= FB_MIN_FPS || !FBShouldHold()) return requested;
    float maximum = ((float (*)(id, SEL))objc_msgSend)(self, gGetMax);
    float target = (maximum > 0.0f && maximum < FB_MIN_FPS) ? maximum : FB_MIN_FPS;
    return target > requested ? target : requested;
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
        Method getMin = class_getInstanceMethod(cls, gGetMin);
        if (!FBTypesAre(getMin, FB_GET_TYPES) || !FBTypesAre(class_getInstanceMethod(cls, gGetMax), FB_GET_TYPES)) return;
        gLog = os_log_create("com.fembabe.daemonfps", "fps");
        gOrigGetMin = method_setImplementation(getMin, (IMP)FBRequiredMin);
        os_log(gLog, "FemBabeDaemonFPS: installed on FigCaptureSourceConfiguration");
    }
}
