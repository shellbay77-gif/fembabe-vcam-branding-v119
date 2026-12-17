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

// GPU path (4.0.153): effects are Core Image filters applied to the INPUT image of the render that already runs on
// the GPU, so there is no CPU readback of the IOSurface (that readback was ~12ms/frame and caused thermal fps decay).
// Default ON (features kept); the still-capture path is left untouched (images above the preview resolution are passed
// through unfiltered, so the shutter has no black bars). Off-switch: com.fembabe.realism.off == 1 disables everything;
// com.fembabe.realism.norppg == 1 disables just the pulse.
#define K_OFF    "com.fembabe.realism.off"
#define K_NORPPG "com.fembabe.realism.norppg"
#define MAX_PIXELS (5 * 1000 * 1000)   // skip buffers bigger than ~5MP (the 12MP still capture); video preview is <2MP

// --- calibration (iPhone 11-ish) ---
#define GRAIN_AMP     1.0        // +/- luma levels of sensor noise (GPU; softened by blur below)
#define VIGNETTE_STR  0.12       // subtle, front-camera-like edge falloff (0 = none)
#define DRIFT_AMP     0.015      // +/- 1.5% exposure wander
#define DRIFT_W       0.33       // rad/s (~19 s period)
#define RPPG_AMP      0.005      // 0.5% luma pulse (invisible, rPPG-detectable)
#define RPPG_BPM      66.0       // resting heart rate
#define PULSE_N       256        // pulse LUT resolution

static os_log_t gLog;
static int tOff = -1, tNoRppg = -1;
static IMP gOrigRender;
static _Atomic(unsigned) gFrames;

static float   gPulse[PULSE_N];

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
// Build the GPU filter chain on the INPUT CIImage. No CPU access to the pixel buffer at all.
static id fbApplyFilters(id imageIn) {
    @try {
        CIImage *img = (CIImage *)imageIn;
        if (!img) return imageIn;
        CGRect ext = img.extent;
        if (CGRectIsInfinite(ext) || CGRectIsEmpty(ext)) return imageIn;
        if ((double)ext.size.width * ext.size.height > (double)MAX_PIXELS) return imageIn; // leave the still capture clean

        double t = fbNow();
        double gain = 1.0 + DRIFT_AMP * sin(t * DRIFT_W);          // exposure drift
        if (fbState(tNoRppg) == 0) {
            double phase = fmod(t * (RPPG_BPM / 60.0), 1.0);
            int pi = (int)(phase * PULSE_N); if (pi < 0) pi = 0; if (pi >= PULSE_N) pi = PULSE_N - 1;
            gain *= (1.0 + RPPG_AMP * gPulse[pi]);                 // + rPPG pulse
        }

        // 1) exposure drift + pulse  (multiplicative -> EV = log2(gain))
        CIFilter *ex = [CIFilter filterWithName:@"CIExposureAdjust"];
        if (ex) { [ex setValue:img forKey:kCIInputImageKey];
                  [ex setValue:@(log2(gain)) forKey:@"inputEV"];
                  if (ex.outputImage) img = ex.outputImage; }

        // 2) lens vignette  (procedural on the GPU; no mask buffer)
        CIFilter *vg = [CIFilter filterWithName:@"CIVignetteEffect"];
        if (vg) { [vg setValue:img forKey:kCIInputImageKey];
                  [vg setValue:[CIVector vectorWithX:CGRectGetMidX(ext) Y:CGRectGetMidY(ext)] forKey:kCIInputCenterKey];
                  [vg setValue:@(hypot(ext.size.width, ext.size.height) * 0.5) forKey:kCIInputRadiusKey];
                  [vg setValue:@(VIGNETTE_STR * 2.5) forKey:kCIInputIntensityKey];
                  if (vg.outputImage) img = vg.outputImage; }

        // 3) sensor grain  (scrolled, desaturated, zero-mean random noise added on the GPU)
        unsigned f = atomic_fetch_add(&gFrames, 1);
        CIFilter *rnd = [CIFilter filterWithName:@"CIRandomGenerator"];
        CIImage *noise = rnd ? rnd.outputImage : nil;
        if (noise) {
            noise = [noise imageByApplyingTransform:CGAffineTransformMakeTranslation((CGFloat)((f * 37) % 512),
                                                                                     (CGFloat)((f * 53) % 512))];
            CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];   // low-freq, film-like, not harsh per-pixel noise
            if (blur) { [blur setValue:noise forKey:kCIInputImageKey];
                        [blur setValue:@(0.9) forKey:kCIInputRadiusKey];
                        if (blur.outputImage) noise = blur.outputImage; }
            CIFilter *cm = [CIFilter filterWithName:@"CIColorMatrix"];
            if (cm) {
                CGFloat s = (GRAIN_AMP / 255.0) * (2.0 / 3.0); CGFloat b = GRAIN_AMP / 255.0;
                [cm setValue:noise forKey:kCIInputImageKey];
                [cm setValue:[CIVector vectorWithX:s Y:s Z:s W:0] forKey:@"inputRVector"];
                [cm setValue:[CIVector vectorWithX:s Y:s Z:s W:0] forKey:@"inputGVector"];
                [cm setValue:[CIVector vectorWithX:s Y:s Z:s W:0] forKey:@"inputBVector"];
                [cm setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputAVector"];
                [cm setValue:[CIVector vectorWithX:-b Y:-b Z:-b W:1] forKey:@"inputBiasVector"];
                if (cm.outputImage) {
                    CIImage *g = [cm.outputImage imageByCroppingToRect:ext];
                    CIFilter *add = [CIFilter filterWithName:@"CIAdditionCompositing"];
                    if (add) { [add setValue:g forKey:kCIInputImageKey];
                               [add setValue:img forKey:kCIInputBackgroundImageKey];
                               if (add.outputImage) img = [add.outputImage imageByCroppingToRect:ext]; }
                }
            }
        }
        return img;
    } @catch (__unused id e) { return imageIn; }
}

// -[CIContext render:toCVPixelBuffer:bounds:colorSpace:]  (bounds = CGRect HFA in d0-d3, cs = x4)
static void fb_render(id self, SEL _cmd, id image, id dstBuf, CGRect bounds, id cs) {
    id img = image;
    if (fbState(tOff) != 1) img = fbApplyFilters(image);   // GPU filters on the input; no CPU buffer touch
    ((void (*)(id, SEL, id, id, CGRect, id))gOrigRender)(self, _cmd, img, dstBuf, bounds, cs);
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
