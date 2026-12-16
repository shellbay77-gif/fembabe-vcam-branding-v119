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
#include <stdlib.h>
#include <mach/mach_time.h>

#define K_LAT    "com.fembabe.gps.lat"
#define K_LNG    "com.fembabe.gps.lng"
#define K_VALID  "com.fembabe.gps.valid"
#define K_UPD    "com.fembabe.gps.upd"
#define K_JIT    "com.fembabe.gps.jitm"   // optional override: jitter amplitude in metres (double bits); <=0 = off
#define K_CANARY "com.fembabe.geo.canary"
#define K_STATUS "com.fembabe.geo.status"
#define K_BUILD  "com.fembabe.geo.build"    // build that last ran; a NEW build clears a tripped canary for one retry
#define FB_BUILD 147
#define K_DORMANT "com.fembabe.geo.dormant"  // Stage 2 diag: 1 = canary tripped, hooks skipped
#define K_SEEN    "com.fembabe.geo.seen"     // Stage 2 diag: bplist00 location messages inspected
#define K_FLIPPED "com.fembabe.geo.flipped"  // Stage 2 diag: fromSimulationController 1->0 flips performed
#define COORD_OFF 0x64            // coordinate offset in CLClientLocation struct (pull hook + sanitizer validation)
#define SIMFLAG_OFF 152           // fromSimulationController offset in the 156-byte CLClientLocation Locations NSData
#define CLLOC_NSDATA_LEN 156      // size of the serialized CLClientLocation inside the bplist "Locations" NSData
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

static void fbCanaryArm(void);     // defined below
static void fbCanaryDisarm(void);  // defined below

// --- Stage 2: locationd XPC bplist sanitizer (clears isSimulatedBySoftware for RootHide-blacklisted apps) ---
// iOS18 locationd delivers to uninjected apps by packing CLClientLocation into a bplist00 NSKeyedArchiver dict under
// XPC key kCLConnectionMessageInfoKey = {"Locations": <156-byte NSData>, "LocationCount": N}. FemBabeGeoSim feeds the
// fake COORDINATE via CLSimulationManager, but locationd stamps fromSimulationController=1 in that NSData, so blacklisted
// apps (DoorDash dispatch) drop the fix. We only need to flip that one byte 1->0. We NEVER change the coordinate (the
// simulation already set it), the blob length, or any other XPC traffic.
typedef void *(*xpc_data_create_t)(const void *, size_t);
typedef void  (*xpc_dict_set_data_t)(void *, const char *, const void *, size_t);
static xpc_data_create_t   orig_xpc_data_create;
static xpc_dict_set_data_t orig_xpc_dict_set_data;
static BOOL gXpcHooked;
static _Atomic(unsigned) gSeen, gFlipped;
static int tDormant = -1, tSeen = -1, tFlipped = -1;
static __thread int gInHook;

// Strictly validate a candidate blob and flip fromSimulationController (1->0) in every embedded 156-byte
// CLClientLocation. Returns the number of flips. Only ever writes a single 1->0 byte; never changes length.
static unsigned fbSanitizeBplist(uint8_t *buf, size_t len) {
    if (len < 200 || len > 4096) return 0;
    if (memcmp(buf, "bplist00", 8) != 0) return 0;
    unsigned flips = 0;
    // A 156-byte bplist data object is encoded as marker 0x4F (data, length follows) 0x10 (int, 1 byte) 0x9C (156).
    for (size_t i = 0; i + 3 + CLLOC_NSDATA_LEN <= len; i++) {
        if (buf[i] != 0x4F || buf[i+1] != 0x10 || buf[i+2] != (uint8_t)CLLOC_NSDATA_LEN) continue;
        uint8_t *d = buf + i + 3;   // the 156-byte CLClientLocation Locations NSData
        // Confirm it's really a CLClientLocation: coordinate doubles at +0x64/+0x6c must be a plausible lat/lng.
        double lat, lng; memcpy(&lat, d + COORD_OFF, 8); memcpy(&lng, d + COORD_OFF + 8, 8);
        if (!isfinite(lat) || !isfinite(lng)) continue;
        if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) continue;
        if (lat == 0.0 && lng == 0.0) continue;
        // Flip fromSimulationController ONLY if it is strictly 1 (never touch 0 or unexpected values).
        if (d[SIMFLAG_OFF] == 1) { d[SIMFLAG_OFF] = 0; flips++; }
    }
    return flips;
}

static void fbPublishSan(void) {
    if (tDormant < 0) { if (notify_register_check(K_DORMANT, &tDormant) != NOTIFY_STATUS_OK) tDormant = -2; }
    if (tSeen    < 0) { if (notify_register_check(K_SEEN, &tSeen) != NOTIFY_STATUS_OK) tSeen = -2; }
    if (tFlipped < 0) { if (notify_register_check(K_FLIPPED, &tFlipped) != NOTIFY_STATUS_OK) tFlipped = -2; }
    if (tDormant >= 0) notify_set_state(tDormant, gDormant ? 1 : 0);
    if (tSeen    >= 0) notify_set_state(tSeen, atomic_load(&gSeen));
    if (tFlipped >= 0) notify_set_state(tFlipped, atomic_load(&gFlipped));
}

// Sanitize a copy (never the caller's buffer) and return via the original. Shared by both XPC entrypoints.
static void *fbSanitizeThenCreate(const void *bytes, size_t length) {
    atomic_fetch_add(&gSeen, 1);
    void *copy = malloc(length);
    if (!copy) return orig_xpc_data_create(bytes, length);
    memcpy(copy, bytes, length);
    unsigned f = fbSanitizeBplist((uint8_t *)copy, length);
    void *r;
    if (f) {
        unsigned n = atomic_fetch_add(&gFlipped, f);
        BOOL guard = (n < CANARY_GUARD);
        if (guard) fbCanaryArm();
        r = orig_xpc_data_create(copy, length);
        if (guard) { fbCanaryDisarm(); if (n == 0) { os_log(gLog, "FemBabeGeo: sanitized bplist (flipped %u sim-flags)", f); fbPublishSan(); } }
    } else {
        r = orig_xpc_data_create(bytes, length);   // nothing to change: use the original bytes unmodified
    }
    free(copy);
    return r;
}

static void *fb_xpc_data_create(const void *bytes, size_t length) {
    if (!gInHook && !gDormant && atomic_load(&gHave) && bytes && length >= 200 && length <= 4096 &&
        memcmp(bytes, "bplist00", 8) == 0) {
        gInHook = 1;
        void *r = fbSanitizeThenCreate(bytes, length);
        gInHook = 0;
        return r;
    }
    return orig_xpc_data_create(bytes, length);
}

static void fb_xpc_dict_set_data(void *xdict, const char *key, const void *bytes, size_t length) {
    if (!gInHook && !gDormant && atomic_load(&gHave) && bytes && length >= 200 && length <= 4096 &&
        memcmp(bytes, "bplist00", 8) == 0) {
        gInHook = 1;
        atomic_fetch_add(&gSeen, 1);
        void *copy = malloc(length);
        if (copy) {
            memcpy(copy, bytes, length);
            unsigned f = fbSanitizeBplist((uint8_t *)copy, length);
            if (f) {
                unsigned n = atomic_fetch_add(&gFlipped, f);
                BOOL guard = (n < CANARY_GUARD);
                if (guard) fbCanaryArm();
                orig_xpc_dict_set_data(xdict, key, copy, length);
                if (guard) { fbCanaryDisarm(); if (n == 0) fbPublishSan(); }
                free(copy); gInHook = 0; return;
            }
            free(copy);
        }
        gInHook = 0;
    }
    orig_xpc_dict_set_data(xdict, key, bytes, length);
}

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
    fbPublishSan();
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
        // Build-aware canary: if it is armed but this is a NEWER build than the one that tripped it, clear it and give
        // the fixed build exactly one retry. If the same build tripped it, stay dormant (genuine crash loop).
        int tBuild = -1; uint64_t storedBuild = 0;
        if (notify_register_check(K_BUILD, &tBuild) == NOTIFY_STATUS_OK) notify_get_state(tBuild, &storedBuild);
        if (fbCanaryArmed()) {
            if ((unsigned)storedBuild != FB_BUILD) {
                fbCanaryDisarm();
                os_log(gLog, "FemBabeGeo: canary armed under build %llu, this is build %u — clearing for one retry",
                       (unsigned long long)storedBuild, FB_BUILD);
            } else {
                gDormant = YES;
                os_log_error(gLog, "FemBabeGeo: crash canary armed (same build %u) — permanently dormant", FB_BUILD);
                fbStatus();
                fbPublishSan();
                return;
            }
        }
        if (tBuild >= 0) notify_set_state(tBuild, FB_BUILD);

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

        // Stage 2: XPC bplist sanitizer - flip fromSimulationController 1->0 for RootHide-blacklisted apps.
        void *xdc = dlsym(RTLD_DEFAULT, "xpc_data_create");
        void *xsd = dlsym(RTLD_DEFAULT, "xpc_dictionary_set_data");
        if (MSHookFunction && xdc) {
            fbCanaryArm();
            MSHookFunction(xdc, (void *)fb_xpc_data_create, (void **)&orig_xpc_data_create);
            fbCanaryDisarm();
        }
        if (MSHookFunction && xsd) {
            fbCanaryArm();
            MSHookFunction(xsd, (void *)fb_xpc_dict_set_data, (void **)&orig_xpc_dict_set_data);
            fbCanaryDisarm();
        }
        gXpcHooked = (orig_xpc_data_create != NULL) || (orig_xpc_dict_set_data != NULL);
        fbPublishSan();

        os_log(gLog, "FemBabeGeo: v4 installed (encode=%d pull=%d xpc=%d)", gEncodeHooked, gPullHooked, gXpcHooked);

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
