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
#define K_NOGRAIN  "com.fembabe.realism.nograin"    // 1 = grain off (grain is ON by default)
#define K_GRAINAMP "com.fembabe.realism.grainamp"   // live amplitude in thousandths (e.g. 12 -> 0.012); 0 = use default
#define K_WARMUP   "com.fembabe.realism.warmupms"   // cold-start hold, ms; 0 = default (WARMUP_SEC). Set small (e.g. 1) to effectively disable.
#define MAX_PIXELS (5 * 1000 * 1000)   // skip buffers bigger than ~5MP (the 12MP still capture); video preview is <2MP

// --- calibration (iPhone 11-ish) ---
#define DRIFT_AMP     0.015      // +/- 1.5% exposure wander
#define DRIFT_W       0.33       // rad/s (~19 s period)
#define RPPG_AMP      0.005      // 0.5% luma pulse (invisible, rPPG-detectable)
#define RPPG_BPM      66.0       // resting heart rate
#define PULSE_N       256        // pulse LUT resolution
#define GRAIN_AMP     0.012      // default sensor-noise amplitude (~1.2% of full range), subtle + luma-modulated
#define WARMUP_SEC    2.0        // hold the GPU pass off for the first N s of a cold session (engine cold-start ramp)
#define SESSION_GAP   1.0        // a render gap larger than this starts a new (cold) session

static os_log_t gLog;
static int tOff = -1, tNoRppg = -1, tNoGrain = -1, tGrainAmp = -1, tWarmup = -1;
static double gLastRender = 0.0, gSessionStart = 0.0;   // cold-session warmup tracking
static IMP gOrigRender;

static float   gPulse[PULSE_N];
static CIColorKernel *gGrain;    // compiled once at load; GPU per-pixel noise, no CPU readback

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
// GPU luma-modulated sensor grain. One CIColorKernel pass, fused into the render that already runs on the GPU:
//  - per-pixel value-noise hashed from destCoord()+seed (seed changes each frame -> temporally fresh, like real
//    sensor noise, NOT a static fixed-pattern that would itself be a tell),
//  - amplitude = read-noise floor + shot noise that grows with sqrt(luma) (physical sensor model),
//  - added equally to RGB so it reads as luminance noise; chroma essentially untouched.
// No sampler reads of neighbours, no CPU readback, no allocation -> negligible GPU cost, zero CPU/RAM-per-frame.
static NSString * const kGrainSrc =
    @"kernel vec4 fbGrain(__sample s, float seed, float amp) {\n"
    @"  vec2 p = destCoord();\n"
    @"  float n = fract(sin(dot(p, vec2(12.9898, 78.233)) + seed) * 43758.5453) - 0.5;\n"
    @"  float luma = clamp(dot(s.rgb, vec3(0.299, 0.587, 0.114)), 0.0, 1.0);\n"
    @"  float sigma = amp * (0.5 + 0.5 * sqrt(luma));\n"   // read-noise floor + sqrt(signal) shot noise
    @"  return vec4(s.rgb + n * sigma, s.a);\n"
    @"}";
static void fbBuildGrain(void) {
    @try {
        // The string-based CI kernel API is deprecated (iOS 12+) but still functional on iOS 18 and avoids shipping a
        // precompiled .ci.metallib; suppress just the deprecation warning so -Werror doesn't trip. nil -> grain no-ops.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray *ks = [CIColorKernel kernelsWithString:kGrainSrc];
#pragma clang diagnostic pop
        if (ks.count) gGrain = (CIColorKernel *)ks.firstObject;
    } @catch (__unused id e) { gGrain = nil; }
}
static double fbGrainAmp(void) {
    uint64_t v = fbState(tGrainAmp);
    return v ? (double)v / 1000.0 : GRAIN_AMP;   // live-tunable via notify; 0 -> default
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

        // 2) sensor grain (GPU kernel, luma-modulated, temporally fresh). Vignette stays removed. Grain is the
        //    liveness-relevant tell SpecterCam's libspcamnorm adds and a weak video fails without; here it costs one
        //    fused GPU pass and no CPU/RAM. On by default; com.fembabe.realism.nograin == 1 disables just grain.
        if (gGrain && fbState(tNoGrain) == 0) {
            double amp = fbGrainAmp();
            if (amp > 0.0) {
                float seed = (float)fmod(t * 60.0, 6283.0);   // new phase each frame -> fresh noise field
                CIImage *g = [gGrain applyWithExtent:img.extent
                                            arguments:@[img, @(seed), @(amp)]];
                if (g) img = g;
            }
        }
        return img;
    } @catch (__unused id e) { return imageIn; }
}

// -[CIContext render:toCVPixelBuffer:bounds:colorSpace:]  (bounds = CGRect HFA in d0-d3, cs = x4)
static void fb_render(id self, SEL _cmd, id image, id dstBuf, CGRect bounds, id cs) {
    id img = image;
    // Cold-start warmup gate: on a fresh session (first frame, or after a >SESSION_GAP idle), the engine is still
    // building its graph / loading the video asset reader and the feed stutters. Adding a per-frame GPU pass on top
    // of that cold ramp makes it worse (confirmed: with realism off, cold first-open is smooth). So pass frames
    // through untouched until the session has been running WARMUP_SEC, then engage. Warm sessions are unaffected.
    double now = fbNow();
    if (gLastRender == 0.0 || now - gLastRender > SESSION_GAP) gSessionStart = now;  // cold session start
    gLastRender = now;
    uint64_t wv = fbState(tWarmup);
    double warmup = wv ? (double)wv / 1000.0 : WARMUP_SEC;
    BOOL warmed = (now - gSessionStart) >= warmup;
    if (warmed && fbState(tOff) != 1) img = fbApplyFilters(image);   // GPU filters on the input; no CPU buffer touch
    ((void (*)(id, SEL, id, id, CGRect, id))gOrigRender)(self, _cmd, img, dstBuf, bounds, cs);
}

__attribute__((constructor)) static void FBRealismInit(void) {
    @autoreleasepool {
        NSString *proc = NSProcessInfo.processInfo.processName ?: @"";
        if (!([proc isEqualToString:@"cameracaptured"] || [proc isEqualToString:@"applecamerad"] ||
              [proc isEqualToString:@"mediaserverd"] || [proc isEqualToString:@"avconferenced"])) return;
        // iOS-version gate: this CIContext-render hook was built and tested only against iOS 18's media pipeline. On
        // iOS 15-17 it crash-looped mediaserverd -> Dopamine watchdog. Install the hook ONLY on iOS 18+. (One universal
        // deb: older iOS keeps the camera engine, just without this realism post-process.)
        if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion < 18) return;
        gLog = os_log_create("com.fembabe.realism", "cam");

        notify_register_check(K_OFF, &tOff);
        notify_register_check(K_NORPPG, &tNoRppg);
        notify_register_check(K_NOGRAIN, &tNoGrain);
        notify_register_check(K_GRAINAMP, &tGrainAmp);
        notify_register_check(K_WARMUP, &tWarmup);
        fbBuildPulse();
        fbBuildGrain();
        // Pre-compile the CoreImage filter chain (CIExposureAdjust + grain kernel -> Metal) off the critical path on a
        // throwaway tiny image, so when the warmup gate engages mid-session there is no one-frame shader-compile hitch.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                @try {
                    CIImage *dummy = [[CIImage imageWithColor:[CIColor colorWithRed:0.5 green:0.5 blue:0.5 alpha:1.0]]
                                       imageByCroppingToRect:CGRectMake(0, 0, 16, 16)];
                    CIImage *out = (CIImage *)fbApplyFilters(dummy);
                    CIContext *ctx = [CIContext contextWithOptions:nil];
                    CGImageRef cg = [ctx createCGImage:out fromRect:CGRectMake(0, 0, 16, 16)];
                    if (cg) CGImageRelease(cg);
                } @catch (__unused id e) {}
            }
        });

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
