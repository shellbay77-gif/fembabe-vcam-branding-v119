// FemBabeCamFix: loaded into cameracaptured/applecamerad next to VCCamGraph.
//
// Shutter photo with a rotated gallery source (panel Rotate left/right, 90/270 degrees).
// VCCamGraph's photo composer (VCCamGraph+0xa680, arm64e slice) sizes its working canvas from the served photo's own
// width/height (swapped only for the sensor orientation) and ignores the user rotation. It then calls the
// transform step (+0xe964), which rotates the picture and crops it to that canvas, and renders the canvas into
// the camera's photo buffer (+0xb82c). With a 90/270 rotation the canvas has the wrong shape, so only the middle
// square of the picture survives. Swapping the canvas width/height for those two calls (and only when called
// from the composer) keeps the whole rotated picture, matching the preview.
//
// Black side bars: the same render step fits the picture inside the photo and fills the rest with black. The
// preview instead fills the frame when the shapes are close (a 2:3 or 9:16 picture in a 3:4 photo). For both
// photo paths (composer +0xa680 and live-frame fallback +0xa970), an unrotated picture whose shape is within 35%
// of the photo's is cut (centred) to the photo's shape before the render, so the photo matches the preview.
//
// Wrong rotation: the rotation the transform applies comes from the served photo record (settings+8), which is
// intermittently stale (e.g. 180 or 0 when the panel is at 90). The live preview record (vcam_ccframe.bin) always
// carries the panel's current rotation, so before the composer's transform we overwrite settings+8 with the frame
// record's rotation. The photo then rotates exactly like the preview.
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <mach-o/dyld.h>
#include <ptrauth.h>
#include <stdint.h>
#include <string.h>
#include <notify.h>

typedef void *(*TransformFn)(void *, uint64_t, uint64_t, uint64_t, uint64_t, void *, void *, double, double);
typedef uint64_t (*RenderFn)(void *, void *, uint64_t, uint64_t);

// Offsets inside VCCamGraph.dylib for the slice this dylib runs against. The shipped VCCamGraph is fat; the arm64
// slice has the same functions in the same order, located by matching the arm64e functions instruction by instruction.
#if __arm64e__
#define OFF_TRANSFORM 0xe964
#define OFF_RENDER 0xb82c
#define OFF_TRANSFORM_CALL 0xa848
#define OFF_RENDER_CALL 0xa86c
#define OFF_FALLBACK_CALL 0xa9b8
#define OFF_LIVE_RET 0x10828
static const uint8_t transformStart[12] = {0x7f, 0x23, 0x03, 0xd5, 0xef, 0x3b, 0xb6, 0x6d, 0xed, 0x33, 0x01, 0x6d};
static const uint8_t renderStart[12] = {0x7f, 0x23, 0x03, 0xd5, 0xff, 0x43, 0x04, 0xd1, 0xef, 0x3b, 0x07, 0x6d};
static const uint8_t transformCall[4] = {0x47, 0x10, 0x00, 0x94};
static const uint8_t renderCall[4] = {0xf0, 0x03, 0x00, 0x94};
static const uint8_t fallbackRenderCall[4] = {0x9d, 0x03, 0x00, 0x94};
#else
#define OFF_TRANSFORM 0xe84c
#define OFF_RENDER 0xb81c
#define OFF_TRANSFORM_CALL 0xa860
#define OFF_RENDER_CALL 0xa884
#define OFF_FALLBACK_CALL 0xa9cc
#define OFF_LIVE_RET 0xffffffff
static const uint8_t transformStart[12] = {0xef, 0x3b, 0xb6, 0x6d, 0xed, 0x33, 0x01, 0x6d, 0xeb, 0x2b, 0x02, 0x6d};
static const uint8_t renderStart[12] = {0xff, 0x43, 0x04, 0xd1, 0xef, 0x3b, 0x07, 0x6d, 0xed, 0x33, 0x08, 0x6d};
static const uint8_t transformCall[4] = {0xfb, 0x0f, 0x00, 0x94};
static const uint8_t renderCall[4] = {0xe6, 0x03, 0x00, 0x94};
static const uint8_t fallbackRenderCall[4] = {0x94, 0x03, 0x00, 0x94};
#endif
#define RET_TRANSFORM (OFF_TRANSFORM_CALL + 4)
#define RET_RENDER (OFF_RENDER_CALL + 4)
#define LIVE_ROT_HOLD 3   // frames a new live-preview angle must persist before it's applied (debounce; ~100ms)

static uintptr_t vcBase;
static TransformFn origTransform;
static RenderFn origRender;
static __thread int swapNextRender;

static uintptr_t returnAddress(void *p) { return (uintptr_t)ptrauth_strip(p, ptrauth_key_return_address); }

// ---- 4.0.91 DIAGNOSTIC: per-second call statistics, written to camgraph/fembabe_camfix_<process>.txt ----
// Counts how often each camera path runs through our hooks and how long our full-size redraw takes, so a lag in
// Photo mode can be traced without attaching a debugger to the camera daemon. Cheap: a few atomic adds per call and
// one small file append per second.
#include <time.h>
#include <stdlib.h>
static uint64_t stTransformAll, stTransformComposer, stRenderStill, stRenderLive, stRenderOther, stRedraw, stRedrawNs, stOrigStillNs;
static uint32_t stLastW, stLastH;
static uint64_t stLastFlush;
static int stFlushing;
static uint64_t nowNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void statsMaybeFlush(void) {
    uint64_t now = nowNs();
    uint64_t last = __atomic_load_n(&stLastFlush, __ATOMIC_RELAXED);
    if (last && now - last < 1000000000ull) return;
    if (__atomic_exchange_n(&stFlushing, 1, __ATOMIC_ACQUIRE)) return;
    if (!last) { __atomic_store_n(&stLastFlush, now, __ATOMIC_RELAXED); __atomic_store_n(&stFlushing, 0, __ATOMIC_RELEASE); return; }
    double secs = (double)(now - last) / 1e9;
    uint64_t ta = __atomic_exchange_n(&stTransformAll, 0, __ATOMIC_RELAXED), tc = __atomic_exchange_n(&stTransformComposer, 0, __ATOMIC_RELAXED);
    uint64_t rs = __atomic_exchange_n(&stRenderStill, 0, __ATOMIC_RELAXED), rl = __atomic_exchange_n(&stRenderLive, 0, __ATOMIC_RELAXED);
    uint64_t ro = __atomic_exchange_n(&stRenderOther, 0, __ATOMIC_RELAXED), rd = __atomic_exchange_n(&stRedraw, 0, __ATOMIC_RELAXED);
    uint64_t rdns = __atomic_exchange_n(&stRedrawNs, 0, __ATOMIC_RELAXED), osns = __atomic_exchange_n(&stOrigStillNs, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&stLastFlush, now, __ATOMIC_RELAXED);
    char path[256];
    snprintf(path, sizeof path, "/var/mobile/Library/Caches/com.apple.cameracaptured/camgraph/fembabe_camfix_%s.txt", getprogname());
    FILE *f = fopen(path, "a");
    if (f) {
        if (ftell(f) > 400000) { fclose(f); f = fopen(path, "w"); }
        if (f) {
            fprintf(f, "t=%.1f per_s: transform=%.1f composer=%.1f render_still=%.1f render_live=%.1f render_other=%.1f redraw=%.1f redraw_ms_avg=%.2f orig_still_ms_avg=%.2f last_dest=%ux%u\n",
                    (double)now / 1e9, ta / secs, tc / secs, rs / secs, rl / secs, ro / secs, rd / secs,
                    rd ? (double)rdns / rd / 1e6 : 0.0, rs ? (double)osns / rs / 1e6 : 0.0, stLastW, stLastH);
            fclose(f);
        }
    }
    __atomic_store_n(&stFlushing, 0, __ATOMIC_RELEASE);
}

// Rotation the live preview was last drawn with, from vcam_ccframe.bin. Layout: outer magic 'CCJM' (0x43434a4d)
// at 0, inner 'CCJ2' record at +0x10, rotation (degrees) at +0x38. Returns 0/90/180/270, or -1 if unavailable.
static int framePreviewRotation(void) {
    static const char *path = "/var/mobile/Library/Caches/com.apple.cameracaptured/camgraph/vcam_ccframe.bin";
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    uint32_t head[16];
    size_t n = fread(head, 1, sizeof head, f);
    fclose(f);
    if (n < 0x3c) return -1;
    if (head[0] != 0x43434a4d || head[4] != 0x43434a32) return -1;  // outer + inner magic
    int degrees = (int)head[0xe];  // 0x38 / 4
    degrees = ((degrees % 360) + 360) % 360;
    if (degrees == 0 || degrees == 90 || degrees == 180 || degrees == 270) return degrees;
    return -1;
}

static void *transformHook(void *image, uint64_t x1, uint64_t x2, uint64_t width, uint64_t height, void *x5,
                           void *settings, double sourceWidth, double sourceHeight) {
    __atomic_add_fetch(&stTransformAll, 1, __ATOMIC_RELAXED);
    uintptr_t xfCaller = returnAddress(__builtin_return_address(0));
    if (xfCaller == vcBase + RET_TRANSFORM) {
        __atomic_add_fetch(&stTransformComposer, 1, __ATOMIC_RELAXED);
        swapNextRender = 0;
        if (settings) {
            // Correct the stale served-photo rotation with the preview's current rotation.
            int frameRot = framePreviewRotation();
            if (frameRot >= 0) *(int *)((char *)settings + 8) = frameRot;
            int degrees = *(const int *)((const char *)settings + 8);
            degrees = ((degrees % 360) + 360) % 360;
            if (degrees == 90 || degrees == 270) {
                uint64_t t = width; width = height; height = t;
                swapNextRender = 1;
            }
        }
    } else if (xfCaller == vcBase + OFF_LIVE_RET && settings) {
        // Live-preview path: on a video->photo switch the engine flips settings+8 to the incoming angle (and
        // transiently through the default, e.g. 90->0->90) 1-2 frames BEFORE the new photo content arrives, so the
        // outgoing video frame gets rotated = sideways flash. Debounce it: require a new angle to persist
        // LIVE_ROT_HOLD frames before adopting it. A transient reset blip never persists -> never applied; a real
        // rotation change lands a couple frames later, by which time the content has caught up. Rotation stays synced
        // to content without touching pixels. Live path ONLY; the still/shutter composer (RET_TRANSFORM) is untouched,
        // so rotated-shutter/zoom quality is unaffected.
        static int outRot = -1, pendRot = -1, hold = 0;
        int want = *(int *)((char *)settings + 8);
        if (outRot < 0) outRot = want;                  // first frame: adopt as-is
        if (want != outRot) {
            if (want == pendRot) { if (--hold <= 0) { outRot = want; pendRot = -1; } }
            else { pendRot = want; hold = LIVE_ROT_HOLD; }
            *(int *)((char *)settings + 8) = outRot;    // hold the stable angle until the new one persists
        } else { pendRot = -1; hold = 0; }
    }
    void *r = origTransform(image, x1, x2, width, height, x5, settings, sourceWidth, sourceHeight);
    statsMaybeFlush();
    return r;
}

static uint64_t renderHook(void *destination, void *image, uint64_t width, uint64_t height) {
    uintptr_t caller = returnAddress(__builtin_return_address(0));
    // 90/270: match the camera's swapped canvas so its own draw (and the picture's orientation) stay correct.
    if (swapNextRender && caller == vcBase + RET_RENDER) {
        uint64_t t = width; width = height; height = t;
        swapNextRender = 0;
    }
    if (caller == vcBase + RET_RENDER) __atomic_add_fetch(&stRenderStill, 1, __ATOMIC_RELAXED);
    else if (caller == vcBase + OFF_FALLBACK_CALL + 4) __atomic_add_fetch(&stRenderLive, 1, __ATOMIC_RELAXED);
    else __atomic_add_fetch(&stRenderOther, 1, __ATOMIC_RELAXED);
    if (destination) { stLastW = (uint32_t)CVPixelBufferGetWidth((CVPixelBufferRef)destination); stLastH = (uint32_t)CVPixelBufferGetHeight((CVPixelBufferRef)destination); }
    uint64_t t0 = nowNs();
    // Let the camera draw as usual and keep its return value and side effects.
    uint64_t result = origRender(destination, image, width, height);
    if (caller == vcBase + RET_RENDER) __atomic_add_fetch(&stOrigStillNs, nowNs() - t0, __ATOMIC_RELAXED);
    // Then, for the full-size photo buffer only (the preview is smaller and already fills), redraw the picture
    // ourselves scaled to FILL the buffer (crop the overflow, centred) so there are no black side bars. The
    // camera's own draw fits-with-bars and its scaling is driven by an internal rect we don't control; drawing
    // the fill directly sidesteps that entirely and leaves the live preview untouched.
    // Only the gallery still-photo composer (0xa870). NOT the live/fallback path (0xa9bc) — that drives the live
    // preview and USB mode, and redrawing there blacked out USB.
    if (caller == vcBase + RET_RENDER && destination && image) {
        size_t dw = CVPixelBufferGetWidth((CVPixelBufferRef)destination), dh = CVPixelBufferGetHeight((CVPixelBufferRef)destination);
        if (dw >= 2000 && dh >= 2000) {
            CIImage *img = (__bridge CIImage *)image;
            CGRect ext = [img extent];
            double iw = ext.size.width, ih = ext.size.height;
            if (iw >= 2 && ih >= 2 && !isinf(iw) && !isinf(ih)) {
                double scale = fmax((double)dw / iw, (double)dh / ih);
                double tx = ((double)dw - iw * scale) / 2.0 - ext.origin.x * scale;
                double ty = ((double)dh - ih * scale) / 2.0 - ext.origin.y * scale;
                CIImage *filled = [img imageByApplyingTransform:CGAffineTransformMake(scale, 0, 0, scale, tx, ty)];
                if (filled) {
                    static CIContext *ctx; static dispatch_once_t once;
                    dispatch_once(&once, ^{ ctx = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace: NSNull.null, kCIContextOutputColorSpace: NSNull.null, kCIContextCacheIntermediates: @NO}]; });
                    uint64_t r0 = nowNs();
                    [ctx render:filled toCVPixelBuffer:(CVPixelBufferRef)destination bounds:CGRectMake(0, 0, dw, dh) colorSpace:nil];
                    __atomic_add_fetch(&stRedraw, 1, __ATOMIC_RELAXED);
                    __atomic_add_fetch(&stRedrawNs, nowNs() - r0, __ATOMIC_RELAXED);
                }
            }
        }
    }
    statsMaybeFlush();
    return result;
}

static int bytesMatch(uintptr_t address, const uint8_t *expected, size_t length) {
    return memcmp((const void *)address, expected, length) == 0;
}

static void imageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    if (vcBase) return;
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname || !strstr(info.dli_fname, "/VCCamGraph.dylib")) return;
    uintptr_t base = (uintptr_t)header;
    // Only the exact VCCamGraph build shipped in this package: check both functions and both call sites.
    if (!bytesMatch(base + OFF_TRANSFORM, transformStart, sizeof transformStart) ||
        !bytesMatch(base + OFF_RENDER, renderStart, sizeof renderStart) ||
        !bytesMatch(base + OFF_TRANSFORM_CALL, transformCall, sizeof transformCall) ||
        !bytesMatch(base + OFF_RENDER_CALL, renderCall, sizeof renderCall) ||
        !bytesMatch(base + OFF_FALLBACK_CALL, fallbackRenderCall, sizeof fallbackRenderCall)) return;
    void (*hookFunction)(void *, void *, void **) = (void (*)(void *, void *, void **))dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!hookFunction) return;
    vcBase = base;
    hookFunction((void *)(base + OFF_TRANSFORM), (void *)transformHook, (void **)&origTransform);
    hookFunction((void *)(base + OFF_RENDER), (void *)renderHook, (void **)&origRender);
}

__attribute__((constructor)) static void init(void) {
    _dyld_register_func_for_add_image(imageAdded);
}
