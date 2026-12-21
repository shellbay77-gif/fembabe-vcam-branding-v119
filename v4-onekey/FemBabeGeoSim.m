// FemBabeGeoSim - part of the FemBabe package. Entitled location-simulation feeder daemon.
//
// Why this exists: RootHide blocks our in-app dylib (FemBabeGeoApp) from loading inside blacklisted apps (the finance
// / gig apps the user hides the jailbreak from), so an in-app hook can never reach them. The ONLY path that reaches a
// blacklisted app is locationd's own delivery. locationd broadcasts a simulated fix to EVERY client when an entitled
// process drives CLSimulationManager (the same mechanism Xcode's "Simulate Location" uses). This daemon is that entitled
// process - modelled on SpecterCam 2.9.85's spcam_licd (which carries com.apple.locationd.simulation).
//
// It reads FemBabe's coordinate from the notify channel the SpringBoard bridge publishes (com.fembabe.gps.lat/.lng/
// .valid/.jitm) and, while a virtual location is set, drives CLSimulationManager at ~1 Hz: clearSimulatedLocations ->
// appendSimulatedLocation: (fresh NSDate + jitter) -> setLocationRepeatBehavior/Interval/DeliveryBehavior ->
// startLocationSimulation -> flush. CLSimulationManager QUEUES every op until -flush, so flush is mandatory. When the
// virtual GPS is toggled off (valid=0) or the daemon is told to exit (SIGTERM/SIGINT), it stopLocationSimulation +
// clearSimulatedLocations + flush so the device returns cleanly to real GPS.
//
// Status heartbeat (com.fembabe.geosim.*) so a failed first test is self-diagnosing: pid, hb, valid, and a state
// bitmask (manager allocated / responds to flush / started / flushed / stopped). If Sygic does not move we can tell
// instantly whether the daemon failed to launch/entitle, locationd rejected the sim, or the app rejected the fix.
//
// Runs with DISABLE_TWEAKS=1 so no tweak (including ours) injects into it, and it never touches locationd's address
// space - locationd crash risk from this component is zero.
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include <time.h>
#include <mach/mach_time.h>

@interface CLSimulationManager : NSObject
- (void)appendSimulatedLocation:(CLLocation *)loc;
- (void)clearSimulatedLocations;
- (void)startLocationSimulation;
- (void)stopLocationSimulation;
- (void)setLocationRepeatBehavior:(long long)b;
- (void)setLocationInterval:(double)i;
- (void)setLocationDeliveryBehavior:(long long)b;
@end

#define K_LAT    "com.fembabe.gps.lat"
#define K_LNG    "com.fembabe.gps.lng"
#define K_VALID  "com.fembabe.gps.valid"
#define K_UPD    "com.fembabe.gps.upd"
#define K_JIT    "com.fembabe.gps.jitm"
#define K_SPID   "com.fembabe.geosim.pid"
#define K_SHB    "com.fembabe.geosim.hb"
#define K_SVALID "com.fembabe.geosim.valid"
#define K_SSTATE "com.fembabe.geosim.state"
#define FB_TICK  1.0
#define FB_JITTER_DEFAULT_M 2.5

// state bits
#define ST_ALLOC   (1u<<0)
#define ST_FLUSHOK (1u<<1)   // manager responds to -flush
#define ST_DELIVOK (1u<<2)   // manager responds to -setLocationDeliveryBehavior:
#define ST_STARTED (1u<<3)   // startLocationSimulation issued at least once
#define ST_FLUSHED (1u<<4)   // flush issued at least once
#define ST_STOPPED (1u<<5)   // currently stopped/cleared (idle)
#define ST_ACTIVE  (1u<<6)   // currently driving a fix

static os_log_t gLog;
static dispatch_queue_t gQ;
static CLSimulationManager *gSim;
static int tLat, tLng, tValid, tJit = -1;
static int tSPid = -1, tSHb = -1, tSValid = -1, tSState = -1;
static unsigned gHb = 0, gState = 0, gStopped = 1;
static double gJitterM = FB_JITTER_DEFAULT_M;
static SEL gSelFlush;

static void fbStatus(int valid) {
    if (tSHb >= 0)    notify_set_state(tSHb, ++gHb);
    if (tSValid >= 0) notify_set_state(tSValid, (uint64_t)valid);
    if (tSState >= 0) notify_set_state(tSState, gState);
}

static BOOL fbReadCoord(double *outLat, double *outLng) {
    uint64_t v = 0;
    if (notify_get_state(tValid, &v) != NOTIFY_STATUS_OK || v == 0) return NO;
    uint64_t ul = 0, un = 0;
    if (notify_get_state(tLat, &ul) != NOTIFY_STATUS_OK) return NO;
    if (notify_get_state(tLng, &un) != NOTIFY_STATUS_OK) return NO;
    double lat = 0, lng = 0; memcpy(&lat, &ul, 8); memcpy(&lng, &un, 8);
    if (!isfinite(lat) || !isfinite(lng)) return NO;
    if (lat < -90.0 || lat > 90.0 || lng < -180.0 || lng > 180.0) return NO;
    if (lat == 0.0 && lng == 0.0) return NO;
    if (tJit >= 0) { uint64_t jb = 0; double jm = 0;
        if (notify_get_state(tJit, &jb) == NOTIFY_STATUS_OK) { memcpy(&jm, &jb, 8);
            if (isfinite(jm) && jm >= 0.0 && jm <= 1000.0 && jb != 0) gJitterM = jm; } }
    *outLat = lat; *outLng = lng; return YES;
}

static void fbApplyJitter(double *lat, double *lng) {
    double A = gJitterM;
    if (!(A > 0) || !isfinite(*lat) || !isfinite(*lng)) return;
    double t = (double)time(NULL) + (double)(mach_absolute_time() % 1000000000ull) / 1e9;
    double mLat = 111320.0, mLng = 111320.0 * cos(*lat * M_PI / 180.0);
    if (fabs(mLng) < 1.0) mLng = (mLng < 0 ? -1.0 : 1.0);
    double dN = A * (0.6 * sin(t * 0.17) + 0.4 * sin(t * 0.047 + 1.3)) + A * 0.02 * sin(t * 6.3);
    double dE = A * (0.6 * cos(t * 0.19 + 0.7) + 0.4 * cos(t * 0.053)) + A * 0.02 * cos(t * 5.7 + 0.4);
    *lat += dN / mLat; *lng += dE / mLng;
}

static void fbFlush(void) {
    if (gSim && (gState & ST_FLUSHOK)) {
        ((void (*)(id, SEL))objc_msgSend)(gSim, gSelFlush);
        gState |= ST_FLUSHED;
    }
}

static void fbStopSim(void) {
    if (!gSim) return;
    @try { [gSim stopLocationSimulation]; [gSim clearSimulatedLocations]; fbFlush(); } @catch (__unused id e) {}
    gStopped = 1; gState &= ~ST_ACTIVE; gState |= ST_STOPPED;
}

static void fbDriveSim(double lat, double lng) {
    if (!gSim) return;
    fbApplyJitter(&lat, &lng);
    // Vary accuracy/altitude slightly so dispatch heuristics don't flag dead-static 5.0 / 0.0 values.
    double t = (double)time(NULL) + (double)(mach_absolute_time() % 1000000000ull) / 1e9;
    double hAcc = 6.0 + 3.0 * (0.5 + 0.5 * sin(t * 0.11));   // ~6-9 m
    double alt  = 12.0 + 6.0 * sin(t * 0.07);                // ~6-18 m
    CLLocation *loc = [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(lat, lng)
                                                    altitude:alt horizontalAccuracy:hAcc verticalAccuracy:hAcc
                                                   timestamp:[NSDate date]];
    if (!loc) return;
    @try {
        [gSim clearSimulatedLocations];
        [gSim appendSimulatedLocation:loc];
        if ([gSim respondsToSelector:@selector(setLocationRepeatBehavior:)]) [gSim setLocationRepeatBehavior:1];
        if ([gSim respondsToSelector:@selector(setLocationInterval:)])       [gSim setLocationInterval:1.0];
        if (gState & ST_DELIVOK) [gSim setLocationDeliveryBehavior:1];
        [gSim startLocationSimulation];
        gState |= ST_STARTED;
        fbFlush();
    } @catch (__unused id e) {}
    gStopped = 0; gState |= ST_ACTIVE; gState &= ~ST_STOPPED;
}

static void fbTick(void) {
    double lat = 0, lng = 0;
    BOOL have = fbReadCoord(&lat, &lng);
    if (have) fbDriveSim(lat, lng);
    else if (!gStopped) fbStopSim();
    fbStatus(have ? 1 : 0);
}

int main(void) {
    @autoreleasepool {
        gLog = os_log_create("com.fembabe.geosim", "sim");
        // iOS-version gate: the CLSimulationManager feed was derived on iOS 18 and is only part of the iOS-18 GPS stack.
        // On iOS 15-17 just idle (KeepAlive would otherwise relaunch us); avoids any CLSimulationManager quirks there.
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 18) { dispatch_main(); return 0; }
        gSelFlush = NSSelectorFromString(@"flush");

        notify_register_check(K_LAT, &tLat); notify_register_check(K_LNG, &tLng);
        notify_register_check(K_VALID, &tValid);
        if (notify_register_check(K_JIT, &tJit) != NOTIFY_STATUS_OK) tJit = -1;
        notify_register_check(K_SPID, &tSPid); notify_register_check(K_SHB, &tSHb);
        notify_register_check(K_SVALID, &tSValid); notify_register_check(K_SSTATE, &tSState);
        if (tSPid >= 0) notify_set_state(tSPid, ((uint64_t)getpid() << 32) | ((uint64_t)time(NULL) & 0xffffffff));

        Class smc = objc_getClass("CLSimulationManager");
        if (smc) {
            gSim = [[smc alloc] init];
            if (gSim) {
                gState |= ST_ALLOC;
                if ([gSim respondsToSelector:gSelFlush]) gState |= ST_FLUSHOK;
                if ([gSim respondsToSelector:@selector(setLocationDeliveryBehavior:)]) gState |= ST_DELIVOK;
            }
            os_log(gLog, "FemBabeGeoSim: CLSimulationManager alloc=%d flush=%d deliv=%d",
                   gSim != nil, (gState & ST_FLUSHOK) != 0, (gState & ST_DELIVOK) != 0);
        } else {
            os_log_error(gLog, "FemBabeGeoSim: CLSimulationManager class not found");
        }

        gQ = dispatch_queue_create("com.fembabe.geosim", DISPATCH_QUEUE_SERIAL);

        // Clean teardown via dispatch signal sources (not a raw POSIX handler, which must not call ObjC/CLSimulation).
        signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN);
        dispatch_source_t sigt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, gQ);
        dispatch_source_set_event_handler(sigt, ^{ @autoreleasepool { fbStopSim(); } _exit(0); });
        dispatch_resume(sigt);
        dispatch_source_t sigi = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, gQ);
        dispatch_source_set_event_handler(sigi, ^{ @autoreleasepool { fbStopSim(); } _exit(0); });
        dispatch_resume(sigi);

        int token;
        notify_register_dispatch(K_UPD, &token, gQ, ^(int t){ (void)t; @autoreleasepool { fbTick(); } });

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQ);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0),
                                  (uint64_t)(FB_TICK * NSEC_PER_SEC), (uint64_t)(0.2 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { fbTick(); } });
        dispatch_resume(timer);

        os_log(gLog, "FemBabeGeoSim: running (pid %d)", getpid());
        dispatch_main();
    }
    return 0;
}
