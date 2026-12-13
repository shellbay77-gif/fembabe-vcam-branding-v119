// FemBabeGeoBridge - part of the FemBabe package (same .deb). Loaded ONLY into SpringBoard.
//
// Sandbox bridge for the daemon-layer virtual GPS. The GPS switcher publishes the chosen coordinate to
// /var/tmp/com.apple.avfcache/prefs.plist (keys _avc<fnv1a32("gpsLat")> / _avc<fnv1a32("gpsLng")>) and posts
// com.apple.avsd.gps. FemBabeGeo lives in locationd and needs that coordinate - but locationd's sandbox DENIES
// /var/tmp/com.apple.avfcache (open() returns EPERM on both the file and the directory; confirmed live 2026-12-13).
// The camera daemons can read avfcache; locationd cannot. So the file channel can't reach locationd.
//
// notify(3) state is a mach service, not gated by the file sandbox - locationd can read it freely (it already reads
// the com.apple.avsd.gps notify state). This bridge runs in SpringBoard (which CAN read prefs.plist and is injected
// under RootHide), reads the coordinate, and republishes it as notify STATE on three keys that locationd reads:
//   com.fembabe.gps.lat  / com.fembabe.gps.lng  - the double reinterpreted as its 64-bit pattern
//   com.fembabe.gps.valid - 1 when a usable coordinate is set, 0 otherwise (off)
// then posts com.fembabe.gps.upd so FemBabeGeo re-reads immediately. A 3s timer backstops missed posts.
//
// No UIKit; no engine calls; set up entirely in a background queue from the constructor.
#import <Foundation/Foundation.h>
#include <notify.h>
#include <string.h>
#include <math.h>
#include <os/log.h>

#define FB_DIR @"/var/tmp/com.apple.avfcache"
#define K_LAT   "com.fembabe.gps.lat"
#define K_LNG   "com.fembabe.gps.lng"
#define K_VALID "com.fembabe.gps.valid"
#define K_UPD   "com.fembabe.gps.upd"
#define FB_POLL 3.0

static os_log_t gLog;
static dispatch_queue_t gQ;
static dispatch_source_t gTimer;
static int tLat, tLng, tValid;
static uint64_t gLat = 0, gLng = 0;
static int gValid = -1;

static uint32_t fbFNV1a(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    return h;
}
static NSString *fbKey(const char *name) { return [NSString stringWithFormat:@"_avc%08x", fbFNV1a(name)]; }

static BOOL fbReadCoord(double *outLat, double *outLng) {
    NSString *latKey = fbKey("gpsLat"), *lngKey = fbKey("gpsLng");
    for (NSString *f in @[@"cache.plist", @"prefs.plist"]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[FB_DIR stringByAppendingPathComponent:f]];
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

static void fbPublish(void) {
    double lat = 0, lng = 0;
    BOOL ok = fbReadCoord(&lat, &lng);
    int valid = ok ? 1 : 0;
    BOOL changed = NO;
    if (ok) {
        uint64_t ul = 0, un = 0;
        memcpy(&ul, &lat, 8); memcpy(&un, &lng, 8);
        if (ul != gLat)  { notify_set_state(tLat, ul); gLat = ul; changed = YES; }
        if (un != gLng)  { notify_set_state(tLng, un); gLng = un; changed = YES; }
    }
    if (valid != gValid) { notify_set_state(tValid, (uint64_t)valid); gValid = valid; changed = YES; }
    if (changed) {
        notify_post(K_UPD);
        os_log(gLog, "FemBabeGeoBridge: published valid=%d %.6f, %.6f", valid, lat, lng);
    }
}

__attribute__((constructor)) static void FBBridgeInit(void) {
    @autoreleasepool {
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) return;
        gLog = os_log_create("com.fembabe.geo", "bridge");
        if (notify_register_check(K_LAT, &tLat) != NOTIFY_STATUS_OK) return;
        if (notify_register_check(K_LNG, &tLng) != NOTIFY_STATUS_OK) return;
        if (notify_register_check(K_VALID, &tValid) != NOTIFY_STATUS_OK) return;

        gQ = dispatch_queue_create("com.fembabe.geo.bridge", DISPATCH_QUEUE_SERIAL);

        int t;
        notify_register_dispatch("com.apple.avsd.gps", &t, gQ, ^(int x){ (void)x; @autoreleasepool { fbPublish(); } });
        dispatch_async(gQ, ^{ @autoreleasepool { fbPublish(); } });

        gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQ);
        dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FB_POLL * NSEC_PER_SEC)),
                                  (uint64_t)(FB_POLL * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gTimer, ^{ @autoreleasepool { fbPublish(); } });
        dispatch_resume(gTimer);

        os_log(gLog, "FemBabeGeoBridge: installed in SpringBoard");
    }
}
