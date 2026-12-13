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
// Data path (v2.1): locationd's sandbox DENIES /var/tmp/com.apple.avfcache (open() -> EPERM; confirmed live
// 2026-12-13), so the coordinate file can't be read here. FemBabeGeoBridge (in SpringBoard, which can read it)
// republishes the coordinate as notify(3) STATE - not gated by the file sandbox - on three keys we read:
//   com.fembabe.gps.lat / com.fembabe.gps.lng  - the double's 64-bit pattern
//   com.fembabe.gps.valid - 1 = usable coordinate set, 0 = off
//   com.fembabe.gps.upd   - posted by the bridge after it updates the state, so we re-read immediately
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
#include <string.h>
#include <malloc/malloc.h>
#include <mach/mach.h>

#define FB_POLL_SECONDS 3.0
#define K_LAT   "com.fembabe.gps.lat"
#define K_LNG   "com.fembabe.gps.lng"
#define K_VALID "com.fembabe.gps.valid"
#define K_UPD   "com.fembabe.gps.upd"

static os_log_t gLog;
static dispatch_queue_t gQueue;
static dispatch_source_t gTimer;
static id gAdapter;             // CLSimulationControllerAdapter singleton (captured via swizzle)
static id gSilo;                // CLDispatchSilo from +getSilo
static BOOL gActive;
static double gLat, gLng;
static BOOL gDormant;           // crash canary tripped → skip all driving
static int tLat, tLng, tValid;  // notify tokens for the coordinate channel
static BOOL gTokensOK;
static Class gAdapterCls;
static unsigned gDriveCount;    // how many times we drove the sim (for status)
static int gLastReadOK = -1;    // last fbReadCoord result (for status)

// Selectors on CLSimulationControllerAdapter (server-side — plural locations, NSArray).
static SEL sAppendLocs, sStartSim, sStopSim, sClearSim, sSetRepeat, sSetInterval;
// CLLocation
static SEL sInitLL;
// CLDispatchSilo
static SEL sSync;

static BOOL fbTypesMatch(Class cls, SEL sel, const char *expected, BOOL instance) {
    Method m = instance ? class_getInstanceMethod(cls, sel) : class_getClassMethod(cls, sel);
    const char *t = m ? method_getTypeEncoding(m) : NULL;
    return t && strcmp(t, expected) == 0;
}

// Read the chosen coordinate from the notify-state channel published by FemBabeGeoBridge (SpringBoard). locationd's
// sandbox blocks the avfcache file, so this is the only channel that reaches us. valid==0 means "off / nothing set".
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

static id fbMakeLocation(double lat, double lng) {
    Class cl = NSClassFromString(@"CLLocation");
    if (!cl) return nil;
    id alloc = ((id (*)(id, SEL))objc_msgSend)((id)cl, @selector(alloc));
    return ((id (*)(id, SEL, double, double))objc_msgSend)(alloc, sInitLL, lat, lng);
}

// Crash canary, in locationd's own (sandbox-allowed) temp dir.
static NSString *fbCanaryPath(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"fb_geo_canary"];
}
static void fbCanarySet(void) {
    [@"1" writeToFile:fbCanaryPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}
static void fbCanaryClear(void) {
    [[NSFileManager defaultManager] removeItemAtPath:fbCanaryPath() error:nil];
}
static BOOL fbCanaryPresent(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:fbCanaryPath()];
}

// Run a block on the silo queue (serialized with locationd's location pipeline).
static void fbOnSilo(void (^block)(void)) {
    if (!gSilo) { block(); return; }
    ((void (*)(id, SEL, id))objc_msgSend)(gSilo, sSync, block);
}

// Publish our own state so it can be read from any process (notifyd keeps the state even after locationd idles out).
// bit0 = adapter captured, bit1 = dormant, bit2 = tokens ok, bit3 = lastReadOK, bits[8:15] = drive count (saturating).
static void fbStatus(void) {
    uint64_t s = 0;
    if (gAdapter)   s |= 1u << 0;
    if (gDormant)   s |= 1u << 1;
    if (gTokensOK)  s |= 1u << 2;
    if (gLastReadOK == 1) s |= 1u << 3;
    s |= (uint64_t)(gDriveCount > 255 ? 255 : gDriveCount) << 8;
    static int tStatus = -1;
    if (tStatus == -1) { if (notify_register_check("com.fembabe.geo.status", &tStatus) != NOTIFY_STATUS_OK) tStatus = -2; }
    if (tStatus >= 0) { notify_set_state(tStatus, s); notify_post("com.fembabe.geo.status"); }
}

// Safe heap scan for the single live CLSimulationControllerAdapter, in case beginService was called before our
// swizzle was installed (locationd may already be running when the package is installed). object_getClass only reads
// an allocated block's isa word, so this is safe for in-use ranges.
static id gScanHit;
static void fbRangeCB(task_t task, void *ctx, unsigned type, vm_range_t *ranges, unsigned count) {
    (void)task; (void)ctx; (void)type;
    for (unsigned i = 0; i < count; i++) {
        if (ranges[i].size < sizeof(void *)) continue;
        id obj = (__bridge id)(void *)(uintptr_t)ranges[i].address;
        if (object_getClass(obj) == gAdapterCls) { gScanHit = obj; }
    }
}
static id fbFindAdapter(void) {
    if (!gAdapterCls) return nil;
    gScanHit = nil;
    vm_address_t *zones = NULL; unsigned zc = 0;
    if (malloc_get_all_zones(mach_task_self(), NULL, &zones, &zc) != KERN_SUCCESS) return nil;
    for (unsigned i = 0; i < zc; i++) {
        malloc_zone_t *z = (malloc_zone_t *)zones[i];
        if (z && z->introspect && z->introspect->enumerator)
            z->introspect->enumerator(mach_task_self(), NULL, MALLOC_PTR_IN_USE_RANGE_TYPE, (vm_address_t)z, NULL, fbRangeCB);
    }
    return gScanHit;
}

static void fbStopOnSilo(void) {
    if (!gAdapter || !gActive) return;
    ((void (*)(id, SEL))objc_msgSend)(gAdapter, sStopSim);
    ((void (*)(id, SEL))objc_msgSend)(gAdapter, sClearSim);
    gActive = NO;
    os_log(gLog, "FemBabeGeo: simulation stopped");
}

static void fbApply(void) {
    if (gDormant) { fbStatus(); return; }
    if (!gAdapter) {
        gAdapter = fbFindAdapter();  // fallback capture (swizzle may have missed it)
        if (gAdapter) os_log(gLog, "FemBabeGeo: captured adapter via heap scan");
        else { fbStatus(); return; }
    }

    double lat = 0, lng = 0;
    BOOL have = fbReadCoord(&lat, &lng);
    gLastReadOK = have ? 1 : 0;
    fbStatus();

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

        gActive = YES; gLat = lat; gLng = lng; gDriveCount++;
        os_log(gLog, "FemBabeGeo: simulating %.6f, %.6f", lat, lng);
    });
    fbStatus();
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
        gAdapterCls = adapterCls;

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

        // Coordinate channel: FemBabeGeoBridge (SpringBoard) publishes lat/lng/valid as notify state (the file is
        // sandbox-blocked here) and posts com.fembabe.gps.upd on change. Register the state tokens and re-read on upd.
        gTokensOK = (notify_register_check(K_LAT, &tLat) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_LNG, &tLng) == NOTIFY_STATUS_OK) &&
                    (notify_register_check(K_VALID, &tValid) == NOTIFY_STATUS_OK);
        if (!gTokensOK) os_log_error(gLog, "FemBabeGeo: notify token registration failed");

        int token;
        notify_register_dispatch(K_UPD, &token, gQueue, ^(int t) {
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

        fbStatus();
        os_log(gLog, "FemBabeGeo: v2.2 installed in locationd (heap-scan capture + status)");
    }
}
