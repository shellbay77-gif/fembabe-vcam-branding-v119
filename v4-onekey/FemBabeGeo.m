// FemBabeGeo - part of the FemBabe package (same .deb). Loaded ONLY into locationd.
//
// Daemon-layer virtual GPS, v4: hook the XPC SERIALIZER. Every location locationd delivers to an app leaves the
// daemon as an NSSecureCoding archive, and the single chokepoint is -[CLLocation encodeWithCoder:]. We swizzle it
// (ObjC method_setImplementation - safe, no PAC/C-function risk): when a virtual coordinate is set, encode a fresh
// FAKE CLLocation (coordinate swapped, other fields kept) instead of the real one. The real object is never mutated.
// This reaches every app, including RootHide-blacklisted ones that block in-app injection, with no simulation
// machinery. (Approach confirmed by the open-source GeoShim tweak, which hooks the same point.)
//   - v1/v2 (CLSimulationControllerAdapter): crashed locationd. Dead.
//   - v3 (CLClientGetLocation): pull-only; never reached push-based apps. Kept here as a harmless belt-and-suspenders.
//   - The client+0xf8 callback (locationd+0x92cd0): provider-context events, not the fix. Red herring.
// A fresh CLLocation has nil sourceInformation, which also sidesteps the isSimulatedBySoftware anti-spoof flag.
//
// Coordinate channel (unchanged): locationd's sandbox blocks /var/tmp/com.apple.avfcache, so FemBabeGeoBridge (in
// SpringBoard) republishes the coordinate as notify(3) STATE: com.fembabe.gps.lat/.lng (double bits), .valid (1/0),
// .upd (posted on change). We cache it; the hooks read the cache.
//
// Safety - notify-state crash canary (survives locationd's on-demand restarts via notifyd). Armed only for the
// microsecond window around each risky op (hook installs; first few encodes). If found armed at load -> permanently
// dormant (one crash maximum, ever) until the canary is cleared.
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>
#include <string.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdint.h>
#include <mach/mach_time.h>

#define K_LAT    "com.fembabe.gps.lat"
#define K_LNG    "com.fembabe.gps.lng"
#define K_VALID  "com.fembabe.gps.valid"
#define K_UPD    "com.fembabe.gps.upd"
#define K_JIT    "com.fembabe.gps.jitm"   // optional override: jitter amplitude in metres (double bits); <=0 = off
#define K_CANARY "com.fembabe.geo.canary"
#define K_STATUS "com.fembabe.geo.status"
#define COORD_OFF 0x64            // coordinate offset in CLClientGetLocation's out struct (pull hook)
#define FB_POLL_SECONDS 3.0
#define CANARY_GUARD 3
#define FB_JITTER_DEFAULT_M 2.5

static os_log_t gLog;
static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static int tLat, tLng, tValid, tCanary, tStatus = -1, tJit = -1;
static BOOL gTokensOK, gDormant, gEncodeHooked, gPullHooked;
static _Atomic(double) gLat, gLng;
static _Atomic(double) gJitterM = FB_JITTER_DEFAULT_M;
static _Atomic(int) gHave;
static _Atomic(unsigned) gEncWrites, gPullWrites;

// Always-on micro-jitter: smooth, bounded (~A metres) wander + fine flutter, added at delivery so the fix is never
// frozen (a dead-still coordinate is a classic spoof tell). Shared shape with FemBabeGeoApp's fbApplyJitter.
static double fbNowSec(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e9;
}
static void fbApplyJitter(double *lat, double *lng) {
    double A = atomic_load(&gJitterM);
    if (!(A > 0) || !isfinite(*lat) || !isfinite(*lng)) return;
    double t = fbNowSec();
    double mPerDegLat = 111320.0;
    double mPerDegLng = 111320.0 * cos(*lat * M_PI / 180.0);
    if (fabs(mPerDegLng) < 1.0) mPerDegLng = (mPerDegLng < 0 ? -1.0 : 1.0);
    double dN = A * (0.6 * sin(t * 0.17) + 0.4 * sin(t * 0.047 + 1.3)) + A * 0.02 * sin(t * 6.3);
    double dE = A * (0.6 * cos(t * 0.19 + 0.7) + 0.4 * cos(t * 0.053)) + A * 0.02 * cos(t * 5.7 + 0.4);
    *lat += dN / mPerDegLat;
    *lng += dE / mPerDegLng;
}

typedef void (*MSHookFunction_t)(void *symbol, void *replace, void **result);
typedef int (*CLClientGetLocation_t)(void *client, void *a1, void *out);
static CLClientGetLocation_t orig_CLClientGetLocation;
static IMP gEncodeOrig;

static void fbCanaryArm(void)    { if (tCanary) notify_set_state(tCanary, 1); }
static void fbCanaryDisarm(void) { if (tCanary) notify_set_state(tCanary, 0); }
static BOOL fbCanaryArmed(void)  { uint64_t v = 0; return tCanary && notify_get_state(tCanary, &v) == NOTIFY_STATUS_OK && v != 0; }

static void fbStatus(void) {
    if (tStatus == -1) { if (notify_register_check(K_STATUS, &tStatus) != NOTIFY_STATUS_OK) tStatus = -2; }
    if (tStatus < 0) return;
    uint64_t s = 0;
    if (gEncodeHooked)       s |= 1u << 0;
    if (gDormant)            s |= 1u << 1;
    if (gTokensOK)           s |= 1u << 2;
    if (atomic_load(&gHave)) s |= 1u << 3;
    if (gPullHooked)         s |= 1u << 4;
    unsigned w = atomic_load(&gEncWrites);
    s |= (uint64_t)(w > 0xffff ? 0xffff : w) << 8;
    notify_set_state(tStatus, s);
    notify_post(K_STATUS);
}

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
    else atomic_store(&gHave, 0);
    if (tJit >= 0) {
        uint64_t jb = 0; double jm = 0;
        if (notify_get_state(tJit, &jb) == NOTIFY_STATUS_OK) {
            memcpy(&jm, &jb, 8);
            if (isfinite(jm) && jm >= 0.0 && jm <= 1000.0 && jb != 0) atomic_store(&gJitterM, jm);
        }
    }
    fbStatus();
}

// Diagnostic: record who calls encodeWithCoder (first 4 distinct call sites) so we can tell offline whether these
// encodes are the app-delivery path or internal archiving. Published as notify state (function return addresses +
// the containing module base); timing-independent.
static _Atomic(unsigned) gCallerIdx;
static void fbCaptureCaller(void *ret) {
    unsigned i = atomic_fetch_add(&gCallerIdx, 1);
    if (i >= 4) return;
    Dl_info info; uint64_t base = 0;
    if (dladdr(ret, &info)) base = (uint64_t)(uintptr_t)info.dli_fbase;
    char key[48]; snprintf(key, sizeof key, "com.fembabe.geo.caller%u", i);
    int t = -1;
    if (notify_register_check(key, &t) == NOTIFY_STATUS_OK) notify_set_state(t, (uint64_t)(uintptr_t)ret);
    if (i == 0) { int tb = -1; if (notify_register_check("com.fembabe.geo.callerbase", &tb) == NOTIFY_STATUS_OK) notify_set_state(tb, base); }
    notify_post(K_STATUS);
    os_log(gLog, "FemBabeGeo: encode caller[%u] ret=%p base=%p", i, ret, (void *)base);
}

// --- Push path: -[CLLocation encodeWithCoder:] ---
static void fb_encodeWithCoder(id self, SEL _cmd, id coder) {
    fbCaptureCaller(__builtin_return_address(0));
    if (!gDormant && atomic_load(&gHave)) {
        CLLocation *real = (CLLocation *)self;
        CLLocationCoordinate2D rc = real.coordinate;
        if (CLLocationCoordinate2DIsValid(rc)) {
            double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
            fbApplyJitter(&lat, &lng);
            CLLocationCoordinate2D c = CLLocationCoordinate2DMake(lat, lng);
            CLLocation *fake = [[CLLocation alloc] initWithCoordinate:c
                                                             altitude:real.altitude
                                                   horizontalAccuracy:(real.horizontalAccuracy > 0 ? real.horizontalAccuracy : 5.0)
                                                     verticalAccuracy:(real.verticalAccuracy > 0 ? real.verticalAccuracy : 5.0)
                                                            timestamp:(real.timestamp ?: [NSDate date])];
            if (fake) {
                unsigned n = atomic_fetch_add(&gEncWrites, 1);
                BOOL guard = (n < CANARY_GUARD);
                if (guard) fbCanaryArm();
                ((void (*)(id, SEL, id))gEncodeOrig)(fake, _cmd, coder);
                if (guard) { fbCanaryDisarm(); if (n == 0) { os_log(gLog, "FemBabeGeo: encoded fake fix %.6f, %.6f", lat, lng); fbStatus(); } }
                return;
            }
        }
    }
    ((void (*)(id, SEL, id))gEncodeOrig)(self, _cmd, coder);
}

// --- Pull path (belt-and-suspenders): CLClientGetLocation ---
static int fb_CLClientGetLocation(void *client, void *a1, void *out) {
    int r = orig_CLClientGetLocation(client, a1, out);
    if (r == 1 && out && !gDormant && atomic_load(&gHave)) {
        double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
        fbApplyJitter(&lat, &lng);
        unsigned n = atomic_fetch_add(&gPullWrites, 1);
        BOOL guard = (n < CANARY_GUARD);
        if (guard) fbCanaryArm();
        *(double *)((char *)out + COORD_OFF)       = lat;
        *(double *)((char *)out + COORD_OFF + 0x8) = lng;
        if (guard) fbCanaryDisarm();
    }
    return r;
}

__attribute__((constructor)) static void FBGeoInit(void) {
    @autoreleasepool {
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"locationd"]) return;
        gLog = os_log_create("com.fembabe.geo", "gps");

        if (notify_register_check(K_CANARY, &tCanary) != NOTIFY_STATUS_OK) tCanary = 0;
        if (fbCanaryArmed()) {
            gDormant = YES;
            os_log_error(gLog, "FemBabeGeo: crash canary armed — permanently dormant until K_CANARY cleared");
            fbStatus();
            return;
        }

        gTokensOK = (notify_register_check(K_LAT, &tLat) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_LNG, &tLng) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_VALID, &tValid) == NOTIFY_STATUS_OK);
        if (notify_register_check(K_JIT, &tJit) != NOTIFY_STATUS_OK) tJit = -1;

        // Push hook: swizzle -[CLLocation encodeWithCoder:] (the XPC serializer).
        Class clLoc = objc_getClass("CLLocation");
        Method mEnc = clLoc ? class_getInstanceMethod(clLoc, @selector(encodeWithCoder:)) : NULL;
        if (mEnc) {
            fbCanaryArm();
            gEncodeOrig = method_getImplementation(mEnc);
            method_setImplementation(mEnc, (IMP)fb_encodeWithCoder);
            fbCanaryDisarm();
            gEncodeHooked = YES;
        } else {
            os_log_error(gLog, "FemBabeGeo: -[CLLocation encodeWithCoder:] not found");
        }

        // Pull hook (coverage for requestLocation-style apps): CLClientGetLocation via ellekit.
        MSHookFunction_t MSHookFunction = (MSHookFunction_t)dlsym(RTLD_DEFAULT, "MSHookFunction");
        void *pullTarget = dlsym(RTLD_DEFAULT, "CLClientGetLocation");
        if (MSHookFunction && pullTarget) {
            fbCanaryArm();
            MSHookFunction(pullTarget, (void *)fb_CLClientGetLocation, (void **)&orig_CLClientGetLocation);
            fbCanaryDisarm();
            gPullHooked = (orig_CLClientGetLocation != NULL);
        }

        os_log(gLog, "FemBabeGeo: v4 installed (encode=%d pull=%d)", gEncodeHooked, gPullHooked);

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
