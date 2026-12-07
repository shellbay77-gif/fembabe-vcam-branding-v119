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
// photo paths (composer +0xa680 and live-frame fallback +0xa970), an unrotated picture of any shape (fill-crop)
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

typedef void *(*TransformFn)(void *, uint64_t, uint64_t, uint64_t, uint64_t, void *, void *, double, double);
typedef uint64_t (*RenderFn)(void *, void *, uint64_t, uint64_t);

static uintptr_t vcBase;
static TransformFn origTransform;
static RenderFn origRender;
static __thread int swapNextRender;

static uintptr_t returnAddress(void *p) { return (uintptr_t)ptrauth_strip(p, ptrauth_key_return_address); }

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
    if (returnAddress(__builtin_return_address(0)) == vcBase + 0xa84c) {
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
    }
    return origTransform(image, x1, x2, width, height, x5, settings, sourceWidth, sourceHeight);
}

static uint64_t renderHook(void *destination, void *image, uint64_t width, uint64_t height) {
    uintptr_t caller = returnAddress(__builtin_return_address(0));
    if (swapNextRender && caller == vcBase + 0xa870) {
        // 90/270: the picture is rotated, so the canvas dims are swapped. Fall through to the same fill-crop
        // below so the rotated picture also fills the photo (no side bars), matching the preview.
        uint64_t t = width; width = height; height = t;
        swapNextRender = 0;
    }
    if ((caller == vcBase + 0xa870 || caller == vcBase + 0xa9bc) && destination && image) {
        size_t dw = CVPixelBufferGetWidth((CVPixelBufferRef)destination), dh = CVPixelBufferGetHeight((CVPixelBufferRef)destination);
        // origRender fits the image's whole extent into the target box, so to fill (not fit) we must actually crop
        // the image's extent to the destination's aspect, centred. Shifting alone left the full square to be fitted,
        // which is where the bars came from. imageByCroppingToRect shrinks the extent so the fit becomes a fill.
        CGRect ext = [(__bridge CIImage *)image extent];
        double cw = ext.size.width, ch = ext.size.height;
        if (dw > 1 && dh > 1 && cw >= 2 && ch >= 2 && !isinf(cw) && !isinf(ch)) {
            double target = (double)dw / dh, source = cw / ch, mismatch = fabs(source - target) / target;
            if (mismatch > 0.02) {
                double w = cw, h = ch;
                if (source > target) w = ch * target; else h = cw / target;
                double ox = ext.origin.x + (cw - w) / 2.0, oy = ext.origin.y + (ch - h) / 2.0;
                // Crop to the destination aspect, then move the crop back to origin (0,0). render is told the crop's
                // real size (w,h) as the source dims, so it scales the crop up to exactly fill the destination.
                CIImage *cropped = [[(__bridge CIImage *)image imageByCroppingToRect:CGRectMake(ox, oy, w, h)]
                                    imageByApplyingTransform:CGAffineTransformMakeTranslation(-ox, -oy)];
                uint64_t rw = (uint64_t)llround(w), rh = (uint64_t)llround(h);
                if (cropped && rw > 1 && rh > 1) return origRender(destination, (__bridge void *)cropped, rw, rh);
            }
        }
    }
    return origRender(destination, image, width, height);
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
    static const uint8_t transformStart[12] = {0x7f, 0x23, 0x03, 0xd5, 0xef, 0x3b, 0xb6, 0x6d, 0xed, 0x33, 0x01, 0x6d};
    static const uint8_t renderStart[12] = {0x7f, 0x23, 0x03, 0xd5, 0xff, 0x43, 0x04, 0xd1, 0xef, 0x3b, 0x07, 0x6d};
    static const uint8_t transformCall[4] = {0x47, 0x10, 0x00, 0x94};
    static const uint8_t renderCall[4] = {0xf0, 0x03, 0x00, 0x94};
    static const uint8_t fallbackRenderCall[4] = {0x9d, 0x03, 0x00, 0x94};
    if (!bytesMatch(base + 0xe964, transformStart, sizeof transformStart) ||
        !bytesMatch(base + 0xb82c, renderStart, sizeof renderStart) ||
        !bytesMatch(base + 0xa848, transformCall, sizeof transformCall) ||
        !bytesMatch(base + 0xa86c, renderCall, sizeof renderCall) ||
        !bytesMatch(base + 0xa9b8, fallbackRenderCall, sizeof fallbackRenderCall)) return;
    void (*hookFunction)(void *, void *, void **) = (void (*)(void *, void *, void **))dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!hookFunction) return;
    vcBase = base;
    hookFunction((void *)(base + 0xe964), (void *)transformHook, (void **)&origTransform);
    hookFunction((void *)(base + 0xb82c), (void *)renderHook, (void **)&origRender);
}

__attribute__((constructor)) static void init(void) {
    _dyld_register_func_for_add_image(imageAdded);
}
