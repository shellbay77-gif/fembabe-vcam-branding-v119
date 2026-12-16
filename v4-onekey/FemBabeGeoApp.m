// FemBabeGeoApp - part of the FemBabe package (same .deb). In-app virtual GPS.
//
// RootHide in-app path, modelled on SpecterCam's specter_gps (filter com.apple.UIKit): a dylib injected into every
// UIKit app that swizzles CoreLocation so the app sees the virtual coordinate directly. Reaches jailed App Store apps
// that RootHide is set to inject into (per-app toggle), including hardened ones.
//
// THE HOOK (learned by reverse-engineering specter_gps live): the chokepoint is NOT -[CLLocation coordinate]. It is
// -[CLLocationManager onClientEventLocation:forceMapMatching:type:] - the internal method where locationd's fix ENTERS
// the app's CLLocationManager, before it is handed to the app's delegate (locationManager:didUpdateLocations:) or read
// via .location. Swapping the CLLocation here means EVERY downstream read sees the fake. Swizzling the coordinate
// getter (our old approach) returned the right value when asked but never moved the displayed position, because the
// app's fix arrived through onClientEventLocation: untouched. SpecterCam hooks exactly this method (+ onClientEventBatch:,
// the public getters, and locationServicesEnabled); we mirror that set.
//
// A fresh CLLocation has nil sourceInformation, so isSimulatedBySoftware is NO - defeats the app-side anti-spoof flag.
//
// Coordinate channel (same as FemBabeGeo): FemBabeGeoBridge (SpringBoard) publishes the coordinate as notify(3) STATE
// on com.fembabe.gps.lat/.lng (double bits) + .valid (1/0), posting com.fembabe.gps.upd. Confirmed readable from inside
// the app sandbox. Always-on micro-jitter (fbApplyJitter) so the fix is never frozen.
//
// Safety: every hook no-ops (forwards the real args) when no valid virtual coordinate is set, so with the virtual GPS
// off the app behaves exactly as stock. A crash here only affects that one app, never the system.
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
// Diagnostics (so we can see inside hardened apps that block Frida): published as notify state by whichever app is
// actively receiving location. Read them from any attachable process (SpringBoard).
#define K_DFIRE   "com.fembabe.geoapp.fires"   // count of onClientEventLocation: calls
#define K_DSWAP   "com.fembabe.geoapp.swaps"   // count of successful coordinate swaps
#define K_DFLAG   "com.fembabe.geoapp.flag"    // bit0 fbActive, bit1 argIsCLLocation, bit2 fakeBuilt, bit3 batchFired
#define K_DARGCLS "com.fembabe.geoapp.argcls"  // first 8 bytes of arg1's class name (uint64)
#define K_DPROC   "com.fembabe.geoapp.proc"    // first 8 bytes of this process name (uint64)
#define K_DUPD    "com.fembabe.geoapp.updloc"  // count of -[CLUpdate location] hook calls (iOS18 modern path)
#define FB_POLL 3.0
#define FB_JITTER_DEFAULT_M 2.5

static os_log_t gLog;
static dispatch_queue_t gQ;
static dispatch_source_t gTimer;
static int tLat, tLng, tValid, tJit = -1;
static int tDFire = -1, tDSwap = -1, tDFlag = -1, tDArg = -1, tDProc = -1;
static BOOL gTokensOK;
static _Atomic(double) gLat, gLng;
static _Atomic(double) gJitterM = FB_JITTER_DEFAULT_M;
static _Atomic(int) gHave;
static _Atomic(unsigned) gFires, gSwaps;
static uint64_t gProcName8;

static uint64_t fbName8(const char *s) { uint64_t v = 0; if (s) memcpy(&v, s, strnlen(s, 8)); return v; }
static void fbDiag(id arg, BOOL active, BOOL isCL, BOOL built, BOOL batch) {
    if (tDFire >= 0) { notify_set_state(tDFire, atomic_load(&gFires)); }
    if (tDSwap >= 0) { notify_set_state(tDSwap, atomic_load(&gSwaps)); }
    if (tDFlag >= 0) {
        uint64_t f = (active?1:0) | (isCL?2:0) | (built?4:0) | (batch?8:0);
        notify_set_state(tDFlag, f);
    }
    if (tDArg >= 0 && arg) { notify_set_state(tDArg, fbName8(object_getClassName(arg))); }
    if (tDProc >= 0) { notify_set_state(tDProc, gProcName8); }   // which app is receiving location
}

// originals
static void (*gOrig_onClientEventLocation)(id, SEL, id, BOOL, id);
static void (*gOrig_onClientEventBatch)(id, SEL, id);
static id   (*gOrig_managerLocation)(id, SEL);
static id   (*gOrig_updateLocation)(id, SEL);   // -[CLUpdate location]
static int tDUpd = -1;
static _Atomic(unsigned) gUpdReads;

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

// Build a fresh fake CLLocation from a real one: swap coordinate (+jitter), keep the other fields so the app's
// kalman/map-matching stays happy. Fresh object => nil sourceInformation => isSimulatedBySoftware == NO.
static CLLocation *fbFakeFrom(CLLocation *real) {
    double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
    fbApplyJitter(&lat, &lng);
    CLLocationCoordinate2D c = CLLocationCoordinate2DMake(lat, lng);
    if (real && [real isKindOfClass:[CLLocation class]]) {
        return [[CLLocation alloc] initWithCoordinate:c
                                             altitude:real.altitude
                                   horizontalAccuracy:(real.horizontalAccuracy > 0 ? real.horizontalAccuracy : 5.0)
                                     verticalAccuracy:(real.verticalAccuracy > 0 ? real.verticalAccuracy : 5.0)
                                               course:real.course
                                                speed:(real.speed >= 0 ? real.speed : 0.0)
                                            timestamp:(real.timestamp ?: [NSDate date])];
    }
    return [[CLLocation alloc] initWithCoordinate:c altitude:0.0 horizontalAccuracy:5.0 verticalAccuracy:5.0
                                        timestamp:[NSDate date]];
}

// --- THE chokepoint: location ingestion into CLLocationManager ---
// Builds the replacement for whatever onClientEventLocation: delivers: on iOS 18 the arg is an NSArray of CLLocation
// (confirmed live: argcls == __NSArrayM); older paths pass a single CLLocation. Returns nil if nothing to swap.
static id fbReplacementFor(id location) {
    if ([location isKindOfClass:[CLLocation class]]) return fbFakeFrom((CLLocation *)location);
    if ([location isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)location;
        if (!arr.count) return nil;
        NSMutableArray *fakes = [NSMutableArray arrayWithCapacity:arr.count];
        BOOL any = NO;
        for (id o in arr) {
            if ([o isKindOfClass:[CLLocation class]]) { CLLocation *f = fbFakeFrom((CLLocation *)o); [fakes addObject:(f ?: o)]; if (f) any = YES; }
            else [fakes addObject:o];
        }
        return any ? fakes : nil;
    }
    return nil;
}

static void fb_onClientEventLocation(id self, SEL _cmd, id location, BOOL forceMapMatching, id type) {
    atomic_fetch_add(&gFires, 1);
    BOOL active = fbActive();
    id replacement = (active && location) ? fbReplacementFor(location) : nil;
    fbDiag(location, active, [location isKindOfClass:[CLLocation class]] || [location isKindOfClass:[NSArray class]], replacement != nil, NO);
    if (replacement) {
        atomic_fetch_add(&gSwaps, 1);
        gOrig_onClientEventLocation(self, _cmd, replacement, forceMapMatching, type);
        return;
    }
    gOrig_onClientEventLocation(self, _cmd, location, forceMapMatching, type);
}

// --- Batched (deferred) updates: swap every CLLocation in the batch array ---
static void fb_onClientEventBatch(id self, SEL _cmd, id batch) {
    if (tDFlag >= 0) notify_set_state(tDFlag, 8);
    if (fbActive() && batch) {
        @try {
            id replacement = fbReplacementFor(batch);
            if (replacement) { atomic_fetch_add(&gSwaps, 1); gOrig_onClientEventBatch(self, _cmd, replacement); return; }
        } @catch (__unused id e) {}
    }
    gOrig_onClientEventBatch(self, _cmd, batch);
}

// --- iOS 18 modern path: -[CLUpdate location] (CLLocationUpdate.liveUpdates reads this) ---
static id fb_updateLocation(id self, SEL _cmd) {
    id real = gOrig_updateLocation(self, _cmd);
    unsigned n = atomic_fetch_add(&gUpdReads, 1);
    if (tDUpd >= 0) notify_set_state(tDUpd, n + 1);
    if (fbActive()) {
        CLLocation *fake = fbFakeFrom([real isKindOfClass:[CLLocation class]] ? (CLLocation *)real : nil);
        if (fake) return fake;
    }
    return real;
}

// --- Public getter: -[CLLocationManager location] ---
static id fb_managerLocation(id self, SEL _cmd) {
    if (fbActive()) {
        id real = gOrig_managerLocation(self, _cmd);
        CLLocation *fake = fbFakeFrom([real isKindOfClass:[CLLocation class]] ? (CLLocation *)real : nil);
        if (fake) return fake;
    }
    return gOrig_managerLocation(self, _cmd);
}

static void fbSwizzle(Class cls, SEL sel, IMP repl, void *outOrig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { os_log_error(gLog, "FemBabeGeoApp: method %{public}s not found", sel_getName(sel)); return; }
    *(IMP *)outOrig = method_getImplementation(m);
    method_setImplementation(m, repl);
}

__attribute__((constructor)) static void FBGeoAppInit(void) {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
        if ([proc isEqualToString:@"locationd"]) return;
        gLog = os_log_create("com.fembabe.geo", "app");

        gTokensOK = (notify_register_check(K_LAT, &tLat) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_LNG, &tLng) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_VALID, &tValid) == NOTIFY_STATUS_OK);
        if (!gTokensOK) { os_log_error(gLog, "FemBabeGeoApp: notify tokens failed"); return; }
        if (notify_register_check(K_JIT, &tJit) != NOTIFY_STATUS_OK) tJit = -1;
        notify_register_check(K_DFIRE, &tDFire);
        notify_register_check(K_DSWAP, &tDSwap);
        notify_register_check(K_DFLAG, &tDFlag);
        notify_register_check(K_DARGCLS, &tDArg);
        gProcName8 = fbName8([proc UTF8String]);
        notify_register_check(K_DPROC, &tDProc);

        notify_register_check(K_DUPD, &tDUpd);

        Class clm = objc_getClass("CLLocationManager");
        fbSwizzle(clm, @selector(onClientEventLocation:forceMapMatching:type:), (IMP)fb_onClientEventLocation, &gOrig_onClientEventLocation);
        fbSwizzle(clm, @selector(onClientEventBatch:), (IMP)fb_onClientEventBatch, &gOrig_onClientEventBatch);
        fbSwizzle(clm, @selector(location), (IMP)fb_managerLocation, &gOrig_managerLocation);

        // iOS 18 modern async-sequence path: CLLocationUpdate.liveUpdates reads -[CLUpdate location].
        Class clupd = objc_getClass("CLUpdate");
        if (clupd) fbSwizzle(clupd, @selector(location), (IMP)fb_updateLocation, &gOrig_updateLocation);

        gQ = dispatch_queue_create("com.fembabe.geo.app", DISPATCH_QUEUE_SERIAL);
        int token;
        notify_register_dispatch(K_UPD, &token, gQ, ^(int t){ (void)t; @autoreleasepool { fbRefresh(); } });
        dispatch_async(gQ, ^{ @autoreleasepool { fbRefresh(); } });

        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQ);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbRefresh(); } });
        dispatch_resume(gTimer);

        os_log(gLog, "FemBabeGeoApp: installed in %{public}@ (ingest=%d batch=%d loc=%d)",
               proc, gOrig_onClientEventLocation != NULL, gOrig_onClientEventBatch != NULL, gOrig_managerLocation != NULL);
    }
}
