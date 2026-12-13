// FemBabeGeo - part of the FemBabe package (same .deb). Loaded ONLY into locationd.
//
// Daemon-layer virtual GPS, v2: drives the SERVER-SIDE simulation controller (CLSimulationControllerAdapter) on
// locationd's own silo queue. v1 used the client-side CLSimulationManager API, which creates an XPC proxy to the
// simulation server — but from inside locationd itself that loopback never propagates to real clients (confirmed live
// 2026-12-13: all calls succeed, zero effect on apps). The server-side adapter is what Xcode's device-simulation
// service actually drives, and it feeds directly into the location pipeline that serves every app over XPC.
//
// Capture strategy: swizzle +[CLSimulationControllerAdapter sharedInstance] (or -beginService) to grab the live
// singleton at daemon startup. locationd creates exactly one instance. Drive it on its silo
// (+[CLSimulationControllerAdapter getSilo] → [CLDispatchSilo sync:block]) so work is serialized with locationd's
// own location pipeline — the thing the Frida hack got wrong (off-silo calls were ignored, on-silo ObjC.Block crashed).
//
// Data path (unchanged from v1):
//   /var/tmp/com.apple.avfcache/{cache,prefs}.plist  keys  _avc<fnv1a32("gpsLat")> / _avc<fnv1a32("gpsLng")>
//   notify  com.apple.avsd.gps   (posted on every coordinate change -> re-read)
//
// Safety:
//  - Crash canary: writes /var/tmp/com.apple.avfcache/fb_geo_canary before driving, removes after success. If present
//    at load → we crashed last time → go dormant. Bounds risk to a single locationd restart.
//  - Runs only in locationd; bails if CLSimulationControllerAdapter or its silo is missing.
//  - appendSimulatedLocations: (plural, NSArray) is the server-side API. Type-checked at load.
//  - No UIKit; no engine functions; no work in the constructor beyond scheduling.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>

#define FB_CACHE_DIR  @"/var/tmp/com.apple.avfcache"
#define FB_CANARY     @"/var/tmp/com.apple.avfcache/fb_geo_canary"
#define FB_POLL_SECONDS 3.0

static os_log_t gLog;
static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static id gAdapter;             // CLSimulationControllerAdapter singleton (captured via swizzle)
static id gSilo;                // CLDispatchSilo from +getSilo
static BOOL gActive;
static double gLat, gLng;
static BOOL gDormant;           // crash canary tripped → skip all driving

// Selectors on CLSimulationControllerAdapter (server-side — plural locations, NSArray).
static SEL sAppendLocs, sStartSim, sStopSim, sClearSim, sSetRepeat, sSetInterval;
// CLLocation
static SEL sInitLL;
// CLDispatchSilo
static SEL sSync;

static uint32_t fbFNV1a(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    return h;
}

static NSString *fbKey(const char *name) {
    return [NSString stringWithFormat:@"_avc%08x", fbFNV1a(name)];
}

static BOOL fbTypesMatch(Class cls, SEL sel, const char *expected, BOOL instance) {
    Method m = instance ? class_getInstanceMethod(cls, sel) : class_getClassMethod(cls, sel);
    const char *t = m ? method_getTypeEncoding(m) : NULL;
    return t && strcmp(t, expected) == 0;
}

static BOOL fbReadCoord(double *outLat, double *outLng) {
    NSString *latKey = fbKey("gpsLat"), *lngKey = fbKey("gpsLng");
    for (NSString *f in @[@"cache.plist", @"prefs.plist"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[FB_CACHE_DIR stringByAppendingPathComponent:f]];
        id la = d[latKey], ln = d[lngKey];
        if (![la respondsToSelector:@selector(doubleValue)] || ![ln respondsToSelector:@selector(doubleValue)]) continue;
        double lat = [la doubleValue], lng = [ln doubleValue];
        if (!isfinite(lat) || !isfinite(lng)) continue;
        if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) continue;
        if (lat == 0.0 && lng == 0.0) continue;
        *outLat = lat; *outLng = lng; return YES;
    }
    return NO;
}

static id fbMakeLocation(double lat, double lng) {
    Class cl = NSClassFromString(@"CLLocation");
    if (!cl) return nil;
    id alloc = ((id (*)(id, SEL))objc_msgSend)((id)cl, @selector(alloc));
    return ((id (*)(id, SEL, double, double))objc_msgSend)(alloc, sInitLL, lat, lng);
}

// Write / remove crash canary.
static void fbCanarySet(void) {
    [@"1" writeToFile:FB_CANARY atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static void fbCanaryClear(void) {
    [[NSFileManager defaultManager] removeItemAtPath:FB_CANARY error:nil];
}
static BOOL fbCanaryPresent(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:FB_CANARY];
}

// Run a block on the silo queue (serialized with locationd's location pipeline).
static void fbOnSilo(void (^block)(void)) {
    if (!gSilo) { block(); return; }
    ((void (*)(id, SEL, id))objc_msgSend)(gSilo, sSync, block);
}

static void fbStopOnSilo(void) {
    if (!gAdapter || !gActive) return;
    ((void (*)(id, SEL))objc_msgSend)(gAdapter, sStopSim);
    ((void (*)(id, SEL))objc_msgSend)(gAdapter, sClearSim);
    gActive = NO;
    os_log(gLog, "FemBabeGeo: simulation stopped");
}

static void fbApply(void) {
    if (!gAdapter || gDormant) return;

    double lat = 0, lng = 0;
    BOOL have = fbReadCoord(&lat, &lng);

    fbOnSilo(^{
        if (!have) { fbStopOnSilo(); return; }
        if (gActive && lat == gLat && lng == gLng) return;

        id loc = fbMakeLocation(lat, lng);
        if (!loc) { os_log_error(gLog, "FemBabeGeo: could not build CLLocation"); return; }
        id arr = ((id (*)(id, SEL, id))objc_msgSend)((id)[NSArray class], @selector(arrayWithObject:), loc);

        fbCanarySet();

        ((void (*)(id, SEL))objc_msgSend)(gAdapter, sStopSim);
        ((void (*)(id, SEL))objc_msgSend)(gAdapter, sClearSim);
        ((void (*)(id, SEL, id))objc_msgSend)(gAdapter, sAppendLocs, arr);
        if (sSetRepeat)   ((void (*)(id, SEL, unsigned char))objc_msgSend)(gAdapter, sSetRepeat, 1);
        if (sSetInterval) ((void (*)(id, SEL, double))objc_msgSend)(gAdapter, sSetInterval, 1.0);
        ((void (*)(id, SEL))objc_msgSend)(gAdapter, sStartSim);

        fbCanaryClear();

        gActive = YES; gLat = lat; gLng = lng;
        os_log(gLog, "FemBabeGeo: simulating %.6f, %.6f", lat, lng);
    });
}

// --- Swizzle to capture the live adapter singleton ---

static IMP sOrigBeginService;

static void fbSwizzledBeginService(id self, SEL _cmd) {
    ((void (*)(id, SEL))sOrigBeginService)(self, _cmd);
    if (!gAdapter) {
        gAdapter = self;
        os_log(gLog, "FemBabeGeo: captured CLSimulationControllerAdapter via beginService");
        dispatch_async(gQueue, ^{ fbApply(); });
    }
}

__attribute__((constructor)) static void FBGeoInit(void) {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName;
        if (![proc isEqualToString:@"locationd"]) return;

        gLog = os_log_create("com.fembabe.geo", "gps");

        // Crash canary: if we crashed locationd last time, go dormant.
        if (fbCanaryPresent()) {
            fbCanaryClear();
            gDormant = YES;
            os_log_error(gLog, "FemBabeGeo: crash canary detected — going dormant this launch");
            return;
        }

        Class adapterCls = NSClassFromString(@"CLSimulationControllerAdapter");
        if (!adapterCls) {
            os_log_error(gLog, "FemBabeGeo: CLSimulationControllerAdapter not found");
            return;
        }

        Class siloCls = NSClassFromString(@"CLDispatchSilo");
        if (!siloCls) {
            os_log_error(gLog, "FemBabeGeo: CLDispatchSilo not found");
            return;
        }

        Class locCls = NSClassFromString(@"CLLocation");
        if (!locCls) return;

        // Server-side adapter selectors.
        sAppendLocs = @selector(appendSimulatedLocations:);
        sStartSim   = @selector(startLocationSimulation);
        sStopSim    = @selector(stopLocationSimulation);
        sClearSim   = @selector(clearSimulatedLocations);
        sSetRepeat  = @selector(setLocationRepeatBehavior:);
        sSetInterval = @selector(setLocationInterval:);
        sInitLL     = @selector(initWithLatitude:longitude:);
        sSync       = @selector(sync:);

        // Type-check required selectors on the adapter.
        if (!fbTypesMatch(adapterCls, sAppendLocs, "v24@0:8@16", YES) ||
            !fbTypesMatch(adapterCls, sStartSim,   "v16@0:8",    YES) ||
            !fbTypesMatch(adapterCls, sStopSim,    "v16@0:8",    YES) ||
            !fbTypesMatch(adapterCls, sClearSim,   "v16@0:8",    YES)) {
            os_log_error(gLog, "FemBabeGeo: adapter selector type mismatch");
            return;
        }

        // Optional tuning selectors.
        if (!fbTypesMatch(adapterCls, sSetRepeat,   "v20@0:8C16", YES)) sSetRepeat = NULL;
        if (!fbTypesMatch(adapterCls, sSetInterval, "v24@0:8d16", YES)) sSetInterval = NULL;

        // CLLocation initWithLatitude:longitude:
        if (!fbTypesMatch(locCls, sInitLL, "@32@0:8d16d24", YES)) {
            os_log_error(gLog, "FemBabeGeo: CLLocation initWithLatitude:longitude: type mismatch");
            return;
        }

        // CLDispatchSilo sync: — takes a void block.
        if (!fbTypesMatch(siloCls, sSync, "v24@0:8@?16", YES)) {
            os_log_error(gLog, "FemBabeGeo: CLDispatchSilo sync: type mismatch");
            return;
        }

        // Get the silo.
        SEL getSiloSel = @selector(getSilo);
        if (![adapterCls respondsToSelector:getSiloSel]) {
            os_log_error(gLog, "FemBabeGeo: +getSilo missing");
            return;
        }
        gSilo = ((id (*)(id, SEL))objc_msgSend)((id)adapterCls, getSiloSel);
        if (!gSilo) {
            os_log_error(gLog, "FemBabeGeo: +getSilo returned nil");
            return;
        }
        os_log(gLog, "FemBabeGeo: got silo %{public}@", [gSilo class]);

        gQueue = dispatch_queue_create("com.fembabe.geo", DISPATCH_QUEUE_SERIAL);

        // Swizzle -[CLSimulationControllerAdapter beginService] to capture the singleton.
        // locationd creates one instance and calls beginService on it during startup.
        Method origMethod = class_getInstanceMethod(adapterCls, @selector(beginService));
        if (origMethod) {
            sOrigBeginService = method_getImplementation(origMethod);
            method_setImplementation(origMethod, (IMP)fbSwizzledBeginService);
            os_log(gLog, "FemBabeGeo: swizzled beginService, waiting for adapter");
        } else {
            os_log_error(gLog, "FemBabeGeo: beginService not found on adapter");
            return;
        }

        // Also try to grab an existing instance if beginService already ran before our dylib loaded.
        // The adapter may already exist — scan for it.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), gQueue, ^{
            if (gAdapter) return; // already captured by swizzle
            // Fallback: enumerate live instances of the adapter class.
            // objc_enumerateClasses is not available, but we can try the class's sharedInstance pattern.
            SEL sharedSel = @selector(sharedInstance);
            if ([adapterCls respondsToSelector:sharedSel]) {
                id shared = ((id (*)(id, SEL))objc_msgSend)((id)adapterCls, sharedSel);
                if (shared) {
                    gAdapter = shared;
                    os_log(gLog, "FemBabeGeo: captured adapter via +sharedInstance");
                    fbApply();
                    return;
                }
            }
            os_log(gLog, "FemBabeGeo: adapter not yet available, will apply on first notify");
        });

        // Re-read whenever the switcher changes the coordinate.
        int token;
        notify_register_dispatch("com.apple.avsd.gps", &token, gQueue, ^(int t) {
            (void)t;
            @autoreleasepool { fbApply(); }
        });

        // Backstop poll.
        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        dispatch_source_set_timer(gTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL_SECONDS * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL_SECONDS * NSEC_PER_SEC),
                                  (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbApply(); } });
        dispatch_resume(gTimer);

        os_log(gLog, "FemBabeGeo: v2 installed in locationd (server-side adapter path)");
    }
}
