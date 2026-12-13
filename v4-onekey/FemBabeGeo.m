// FemBabeGeo - part of the FemBabe package (same .deb). Loaded ONLY into locationd.
//
// Daemon-layer virtual GPS, v3: DELIVERY HOOK. Earlier versions drove Apple's simulation subsystem
// (CLSimulationControllerAdapter); that was proven to CRASH locationd when actually driven in-process (v2.x), so it's
// abandoned. Instead we hook CLClientGetLocation - the CoreLocation export locationd uses to hand a client its current
// fix - and overwrite the coordinate it returns. No simulation machinery is touched.
//
//   int CLClientGetLocation(CLClientRef client, x1, CLLocationStruct *out)   // returns 1 when *out got a valid fix
// The coordinate pair (two doubles: latitude @ +0x64, longitude @ +0x6c) lives in *out; we rewrite it when a virtual
// location is set. (CLClientGetLocation is a PULL api; if a target app relies purely on push/continuous updates this
// may not reach it - this build is the experiment that tells us.)
//
// Coordinate channel (v2.1, unchanged): locationd's sandbox DENIES /var/tmp/com.apple.avfcache (open()->EPERM), so the
// file can't be read here. FemBabeGeoBridge (in SpringBoard) republishes the coordinate as notify(3) STATE:
//   com.fembabe.gps.lat / com.fembabe.gps.lng  (double's 64-bit pattern),  com.fembabe.gps.valid (1=set, 0=off),
//   com.fembabe.gps.upd  (posted on change). We cache the coordinate and the hook reads the cache (hot path).
//
// Safety - notify-state crash canary (com.fembabe.geo.canary), which survives locationd restarts via notifyd (the old
// file canary couldn't persist in locationd's sandbox, so 4.0.133 crash-looped). We ARM it (state=1) only for the
// microsecond window around each risky op (hook install; first few coordinate writes) and DISARM it (state=0) right
// after. If locationd is found with the canary armed at load, we crashed last time -> go dormant. This bounds any
// crash to exactly one occurrence regardless of locationd's on-demand restart churn.
#import <Foundation/Foundation.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>
#include <string.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdint.h>

#define K_LAT    "com.fembabe.gps.lat"
#define K_LNG    "com.fembabe.gps.lng"
#define K_VALID  "com.fembabe.gps.valid"
#define K_UPD    "com.fembabe.gps.upd"
#define K_CANARY "com.fembabe.geo.canary"
#define K_STATUS "com.fembabe.geo.status"
#define COORD_OFF 0x64            // offset of the CLLocationCoordinate2D (lat,lng) in the out struct
#define FB_POLL_SECONDS 3.0
#define CANARY_GUARD_WRITES 3     // guard the first N coordinate writes with the canary, then trust the offset

static os_log_t gLog;
static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static int tLat, tLng, tValid, tCanary, tStatus = -1;
static BOOL gTokensOK, gDormant, gHookInstalled;
static _Atomic(double) gLat, gLng;
static _Atomic(int) gHave;         // 1 = a valid virtual coordinate is set
static _Atomic(unsigned) gWrites;  // number of coordinate rewrites performed

typedef void (*MSHookFunction_t)(void *symbol, void *replace, void **result);
typedef int (*CLClientGetLocation_t)(void *client, void *a1, void *out);
static CLClientGetLocation_t orig_CLClientGetLocation;

static void fbCanaryArm(void)    { if (tCanary) notify_set_state(tCanary, 1); }
static void fbCanaryDisarm(void) { if (tCanary) notify_set_state(tCanary, 0); }
static BOOL fbCanaryArmed(void)  { uint64_t v = 0; return tCanary && notify_get_state(tCanary, &v) == NOTIFY_STATUS_OK && v != 0; }

static void fbStatus(void) {
    if (tStatus == -1) { if (notify_register_check(K_STATUS, &tStatus) != NOTIFY_STATUS_OK) tStatus = -2; }
    if (tStatus < 0) return;
    uint64_t s = 0;
    if (gHookInstalled)             s |= 1u << 0;
    if (gDormant)                   s |= 1u << 1;
    if (gTokensOK)                  s |= 1u << 2;
    if (atomic_load(&gHave))        s |= 1u << 3;
    unsigned w = atomic_load(&gWrites);
    s |= (uint64_t)(w > 255 ? 255 : w) << 8;
    notify_set_state(tStatus, s);
    notify_post(K_STATUS);
}

// Read the coordinate from the notify-state channel; valid==0 means "off / nothing set".
static BOOL fbReadCoord(double *outLat, double *outLng) {
    if (!gTokensOK) return NO;
    uint64_t valid = 0;
    if (notify_get_state(tValid, &valid) != NOTIFY_STATUS_OK || valid == 0) return NO;
    uint64_t ul = 0, un = 0;
    if (notify_get_state(tLat, &ul) != NOTIFY_STATUS_OK) return NO;
    if (notify_get_state(tLng, &un) != NOTIFY_STATUS_OK) return NO;
    double lat = 0, lng = 0;
    memcpy(&lat, &ul, 8); memcpy(&lng, &un, 8);
    if (!isfinite(lat) || !isfinite(lng)) return NO;
    if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) return NO;
    if (lat == 0.0 && lng == 0.0) return NO;
    *outLat = lat; *outLng = lng; return YES;
}

static void fbRefresh(void) {
    double lat = 0, lng = 0;
    if (fbReadCoord(&lat, &lng)) { atomic_store(&gLat, lat); atomic_store(&gLng, lng); atomic_store(&gHave, 1); }
    else { atomic_store(&gHave, 0); }
    fbStatus();
}

// One-shot: capture the per-client push handler (client+0xf8) and CoreLocation's base, publish via notify so we can
// identify the push-delivery function offline. Read-only; runs inside our already-stable hook (no live instrumentation).
static atomic_flag gCapturedHandler = ATOMIC_FLAG_INIT;
static void fbCaptureHandler(void *client) {
    if (atomic_flag_test_and_set(&gCapturedHandler)) return;
    uint64_t cb = 0; memcpy(&cb, (char *)client + 0xf8, 8);
    uint64_t clbase = 0;
    Dl_info info;
    if (orig_CLClientGetLocation && dladdr((void *)orig_CLClientGetLocation, &info)) clbase = (uint64_t)(uintptr_t)info.dli_fbase;
    int tCb = -1, tBase = -1;
    if (notify_register_check("com.fembabe.geo.cbptr", &tCb) == NOTIFY_STATUS_OK) { notify_set_state(tCb, cb); }
    if (notify_register_check("com.fembabe.geo.clbase", &tBase) == NOTIFY_STATUS_OK) { notify_set_state(tBase, clbase); }
    notify_post("com.fembabe.geo.status");
    os_log(gLog, "FemBabeGeo: push handler cb=%p clbase=%p", (void *)cb, (void *)clbase);
}

// The hook: let locationd fill *out, then overwrite the coordinate with the virtual one.
static int fb_CLClientGetLocation(void *client, void *a1, void *out) {
    int r = orig_CLClientGetLocation(client, a1, out);
    if (client) fbCaptureHandler(client);
    if (r == 1 && out && !gDormant && atomic_load(&gHave)) {
        double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
        unsigned n = atomic_fetch_add(&gWrites, 1);
        BOOL guard = (n < CANARY_GUARD_WRITES);
        if (guard) fbCanaryArm();
        *(double *)((char *)out + COORD_OFF)       = lat;
        *(double *)((char *)out + COORD_OFF + 0x8) = lng;
        if (guard) { fbCanaryDisarm(); if (n == 0) os_log(gLog, "FemBabeGeo: rewrote fix -> %.6f, %.6f", lat, lng); }
    }
    return r;
}

__attribute__((constructor)) static void FBGeoInit(void) {
    @autoreleasepool {
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"locationd"]) return;
        gLog = os_log_create("com.fembabe.geo", "gps");

        // Canary token first, so we can detect a prior crash.
        if (notify_register_check(K_CANARY, &tCanary) != NOTIFY_STATUS_OK) tCanary = 0;
        if (fbCanaryArmed()) {
            // Crashed last launch. Stay dormant on EVERY subsequent launch (leave the canary armed) so we can never
            // crash-loop — one crash maximum, ever. Recovery is a deliberate clear of K_CANARY (next build / tooling).
            gDormant = YES;
            os_log_error(gLog, "FemBabeGeo: crash canary armed — permanently dormant until K_CANARY is cleared");
            fbStatus();
            return;
        }

        gTokensOK = (notify_register_check(K_LAT, &tLat) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_LNG, &tLng) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_VALID, &tValid) == NOTIFY_STATUS_OK);

        // Resolve MSHookFunction (ellekit) and the target export at runtime — no link-time dependency.
        MSHookFunction_t MSHookFunction = (MSHookFunction_t)dlsym(RTLD_DEFAULT, "MSHookFunction");
        void *target = dlsym(RTLD_DEFAULT, "CLClientGetLocation");
        if (!MSHookFunction || !target) {
            os_log_error(gLog, "FemBabeGeo: MSHookFunction=%p CLClientGetLocation=%p — cannot hook", MSHookFunction, target);
            fbStatus();
            return;
        }

        fbCanaryArm();  // guard the install itself
        MSHookFunction(target, (void *)fb_CLClientGetLocation, (void **)&orig_CLClientGetLocation);
        fbCanaryDisarm();
        gHookInstalled = (orig_CLClientGetLocation != NULL);
        os_log(gLog, "FemBabeGeo: v3 delivery hook installed=%d (CLClientGetLocation)", gHookInstalled);

        gQueue = dispatch_queue_create("com.fembabe.geo", DISPATCH_QUEUE_SERIAL);
        int token;
        notify_register_dispatch(K_UPD, &token, gQueue, ^(int t){ (void)t; @autoreleasepool { fbRefresh(); } });
        dispatch_async(gQueue, ^{ @autoreleasepool { fbRefresh(); } });

        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL_SECONDS * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL_SECONDS * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbRefresh(); } });
        dispatch_resume(gTimer);

        fbStatus();
    }
}
