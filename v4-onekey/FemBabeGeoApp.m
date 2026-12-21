// FemBabeGeoApp - part of the FemBabe package (same .deb). In-app virtual GPS.
//
// RootHide in-app path, modelled on SpecterCam's specter_gps (filter com.apple.UIKit): injected into every UIKit app,
// swizzles CoreLocation so the app sees the virtual coordinate. Reaches jailed App Store apps RootHide injects into.
//
// Architecture (reverse-engineered from the working SpecterCam specter_gps + GPT ARM64 emulation of its scheduler):
//   PASSIVE swap  - when locationd delivers a fix, replace it with a fake before the app sees it:
//       -[CLLocationManager onClientEventLocation:forceMapMatching:type:]  (iOS18 delivers an NSArray of CLLocation)
//       -[CLLocationManager onClientEventBatch:]                            (deferred/batched)
//       -[CLLocationManager location]                                      (pull getter)
//       -[CLUpdate location]                                               (iOS18 CLLocationUpdate.liveUpdates path)
//   ACTIVE delivery (the piece 4.0.143 lacked) - don't just edit fixes that arrive; PUSH our own:
//       hook startUpdatingLocation / requestLocation -> remember the manager in a weak table
//       hook stopUpdatingLocation -> forget it
//       a 1s scheduler builds a fresh fake CLLocation and calls the ORIGINAL onClientEventLocation handler on each
//       tracked manager, so the app keeps following the spoof even when the device is stationary / locationd is quiet
//       and for one-shot requestLocation.
//   ANTI-FREEZE / ANTI-SPOOF:
//       -[CLUpdate isStationary]/[stationary] -> NO (a "stationary" fix makes map apps freeze the dot)
//       fresh NSDate timestamp on every fake (stale timestamps get rejected)
//       fresh CLLocation => nil sourceInformation => isSimulatedBySoftware == NO
//       +/- locationServicesEnabled -> YES ; CLVisit coordinate/horizontalAccuracy spoofed
//
// Coordinate channel: FemBabeGeoBridge (SpringBoard) publishes coord as notify(3) STATE com.fembabe.gps.lat/.lng/.valid.
// Always-on micro-jitter so the fix is never frozen. Every hook no-ops (forwards real) when virtual GPS is off.
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>
#include <string.h>
#include <stdatomic.h>
#include <mach/mach_time.h>
#include <unistd.h>
#include <time.h>

#define K_LAT   "com.fembabe.gps.lat"
#define K_LNG   "com.fembabe.gps.lng"
#define K_VALID "com.fembabe.gps.valid"
#define K_UPD   "com.fembabe.gps.upd"
#define K_JIT   "com.fembabe.gps.jitm"
#define K_DFIRE   "com.fembabe.geoapp.fires"
#define K_DSWAP   "com.fembabe.geoapp.swaps"
#define K_DFLAG   "com.fembabe.geoapp.flag"    // bit0 active, bit1 handled-type, bit2 built, bit3 batch
#define K_DARGCLS "com.fembabe.geoapp.argcls"
#define K_DPROC   "com.fembabe.geoapp.proc"
#define K_DUPD    "com.fembabe.geoapp.updloc"  // count of -[CLUpdate location] reads
#define K_DPUSH   "com.fembabe.geoapp.push"    // count of scheduler synthetic events delivered
#define K_DTRACK  "com.fembabe.geoapp.track"   // number of tracked managers
#define FB_POLL 3.0
#define FB_SCHED 1.0
#define FB_JITTER_DEFAULT_M 2.5
#define FB_BUILD 145
// Per-bundle diagnostics: keyed by bundle id so Sygic's state is readable without attaching Frida to Sygic, and never
// overwritten by another app. Keys: com.fembabe.ga.<bundleid>.{boot,inst,hb,lat,lng,loc}
//   boot = FB_BUILD once the constructor ran (proves the dylib executes in this bundle)
//   inst = install bitmask: b0 tokensOK, b1 onClientEventLocation hooked, b2 CLUpdate.location hooked,
//          b3 startUpdatingLocation hooked, b4 location-getter hooked
//   hb   = heartbeat counter (3s timer) - proves the dylib is alive even with no location activity
//   lat/lng = the coordinate this process read locally (double bits), when active
//   loc  = packed: fires[0:15] swaps[16:31] pushes[32:47] tracked[48:55] updReads[56:62] active(b63)

static os_log_t gLog;
static dispatch_queue_t gQ;
static dispatch_source_t gTimer, gSched;
static int tLat, tLng, tValid, tJit = -1;
static int tDFire = -1, tDSwap = -1, tDFlag = -1, tDArg = -1, tDProc = -1, tDUpd = -1, tDPush = -1, tDTrack = -1;
static BOOL gTokensOK;
static _Atomic(double) gLat, gLng;
static _Atomic(double) gJitterM = FB_JITTER_DEFAULT_M;
static _Atomic(int) gHave;
static _Atomic(unsigned) gFires, gSwaps, gUpdReads, gPushes, gHb;
static uint64_t gProcName8;

// per-bundle diagnostic tokens
static char gKeyPfx[160];
static int tBoot = -1, tInst = -1, tHb = -1, tPLat = -1, tPLng = -1, tLoc = -1, tPid = -1;
static int fbRegPfx(const char *suffix) {
    char k[200]; snprintf(k, sizeof k, "%s%s", gKeyPfx, suffix);
    int t = -1; return (notify_register_check(k, &t) == NOTIFY_STATUS_OK) ? t : -1;
}
static void fbPublishProc(void);   // forward decl (fbRefresh calls it)

static NSHashTable *gManagers;          // weakly-held CLLocationManagers that have startUpdatingLocation/requestLocation
static SEL gSelOnClientEvent;

// originals
static void (*gOrig_onClientEventLocation)(id, SEL, id, BOOL, id);
static void (*gOrig_onClientEventBatch)(id, SEL, id);
static id   (*gOrig_managerLocation)(id, SEL);
static id   (*gOrig_updateLocation)(id, SEL);
static void (*gOrig_startUpdating)(id, SEL);
static void (*gOrig_stopUpdating)(id, SEL);
static void (*gOrig_requestLocation)(id, SEL);

static uint64_t fbName8(const char *s) { uint64_t v = 0; if (s) memcpy(&v, s, strnlen(s, 8)); return v; }
static double fbNowSec(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e9;
}
static void fbApplyJitter(double *lat, double *lng) {
    double A = atomic_load(&gJitterM);
    if (!(A > 0) || !isfinite(*lat) || !isfinite(*lng)) return;
    double t = fbNowSec();
    double mPerDegLat = 111320.0, mPerDegLng = 111320.0 * cos(*lat * M_PI / 180.0);
    if (fabs(mPerDegLng) < 1.0) mPerDegLng = (mPerDegLng < 0 ? -1.0 : 1.0);
    double dN = A * (0.6 * sin(t * 0.17) + 0.4 * sin(t * 0.047 + 1.3)) + A * 0.02 * sin(t * 6.3);
    double dE = A * (0.6 * cos(t * 0.19 + 0.7) + 0.4 * cos(t * 0.053)) + A * 0.02 * cos(t * 5.7 + 0.4);
    *lat += dN / mPerDegLat; *lng += dE / mPerDegLng;
}
static BOOL fbReadCoord(double *outLat, double *outLng) {
    if (!gTokensOK) return NO;
    uint64_t valid = 0;
    if (notify_get_state(tValid, &valid) != NOTIFY_STATUS_OK || valid == 0) return NO;
    uint64_t ul = 0, un = 0;
    if (notify_get_state(tLat, &ul) != NOTIFY_STATUS_OK) return NO;
    if (notify_get_state(tLng, &un) != NOTIFY_STATUS_OK) return NO;
    double lat = 0, lng = 0; memcpy(&lat, &ul, 8); memcpy(&lng, &un, 8);
    if (!isfinite(lat) || !isfinite(lng)) return NO;
    if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) return NO;
    if (lat == 0.0 && lng == 0.0) return NO;
    *outLat = lat; *outLng = lng; return YES;
}
static void fbRefresh(void) {
    double lat = 0, lng = 0;
    if (fbReadCoord(&lat, &lng)) { atomic_store(&gLat, lat); atomic_store(&gLng, lng); atomic_store(&gHave, 1); }
    else atomic_store(&gHave, 0);
    if (tJit >= 0) { uint64_t jb = 0; double jm = 0;
        if (notify_get_state(tJit, &jb) == NOTIFY_STATUS_OK) { memcpy(&jm, &jb, 8);
            if (isfinite(jm) && jm >= 0.0 && jm <= 1000.0 && jb != 0) atomic_store(&gJitterM, jm); } }
    if (tHb >= 0) notify_set_state(tHb, atomic_fetch_add(&gHb, 1) + 1);   // heartbeat: proves the dylib is alive here
    fbPublishProc();
}
static BOOL fbActive(void) { return atomic_load(&gHave) != 0; }

// Publish this process's own diagnostic state under its bundle-id key prefix.
static void fbPublishProc(void) {
    if (tLoc >= 0) {
        NSUInteger tracked = 0;
        if (gManagers) { @synchronized (gManagers) { tracked = gManagers.count; } }
        uint64_t v = (uint64_t)(atomic_load(&gFires) & 0xffff)
                   | ((uint64_t)(atomic_load(&gSwaps) & 0xffff) << 16)
                   | ((uint64_t)(atomic_load(&gPushes) & 0xffff) << 32)
                   | ((uint64_t)(tracked & 0xff) << 48)
                   | ((uint64_t)(atomic_load(&gUpdReads) & 0x7f) << 56)
                   | ((uint64_t)(fbActive() ? 1 : 0) << 63);
        notify_set_state(tLoc, v);
    }
    if (fbActive()) {
        double lat = atomic_load(&gLat), lng = atomic_load(&gLng);
        uint64_t ul, un; memcpy(&ul, &lat, 8); memcpy(&un, &lng, 8);
        if (tPLat >= 0) notify_set_state(tPLat, ul);
        if (tPLng >= 0) notify_set_state(tPLng, un);
    }
}

static void fbDiag(id arg, BOOL active, BOOL handled, BOOL built, BOOL batch) {
    if (tDFire >= 0)  notify_set_state(tDFire, atomic_load(&gFires));
    if (tDSwap >= 0)  notify_set_state(tDSwap, atomic_load(&gSwaps));
    if (tDUpd >= 0)   notify_set_state(tDUpd, atomic_load(&gUpdReads));
    if (tDPush >= 0)  notify_set_state(tDPush, atomic_load(&gPushes));
    if (tDFlag >= 0)  notify_set_state(tDFlag, (active?1:0)|(handled?2:0)|(built?4:0)|(batch?8:0));
    if (tDArg >= 0 && arg) notify_set_state(tDArg, fbName8(object_getClassName(arg)));
    if (tDProc >= 0)  notify_set_state(tDProc, gProcName8);
}

// Fresh fake CLLocation: swap coordinate(+jitter), keep other fields when we have a real one, ALWAYS fresh timestamp.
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
                                            timestamp:[NSDate date]];
    }
    return [[CLLocation alloc] initWithCoordinate:c altitude:0.0 horizontalAccuracy:5.0 verticalAccuracy:5.0 timestamp:[NSDate date]];
}

static id fbReplacementFor(id location) {
    if ([location isKindOfClass:[CLLocation class]]) return fbFakeFrom((CLLocation *)location);
    if ([location isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)location; if (!arr.count) return nil;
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

// --- manager lifecycle tracking ---
static void fbTrack(id mgr) {
    if (!mgr || !gManagers) return;
    @synchronized (gManagers) { [gManagers addObject:mgr]; if (tDTrack >= 0) notify_set_state(tDTrack, gManagers.count); }
}
static void fbUntrack(id mgr) {
    if (!mgr || !gManagers) return;
    @synchronized (gManagers) { [gManagers removeObject:mgr]; if (tDTrack >= 0) notify_set_state(tDTrack, gManagers.count); }
}

// --- the active scheduler: push a fresh fake fix into every tracked manager's original event handler ---
static void fbSchedulerTick(void) {
    if (!fbActive() || !gOrig_onClientEventLocation || !gManagers) return;
    NSArray *managers;
    @synchronized (gManagers) { managers = gManagers.allObjects; }
    if (!managers.count) return;
    for (id mgr in managers) {
        @try {
            CLLocation *fake = fbFakeFrom(nil);
            if (!fake) continue;
            NSArray *arr = @[fake];
            gOrig_onClientEventLocation(mgr, gSelOnClientEvent, arr, NO, nil);
            atomic_fetch_add(&gPushes, 1);
        } @catch (__unused id e) {}
    }
    if (tDPush >= 0) notify_set_state(tDPush, atomic_load(&gPushes));
}

// --- passive hooks ---
static void fb_onClientEventLocation(id self, SEL _cmd, id location, BOOL forceMapMatching, id type) {
    atomic_fetch_add(&gFires, 1);
    BOOL active = fbActive();
    id replacement = (active && location) ? fbReplacementFor(location) : nil;
    fbDiag(location, active, [location isKindOfClass:[CLLocation class]] || [location isKindOfClass:[NSArray class]], replacement != nil, NO);
    if (replacement) { atomic_fetch_add(&gSwaps, 1); gOrig_onClientEventLocation(self, _cmd, replacement, forceMapMatching, type); return; }
    gOrig_onClientEventLocation(self, _cmd, location, forceMapMatching, type);
}
static void fb_onClientEventBatch(id self, SEL _cmd, id batch) {
    if (fbActive() && batch) { @try { id r = fbReplacementFor(batch); if (r) { atomic_fetch_add(&gSwaps, 1); gOrig_onClientEventBatch(self, _cmd, r); return; } } @catch (__unused id e) {} }
    gOrig_onClientEventBatch(self, _cmd, batch);
}
static id fb_updateLocation(id self, SEL _cmd) {
    id real = gOrig_updateLocation(self, _cmd);
    atomic_fetch_add(&gUpdReads, 1);
    if (fbActive()) { CLLocation *fake = fbFakeFrom([real isKindOfClass:[CLLocation class]] ? (CLLocation *)real : nil); if (fake) return fake; }
    return real;
}
static id fb_managerLocation(id self, SEL _cmd) {
    if (fbActive()) { id real = gOrig_managerLocation(self, _cmd); CLLocation *fake = fbFakeFrom([real isKindOfClass:[CLLocation class]] ? (CLLocation *)real : nil); if (fake) return fake; }
    return gOrig_managerLocation(self, _cmd);
}

// --- lifecycle hooks (enable the active scheduler) ---
static void fb_startUpdating(id self, SEL _cmd) { gOrig_startUpdating(self, _cmd); fbTrack(self); }
static void fb_requestLocation(id self, SEL _cmd) { gOrig_requestLocation(self, _cmd); fbTrack(self); dispatch_async(gQ, ^{ @autoreleasepool { fbSchedulerTick(); } }); }
static void fb_stopUpdating(id self, SEL _cmd) { fbUntrack(self); gOrig_stopUpdating(self, _cmd); }

// --- anti-freeze / force-enabled getters ---
static BOOL (*gOrig_isStationary)(id, SEL);
static BOOL (*gOrig_stationary)(id, SEL);
static BOOL fb_isStationary(id self, SEL _cmd) { if (fbActive()) return NO; return gOrig_isStationary ? gOrig_isStationary(self, _cmd) : NO; }
static BOOL fb_stationary(id self, SEL _cmd) { if (fbActive()) return NO; return gOrig_stationary ? gOrig_stationary(self, _cmd) : NO; }
static BOOL fb_lsEnabledInstance(__unused id self, __unused SEL _cmd) { return YES; }
static BOOL fb_lsEnabledClass(__unused Class cls, __unused SEL _cmd) { return YES; }

// --- CLVisit ---
static CLLocationCoordinate2D (*gOrig_visitCoord)(id, SEL);
static double (*gOrig_visitHAcc)(id, SEL);
static CLLocationCoordinate2D fb_visitCoord(id self, SEL _cmd) {
    if (fbActive()) { double lat = atomic_load(&gLat), lng = atomic_load(&gLng); fbApplyJitter(&lat, &lng); return CLLocationCoordinate2DMake(lat, lng); }
    return gOrig_visitCoord ? gOrig_visitCoord(self, _cmd) : CLLocationCoordinate2DMake(0, 0);
}
static double fb_visitHAcc(id self, SEL _cmd) { if (fbActive()) return 5.0; return gOrig_visitHAcc ? gOrig_visitHAcc(self, _cmd) : -1.0; }

static void fbSwizzle(Class cls, SEL sel, IMP repl, void *outOrig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { if (outOrig) *(IMP *)outOrig = NULL; os_log_error(gLog, "FemBabeGeoApp: -[%{public}s %{public}s] not found", class_getName(cls), sel_getName(sel)); return; }
    if (outOrig) *(IMP *)outOrig = method_getImplementation(m);
    method_setImplementation(m, repl);
}
static void fbSwizzleClassMethod(Class cls, SEL sel, IMP repl, void *outOrig) {
    if (!cls) return;
    Method m = class_getClassMethod(cls, sel);
    if (!m) return;
    if (outOrig) *(IMP *)outOrig = method_getImplementation(m);
    method_setImplementation(m, repl);
}

__attribute__((constructor)) static void FBGeoAppInit(void) {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
        if ([proc isEqualToString:@"locationd"]) return;
        // iOS-version gate: the in-app spoof is built entirely around iOS 18 CoreLocation internals - onClientEventLocation:
        // delivering an NSArray, -[CLUpdate location], and a synthetic-event scheduler that pushes an NSArray into the
        // manager. On iOS 15-17 those shapes differ and the scheduler crash-looped SpringBoard -> Dopamine watchdog.
        // Run ONLY on iOS 18+. (Universal deb: iOS 17 GPS would need its own paths re-derived; handled separately.)
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 18) return;
        gLog = os_log_create("com.fembabe.geo", "app");

        // PER-BUNDLE BOOT RECORD FIRST - published before anything can early-return, so "no boot record" means the
        // dylib did not execute in this bundle (not merely that coordinate-token registration failed).
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier] ?: proc;
        snprintf(gKeyPfx, sizeof gKeyPfx, "com.fembabe.ga.%s.", [bid UTF8String]);
        tBoot = fbRegPfx("boot"); tInst = fbRegPfx("inst"); tHb = fbRegPfx("hb"); tPid = fbRegPfx("pid");
        tPLat = fbRegPfx("lat");  tPLng = fbRegPfx("lng");  tLoc = fbRegPfx("loc");
        if (tBoot >= 0) notify_set_state(tBoot, FB_BUILD);
        if (tPid >= 0)  notify_set_state(tPid, ((uint64_t)getpid() << 32) | ((uint64_t)time(NULL) & 0xffffffff));

        gTokensOK = (notify_register_check(K_LAT, &tLat) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_LNG, &tLng) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_VALID, &tValid) == NOTIFY_STATUS_OK);
        if (!gTokensOK) { if (tInst >= 0) notify_set_state(tInst, 0); os_log_error(gLog, "FemBabeGeoApp: notify tokens failed in %{public}@", bid); return; }
        if (notify_register_check(K_JIT, &tJit) != NOTIFY_STATUS_OK) tJit = -1;
        notify_register_check(K_DFIRE, &tDFire);  notify_register_check(K_DSWAP, &tDSwap);
        notify_register_check(K_DFLAG, &tDFlag);  notify_register_check(K_DARGCLS, &tDArg);
        notify_register_check(K_DUPD, &tDUpd);    notify_register_check(K_DPUSH, &tDPush);
        notify_register_check(K_DTRACK, &tDTrack);
        gProcName8 = fbName8([proc UTF8String]);
        notify_register_check(K_DPROC, &tDProc);

        gManagers = [NSHashTable weakObjectsHashTable];
        gSelOnClientEvent = @selector(onClientEventLocation:forceMapMatching:type:);

        Class clm = objc_getClass("CLLocationManager");
        fbSwizzle(clm, gSelOnClientEvent, (IMP)fb_onClientEventLocation, &gOrig_onClientEventLocation);
        fbSwizzle(clm, @selector(onClientEventBatch:), (IMP)fb_onClientEventBatch, &gOrig_onClientEventBatch);
        fbSwizzle(clm, @selector(location), (IMP)fb_managerLocation, &gOrig_managerLocation);
        fbSwizzle(clm, @selector(startUpdatingLocation), (IMP)fb_startUpdating, &gOrig_startUpdating);
        fbSwizzle(clm, @selector(stopUpdatingLocation), (IMP)fb_stopUpdating, &gOrig_stopUpdating);
        fbSwizzle(clm, @selector(requestLocation), (IMP)fb_requestLocation, &gOrig_requestLocation);
        fbSwizzle(clm, @selector(locationServicesEnabled), (IMP)fb_lsEnabledInstance, NULL);
        fbSwizzleClassMethod(clm, @selector(locationServicesEnabled), (IMP)fb_lsEnabledClass, NULL);

        Class clupd = objc_getClass("CLUpdate");
        if (clupd) {
            fbSwizzle(clupd, @selector(location), (IMP)fb_updateLocation, &gOrig_updateLocation);
            fbSwizzle(clupd, @selector(isStationary), (IMP)fb_isStationary, &gOrig_isStationary);
            fbSwizzle(clupd, @selector(stationary), (IMP)fb_stationary, &gOrig_stationary);
        }
        Class clvisit = objc_getClass("CLVisit");
        if (clvisit) {
            fbSwizzle(clvisit, @selector(coordinate), (IMP)fb_visitCoord, &gOrig_visitCoord);
            fbSwizzle(clvisit, @selector(horizontalAccuracy), (IMP)fb_visitHAcc, &gOrig_visitHAcc);
        }

        // install bitmask: b0 tokensOK, b1 onClientEvent found, b2 CLUpdate found, b3 start found, b4 getter found,
        //                  b5 onClientEvent IMP is CURRENTLY ours (proves the hook is still installed, not overwritten)
        BOOL ownNow = NO;
        if (clm) { Method m = class_getInstanceMethod(clm, gSelOnClientEvent); if (m) ownNow = (method_getImplementation(m) == (IMP)fb_onClientEventLocation); }
        if (tInst >= 0) notify_set_state(tInst,
              (gTokensOK ? 1 : 0)
            | (gOrig_onClientEventLocation ? 2 : 0)
            | (gOrig_updateLocation ? 4 : 0)
            | (gOrig_startUpdating ? 8 : 0)
            | (gOrig_managerLocation ? 16 : 0)
            | (ownNow ? 32 : 0));

        gQ = dispatch_queue_create("com.fembabe.geo.app", DISPATCH_QUEUE_SERIAL);
        int token;
        notify_register_dispatch(K_UPD, &token, gQ, ^(int t){ (void)t; @autoreleasepool { fbRefresh(); } });
        dispatch_async(gQ, ^{ @autoreleasepool { fbRefresh(); } });

        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQ);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbRefresh(); } });
        dispatch_resume(gTimer);

        // active delivery scheduler (SpecterCam parity): push fresh fakes to tracked managers every second.
        gSched = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQ);
        dispatch_source_set_timer(gSched, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_SCHED * NSEC_PER_SEC)),
                                  (uint64_t)(FB_SCHED * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gSched, ^{ @autoreleasepool { fbSchedulerTick(); } });
        dispatch_resume(gSched);

        os_log(gLog, "FemBabeGeoApp: installed in %{public}@ bid=%{public}@ (ingest=%d upd=%d sched=1)",
               proc, bid, gOrig_onClientEventLocation != NULL, gOrig_updateLocation != NULL);
    }
}
