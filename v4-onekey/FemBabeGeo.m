// FemBabeGeo - part of the FemBabe package (same .deb). Loaded ONLY into locationd.
//
// Daemon-layer virtual GPS. The FemBabe overlay's map/location switcher (in SpringBoard, unchanged) already lets the
// user pick a virtual coordinate and persists it to /var/tmp/com.apple.avfcache as gpsLat/gpsLng, posting
// com.apple.avsd.gps when it changes. Until now the spoof was consumed by an in-app CLLocationManager hook carried by
// AVServicesd (filter com.apple.springboard + com.apple.UIKit). Under RootHide, App Store apps get no tweak
// injection, so AVServicesd never loads into them, the in-app hook never installs, and the chosen location is ignored
// (while the map pin moves fine in SpringBoard). The camera is unaffected because it is hooked in the media daemons,
// not in the app.
//
// This moves the GPS consumer to the same obscured layer the camera uses. Every app's CLLocationManager is a thin
// client that pulls its fix from locationd over XPC; locationd is a system daemon that RootHide still injects into
// (ElleKit is present there). So we drive locationd's own simulation subsystem - the exact machinery Xcode's
// "Simulate Location" uses - and locationd then serves the chosen coordinate to every app natively, with no per-app
// injection. Confirmed live (2026-12-13): a CLSimulationManager created inside locationd wires up to
// CLSimulationXPCServerInterface and availableScenarios round-trips, i.e. the in-process XPC loopback is accepted.
//
// Data path (identical source to the old in-app hook):
//   /var/tmp/com.apple.avfcache/{cache,prefs}.plist  keys  _avc<fnv1a32("gpsLat")> / _avc<fnv1a32("gpsLng")>
//   notify  com.apple.avsd.gps   (posted on every coordinate change -> re-read)
//
// Safety:
//  - Runs only in locationd; bails unless CLSimulationManager and every selector it calls exist with the exact
//    expected Objective-C type encodings.
//  - Only Apple's supported CLSimulationManager API is used (append/start/stop/clear) - no engine function is called,
//    no locationd internal is hooked or patched. Reversible by clearing + stopping.
//  - A single serial queue; no UIKit; no work in the constructor beyond scheduling.
//  - A coordinate of (0,0) or out of range is treated as "nothing set" and stops any running simulation.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <notify.h>
#include <os/log.h>

#define FB_CACHE_DIR @"/var/tmp/com.apple.avfcache"
#define FB_POLL_SECONDS 3.0

static os_log_t gLog;
static dispatch_queue_t gQueue;
static dispatch_source_t gTimer; // retained for the daemon's lifetime
static id gMgr;                 // CLSimulationManager (created once, on gQueue)
static BOOL gActive;            // a simulation is currently running from us
static double gLat, gLng;       // last applied coordinate

// Selectors + verified type encodings.
static SEL sAppend, sStart, sStop, sClear, sRepeat, sInterval, sInitLL;

static uint32_t fbFNV1a(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    return h;
}

// prefs key for a logical name: "_avc" + fnv1a32(name) as 8 lowercase hex digits (matches AVServicesd).
static NSString *fbKey(const char *name) {
    return [NSString stringWithFormat:@"_avc%08x", fbFNV1a(name)];
}

static BOOL fbTypesAre(Class cls, SEL sel, const char *types) {
    Method m = class_getInstanceMethod(cls, sel);
    const char *t = m ? method_getTypeEncoding(m) : NULL;
    return t && strcmp(t, types) == 0;
}

// Read the chosen virtual coordinate. cache.plist is the live working copy (updated as the joystick moves); prefs.plist
// is the saved copy. Prefer cache, fall back to prefs. Returns NO when nothing usable is set.
static BOOL fbReadCoord(double *outLat, double *outLng) {
    NSString *latKey = fbKey("gpsLat"), *lngKey = fbKey("gpsLng");
    for (NSString *f in @[@"cache.plist", @"prefs.plist"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[FB_CACHE_DIR stringByAppendingPathComponent:f]];
        id la = d[latKey], ln = d[lngKey];
        if (![la respondsToSelector:@selector(doubleValue)] || ![ln respondsToSelector:@selector(doubleValue)]) continue;
        double lat = [la doubleValue], lng = [ln doubleValue];
        if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) continue;
        if (lat == 0.0 && lng == 0.0) continue;  // "nothing set"
        *outLat = lat; *outLng = lng; return YES;
    }
    return NO;
}

static id fbMakeLocation(double lat, double lng) {
    Class cl = NSClassFromString(@"CLLocation");
    if (!cl || !fbTypesAre(cl, sInitLL, "@32@0:8d16d24")) return nil;
    id alloc = ((id (*)(id, SEL))objc_msgSend)((id)cl, @selector(alloc));
    return ((id (*)(id, SEL, double, double))objc_msgSend)(alloc, sInitLL, lat, lng);
}

static void fbStop(void) {
    if (!gMgr || !gActive) return;
    ((void (*)(id, SEL))objc_msgSend)(gMgr, sStop);
    ((void (*)(id, SEL))objc_msgSend)(gMgr, sClear);
    gActive = NO;
    os_log(gLog, "FemBabeGeo: simulation stopped");
}

static void fbApplyLocked(void) {
    if (!gMgr) return;
    double lat = 0, lng = 0;
    if (!fbReadCoord(&lat, &lng)) { fbStop(); return; }       // off / nothing set
    if (gActive && lat == gLat && lng == gLng) return;         // unchanged

    id loc = fbMakeLocation(lat, lng);
    if (!loc) { os_log_error(gLog, "FemBabeGeo: could not build CLLocation"); return; }

    // Rebuild the (single-point) simulation. Loop the one point at a short interval so continuous-update clients keep
    // receiving it and -location returns it. Each setter is optional and guarded by its presence+type.
    ((void (*)(id, SEL))objc_msgSend)(gMgr, sStop);
    ((void (*)(id, SEL))objc_msgSend)(gMgr, sClear);
    ((void (*)(id, SEL, id))objc_msgSend)(gMgr, sAppend, loc);
    if (sRepeat) ((void (*)(id, SEL, unsigned char))objc_msgSend)(gMgr, sRepeat, 1);
    if (sInterval) ((void (*)(id, SEL, double))objc_msgSend)(gMgr, sInterval, 1.0);
    ((void (*)(id, SEL))objc_msgSend)(gMgr, sStart);

    gActive = YES; gLat = lat; gLng = lng;
    os_log(gLog, "FemBabeGeo: simulating %.6f, %.6f", lat, lng);
}

__attribute__((constructor)) static void FBGeoInit(void) {
    @autoreleasepool {
        // locationd only.
        NSString *proc = NSProcessInfo.processInfo.processName;
        if (![proc isEqualToString:@"locationd"]) return;

        Class mgrCls = NSClassFromString(@"CLSimulationManager");
        if (!mgrCls) return;

        sAppend   = @selector(appendSimulatedLocation:);
        sStart    = @selector(startLocationSimulation);
        sStop     = @selector(stopLocationSimulation);
        sClear    = @selector(clearSimulatedLocations);
        sRepeat   = @selector(setLocationRepeatBehavior:);
        sInterval = @selector(setLocationInterval:);
        sInitLL   = @selector(initWithLatitude:longitude:);

        // Required selectors with exact encodings; abort if any is missing/changed.
        if (!fbTypesAre(mgrCls, sAppend, "v24@0:8@16") ||
            !fbTypesAre(mgrCls, sStart,  "v16@0:8") ||
            !fbTypesAre(mgrCls, sStop,   "v16@0:8") ||
            !fbTypesAre(mgrCls, sClear,  "v16@0:8")) return;
        // Optional tuning setters: only use them if they match.
        if (!fbTypesAre(mgrCls, sRepeat,   "v20@0:8C16")) sRepeat = NULL;
        if (!fbTypesAre(mgrCls, sInterval, "v24@0:8d16")) sInterval = NULL;

        gLog = os_log_create("com.fembabe.geo", "gps");
        gQueue = dispatch_queue_create("com.fembabe.geo", DISPATCH_QUEUE_SERIAL);

        dispatch_async(gQueue, ^{
            @autoreleasepool {
                gMgr = ((id (*)(id, SEL))objc_msgSend)(
                           ((id (*)(id, SEL))objc_msgSend)((id)mgrCls, @selector(alloc)),
                           @selector(init));
                if (!gMgr) { os_log_error(gLog, "FemBabeGeo: CLSimulationManager init failed"); return; }
                os_log(gLog, "FemBabeGeo: installed in locationd");
                fbApplyLocked();
            }
        });

        // Re-read whenever the switcher changes the coordinate.
        int token;
        notify_register_dispatch("com.apple.avsd.gps", &token, gQueue, ^(int t){ (void)t; @autoreleasepool { fbApplyLocked(); } });

        // Backstop poll (catches edits that did not post, and keeps a long-lived sim alive). Kept in a static so ARC
        // does not release the source when the constructor returns.
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL_SECONDS * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL_SECONDS * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbApplyLocked(); } });
        dispatch_resume(gTimer);
    }
}
