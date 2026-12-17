// FemBabeRealism - camera sensor-realism + rPPG pulse post-process. Loaded into the camera media daemons.
//
// FemBabe's feed is already sharp (GPU Core Image) but CLEAN - a too-clean, too-static image is itself a liveness
// tell, and lacks the calibrated grain SpecterCam adds. This module post-processes FemBabe's already-rendered frame
// (it hooks the per-frame -[CIContext render:toCVPixelBuffer:bounds:colorSpace:] the engine already calls, and edits
// the destination Y plane right after) to add physical-sensor realism PLUS a synthetic blood-flow pulse:
//   1. Calibrated grain       - iPhone 11-style luminance noise (real sensors are noisy).
//   2. Lens vignette          - slight radial darkening toward the edges.
//   3. Exposure drift         - slow +/- luma wander (real auto-exposure never sits perfectly still).
//   4. rPPG pulse (bloodflow) - a subtle ~66 bpm periodic luma modulation with a realistic PPG waveform, so a
//                               liveness check that measures pulse-from-skin (remote photoplethysmography) detects a
//                               live heartbeat. ~0.5% amplitude: below the eye's flicker threshold, above rPPG's
//                               detection floor. Nothing else (incl. SpecterCam) does this.
//
// Reaches RootHide-blacklisted apps because it runs in the camera DAEMONS (cameracaptured/applecamerad/mediaserverd),
// not the app process. Toggles via notify: com.fembabe.realism.on (master, default 1), com.fembabe.realism.rppg
// (pulse, default 1). Everything no-ops when off -> stock FemBabe feed. Per-frame work is a single fixed-point pass
// over the Y plane (cheap); a crash only affects the camera pipeline (restarts), never the system.
#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <notify.h>
#include <os/log.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <mach/mach_time.h>
#include <arm_neon.h>

// Default OFF so the camera/still path is untouched unless explicitly enabled (4.0.148 shipped it default-on and that
// regressed shutter capture with black bars). Default ON (features kept); the shutter is protected by only ever
// touching the 420 video frames below the still-capture resolution. Off-switch: com.fembabe.realism.off == 1 disables
// everything; com.fembabe.realism.norppg == 1 disables just the pulse.
#define K_OFF    "com.fembabe.realism.off"
#define K_NORPPG "com.fembabe.realism.norppg"
#define MAX_PIXELS (5 * 1000 * 1000)   // skip buffers bigger than ~5MP (the 12MP still capture); video preview is <2MP

// --- calibration (iPhone 11-ish) ---
#define GRAIN_AMP     3          // +/- luma levels of sensor noise (uniform; NEON path)
#define VIGNETTE_STR  0.12       // subtle, front-camera-like edge falloff (0 = none)
#define DRIFT_AMP     0.015      // +/- 1.5% exposure wander
#define DRIFT_W       0.33       // rad/s (~19 s period)
#define RPPG_AMP      0.005      // 0.5% luma pulse (invisible, rPPG-detectable)
#define RPPG_BPM      66.0       // resting heart rate
#define PULSE_N       256        // pulse LUT resolution
#define GRAIN_TILE    256        // noise tile size

static os_log_t gLog;
static int tOff = -1, tNoRppg = -1;
static IMP gOrigRender;
static _Atomic(unsigned) gFrames;

#define GRAIN_PAD 16             // extra cols so a 16-wide NEON load never wraps the grain row
static int8_t  gGrain[GRAIN_TILE * (GRAIN_TILE + GRAIN_PAD)];
static float   gPulse[PULSE_N];
static int8_t  *gVig = NULL;     // per-pixel vignette DELTA = (vig-1.0)*256, in [-31,0]; applied as y += (y*d)>>8
static int gVigW = 0, gVigH = 0;

static double fbNow(void) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * (double)tb.numer / (double)tb.denom / 1e9;
}
static uint64_t fbState(int tok) {
    if (tok < 0) return 0;
    uint64_t v = 0;
    if (notify_get_state(tok, &v) != NOTIFY_STATUS_OK) return 0;
    return v;
}

// A realistic single-cycle photoplethysmography waveform (systolic peak + dicrotic notch), zero-mean, range ~[-1,1].
static void fbBuildPulse(void) {
    double raw[PULSE_N], mean = 0;
    for (int i = 0; i < PULSE_N; i++) {
        double p = (double)i / PULSE_N;                 // phase 0..1
        // systolic upstroke/peak ~0.15, dicrotic bump ~0.45, diastolic decay
        double systole  = exp(-pow((p - 0.15) / 0.09, 2.0));
        double dicrotic = 0.35 * exp(-pow((p - 0.45) / 0.12, 2.0));
        raw[i] = systole + dicrotic;
        mean += raw[i];
    }
    mean /= PULSE_N;
    double amax = 0;
    for (int i = 0; i < PULSE_N; i++) { raw[i] -= mean; if (fabs(raw[i]) > amax) amax = fabs(raw[i]); }
    for (int i = 0; i < PULSE_N; i++) gPulse[i] = (float)(amax > 0 ? raw[i] / amax : 0.0);
}
static void fbBuildGrain(void) {
    unsigned seed = 0x9e3779b9u;
    for (int r = 0; r < GRAIN_TILE; r++) {
        int8_t *row = gGrain + r * (GRAIN_TILE + GRAIN_PAD);
        for (int i = 0; i < GRAIN_TILE; i++) {
            seed = seed * 1664525u + 1013904223u;       // LCG
            row[i] = (int8_t)((int)((seed >> 24) % (2 * GRAIN_AMP + 1)) - GRAIN_AMP);
        }
        for (int i = 0; i < GRAIN_PAD; i++) row[GRAIN_TILE + i] = row[i];  // wrap pad: 16-wide loads never cross
    }
}
static void fbBuildVignette(int w, int h) {
    if (gVig && gVigW == w && gVigH == h) return;
    int8_t *v = malloc((size_t)w * h);
    if (!v) return;
    double cx = w * 0.5, cy = h * 0.5, rmax2 = cx * cx + cy * cy;
    for (int y = 0; y < h; y++) {
        double dy = y - cy;
        for (int x = 0; x < w; x++) {
            double dx = x - cx, r2 = (dx * dx + dy * dy) / rmax2;   // 0 center .. 1 corner
            int d = (int)(-VIGNETTE_STR * r2 * 256.0 - 0.5);        // delta = (f-1.0)*256, in [-31,0]
            if (d < -127) d = -127; if (d > 0) d = 0;
            v[y * w + x] = (int8_t)d;
        }
    }
    free(gVig); gVig = v; gVigW = w; gVigH = h;
}

// NEON hot path: all effects as signed deltas in int16 lanes (overflow-safe), 16 pixels/iteration, no branches.
static void fbPostProcess(CVPixelBufferRef buf) {
    if (!buf) return;
    OSType fmt = CVPixelBufferGetPixelFormatType(buf);
    if (fmt != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && fmt != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) return; // video frames only; never the still-capture buffer
    if ((uint64_t)CVPixelBufferGetWidth(buf) * CVPixelBufferGetHeight(buf) > MAX_PIXELS) return; // skip the full-res still (the black-bar path) + heavy buffers
    if (CVPixelBufferLockBaseAddress(buf, 0) != kCVReturnSuccess) return;
    @try {
        int w = (int)CVPixelBufferGetWidthOfPlane(buf, 0);
        int h = (int)CVPixelBufferGetHeightOfPlane(buf, 0);
        size_t bpr = CVPixelBufferGetBytesPerRowOfPlane(buf, 0);
        uint8_t *Y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(buf, 0);
        if (!Y || w < 64 || h < 64) { CVPixelBufferUnlockBaseAddress(buf, 0); return; }
        fbBuildVignette(w, h);
        if (!gVig) { CVPixelBufferUnlockBaseAddress(buf, 0); return; }

        double t = fbNow();
        double gain = 1.0 + DRIFT_AMP * sin(t * DRIFT_W);          // exposure drift
        if (fbState(tNoRppg) == 0) {
            double phase = fmod(t * (RPPG_BPM / 60.0), 1.0);
            int pi = (int)(phase * PULSE_N); if (pi < 0) pi = 0; if (pi >= PULSE_N) pi = PULSE_N - 1;
            gain *= (1.0 + RPPG_AMP * gPulse[pi]);                 // + rPPG pulse
        }
        int16_t gainDelta = (int16_t)((gain - 1.0) * 256.0);       // small signed delta (~ +/-6); y += (y*d)>>8
        int16x8_t vGain = vdupq_n_s16(gainDelta);
        unsigned f = atomic_fetch_add(&gFrames, 1);
        int gx = (int)(f * 13) & (GRAIN_TILE - 1);
        int gy = (int)(f * 7)  & (GRAIN_TILE - 1);

        for (int y = 0; y < h; y++) {
            uint8_t *row = Y + (size_t)y * bpr;
            const int8_t *vrow = gVig + (size_t)y * w;
            const int8_t *grow = gGrain + ((y + gy) & (GRAIN_TILE - 1)) * (GRAIN_TILE + GRAIN_PAD);
            int x = 0;
            for (; x + 16 <= w; x += 16) {
                uint8x16_t y8 = vld1q_u8(row + x);
                int16x8_t ylo = vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(y8)));
                int16x8_t yhi = vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(y8)));
                // exposure drift + pulse (global delta)
                ylo = vaddq_s16(ylo, vshrq_n_s16(vmulq_s16(ylo, vGain), 8));
                yhi = vaddq_s16(yhi, vshrq_n_s16(vmulq_s16(yhi, vGain), 8));
                // lens vignette (per-pixel delta)
                int8x16_t vd = vld1q_s8(vrow + x);
                int16x8_t vdlo = vmovl_s8(vget_low_s8(vd)), vdhi = vmovl_s8(vget_high_s8(vd));
                ylo = vaddq_s16(ylo, vshrq_n_s16(vmulq_s16(ylo, vdlo), 8));
                yhi = vaddq_s16(yhi, vshrq_n_s16(vmulq_s16(yhi, vdhi), 8));
                // grain (per-pixel additive; padded row => no wrap)
                int8x16_t g = vld1q_s8(grow + ((x + gx) & (GRAIN_TILE - 1)));
                ylo = vaddq_s16(ylo, vmovl_s8(vget_low_s8(g)));
                yhi = vaddq_s16(yhi, vmovl_s8(vget_high_s8(g)));
                // saturating narrow back to u8 [0,255]
                vst1q_u8(row + x, vcombine_u8(vqmovun_s16(ylo), vqmovun_s16(yhi)));
            }
            for (; x < w; x++) {   // scalar tail
                int yv = row[x];
                yv += (yv * gainDelta) >> 8;
                yv += (yv * vrow[x]) >> 8;
                yv += grow[(x + gx) & (GRAIN_TILE - 1)];
                row[x] = (uint8_t)(yv < 0 ? 0 : (yv > 255 ? 255 : yv));
            }
        }
    } @catch (__unused id e) {}
    CVPixelBufferUnlockBaseAddress(buf, 0);
}

// -[CIContext render:toCVPixelBuffer:bounds:colorSpace:]  (bounds = CGRect HFA in d0-d3, cs = x4)
static void fb_render(id self, SEL _cmd, id image, id dstBuf, CGRect bounds, id cs) {
    ((void (*)(id, SEL, id, id, CGRect, id))gOrigRender)(self, _cmd, image, dstBuf, bounds, cs);
    if (dstBuf && fbState(tOff) != 1) fbPostProcess((__bridge CVPixelBufferRef)dstBuf);
}

__attribute__((constructor)) static void FBRealismInit(void) {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
        if (!([proc isEqualToString:@"cameracaptured"] || [proc isEqualToString:@"applecamerad"] ||
              [proc isEqualToString:@"mediaserverd"] || [proc isEqualToString:@"avconferenced"])) return;
        gLog = os_log_create("com.fembabe.realism", "cam");

        notify_register_check(K_OFF, &tOff);
        notify_register_check(K_NORPPG, &tNoRppg);
        fbBuildPulse();
        fbBuildGrain();

        Class ctx = objc_getClass("CIContext");
        SEL sel = @selector(render:toCVPixelBuffer:bounds:colorSpace:);
        Method m = ctx ? class_getInstanceMethod(ctx, sel) : NULL;
        if (m) {
            gOrigRender = method_getImplementation(m);
            method_setImplementation(m, (IMP)fb_render);
            os_log(gLog, "FemBabeRealism: installed in %{public}@ (grain+vignette+drift+rPPG)", proc);
        } else {
            os_log_error(gLog, "FemBabeRealism: CIContext render: not found in %{public}@", proc);
        }
    }
}
