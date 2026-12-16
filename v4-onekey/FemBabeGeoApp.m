// FemBabeGeoApp - part of the FemBabe package (same .deb). In-app virtual GPS.
//
// This is the RootHide in-app path, modelled on SpecterCam's specter_gps (filter com.apple.UIKit): a dylib injected
// into every UIKit app that swizzles CoreLocation so the app sees the virtual coordinate directly. The locationd-side
// FemBabeGeo.dylib (the XPC-serializer hook) handles Apple apps and anything we can reach at the daemon layer; this
// dylib covers jailed App Store apps that RootHide allows injection into (per-app toggle in the RootHide app). The
// two are complementary and both read the same coordinate channel, so whichever path an app uses, it gets spoofed.
//
// Packaging adds <dylib>.roothidepatch -> /usr/lib/DynamicPatches/AutoPatches.dylib and jbctl trustcache add so the
// dylib loads under RootHide; RootHide only injects into an App Store app once that app is enabled in its App List.
//
// Coordinate channel (same as FemBabeGeo): FemBabeGeoBridge (SpringBoard) publishes the chosen coordinate as notify(3)
// STATE on com.fembabe.gps.lat/.lng (double bit patterns) + .valid (1/0), posting com.fembabe.gps.upd on change. We
// cache it. notify is a mach service, readable from inside the app sandbox.
//
// Always-on micro-jitter (fbApplyJitter): a smooth, bounded wander (~gJitterM metres, default 2.5 m) plus a fine
// flutter, added at read time so the reported fix is never frozen - real GPS never reports a perfectly static point,
// and a dead-still coordinate is a classic spoof tell. Applied in exactly one place: -[CLLocation coordinate].
//
// Safety: all hooks no-op (call through to the original) whenever no valid virtual coordinate is set, so with the
// virtual GPS off the app behaves exactly as stock. A crash here only affects that one app, never the system.
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>
#include <string.h>
#include <stdatomic.h>
#include <mach/mach_time.h>

#define K_LAT   "com.fembabe.gps.lat"
#define K_LNG   "com.fembabe.gps.lng"
#define K_VALID "com.fembabe.gps.valid"
#define K_UPD   "com.fembabe.gps.upd"
#define K_JIT   "com.fembabe.gps.jitm"   // optional override: jitter amplitude in metres (double bits); <=0 = off
#define FB_POLL 3.0
#define FB_JITTER_DEFAULT_M 2.5

static os_log_t gLog;
static dispatch_queue_t gQ;
static dispatch_source_t gTimer;
static int tLat, tLng, tValid, tJit = -1;
static BOOL gTokensOK;
static _Atomic(double) gLat, gLng;
static _Atomic(double) gJitterM = FB_JITTER_DEFAULT_M;
static _Atomic(int) gHave;

static IMP gLocOrig;        // -[CLLocationManager location]
static IMP gCoordOrig;      // -[CLLocation coordinate]

static double fbNowSec(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e9;
}

// Smooth, bounded (~A metres) wander + fine flutter, so the fix is always subtly moving but never drifts off the pin.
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
}

static BOOL fbActive(void) { return atomic_load(&gHave) != 0; }

// --- -[CLLocation coordinate] : the single jitter + override site ---
static CLLocationCoordinate2D fb_coordinate(id self, SEL _cmd) {
    if (fbActive()) {
        double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
        fbApplyJitter(&lat, &lng);
        return CLLocationCoordinate2DMake(lat, lng);
    }
    return ((CLLocationCoordinate2D (*)(id, SEL))gCoordOrig)(self, _cmd);
}

// --- -[CLLocationManager location] : hand back a fresh fake fix (its .coordinate flows through fb_coordinate) ---
static id fb_managerLocation(id self, SEL _cmd) {
    if (fbActive()) {
        double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
        CLLocation *fake = [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(lat, lng)
                                                         altitude:0.0
                                               horizontalAccuracy:5.0
                                                 verticalAccuracy:5.0
                                                        timestamp:[NSDate date]];
        if (fake) return fake;
    }
    return ((id (*)(id, SEL))gLocOrig)(self, _cmd);
}

static void fbSwizzle(Class cls, SEL sel, IMP repl, IMP *outOrig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { os_log_error(gLog, "FemBabeGeoApp: method %s not found", sel_getName(sel)); return; }
    *outOrig = method_getImplementation(m);
    method_setImplementation(m, repl);
}

__attribute__((constructor)) static void FBGeoAppInit(void) {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
        // UIKit also loads into a few system agents; stay out of locationd (no UIKit anyway) and don't double up.
        if ([proc isEqualToString:@"locationd"]) return;
        gLog = os_log_create("com.fembabe.geo", "app");

        gTokensOK = (notify_register_check(K_LAT, &tLat) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_LNG, &tLng) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_VALID, &tValid) == NOTIFY_STATUS_OK);
        if (!gTokensOK) { os_log_error(gLog, "FemBabeGeoApp: notify tokens failed"); return; }
        if (notify_register_check(K_JIT, &tJit) != NOTIFY_STATUS_OK) tJit = -1;

        fbSwizzle(objc_getClass("CLLocation"), @selector(coordinate), (IMP)fb_coordinate, &gCoordOrig);
        fbSwizzle(objc_getClass("CLLocationManager"), @selector(location), (IMP)fb_managerLocation, &gLocOrig);

        gQ = dispatch_queue_create("com.fembabe.geo.app", DISPATCH_QUEUE_SERIAL);
        int token;
        notify_register_dispatch(K_UPD, &token, gQ, ^(int t){ (void)t; @autoreleasepool { fbRefresh(); } });
        dispatch_async(gQ, ^{ @autoreleasepool { fbRefresh(); } });

        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQ);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbRefresh(); } });
        dispatch_resume(gTimer);

        os_log(gLog, "FemBabeGeoApp: installed in %{public}@ (coord=%d loc=%d)",
               proc, gCoordOrig != NULL, gLocOrig != NULL);
    }
}
