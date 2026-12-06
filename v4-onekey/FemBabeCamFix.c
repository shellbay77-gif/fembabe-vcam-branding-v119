// FemBabeCamFix: loaded into cameracaptured/applecamerad next to VCCamGraph.
//
// Shutter photo with a rotated gallery source (panel Rotate left/right, 90/270 degrees).
// VCCamGraph's photo composer (VCCamGraph+0xa680, arm64e slice) sizes its working canvas from the served photo's own
// width/height (swapped only for the sensor orientation) and ignores the user rotation. It then calls the
// transform step (+0xe964), which rotates the picture and crops it to that canvas, and renders the canvas into
// the camera's photo buffer (+0xb82c). With a 90/270 rotation the canvas has the wrong shape, so only the middle
// square of the picture survives. Swapping the canvas width/height for those two calls (and only when called
// from the composer) keeps the whole rotated picture, matching the preview.
#include <dlfcn.h>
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

static void *transformHook(void *image, uint64_t x1, uint64_t x2, uint64_t width, uint64_t height, void *x5,
                           void *settings, double sourceWidth, double sourceHeight) {
    if (returnAddress(__builtin_return_address(0)) == vcBase + 0xa84c) {
        swapNextRender = 0;
        if (settings) {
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
    if (swapNextRender && returnAddress(__builtin_return_address(0)) == vcBase + 0xa870) {
        uint64_t t = width; width = height; height = t;
        swapNextRender = 0;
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
    if (!bytesMatch(base + 0xe964, transformStart, sizeof transformStart) ||
        !bytesMatch(base + 0xb82c, renderStart, sizeof renderStart) ||
        !bytesMatch(base + 0xa848, transformCall, sizeof transformCall) ||
        !bytesMatch(base + 0xa86c, renderCall, sizeof renderCall)) return;
    void (*hookFunction)(void *, void *, void **) = (void (*)(void *, void *, void **))dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!hookFunction) return;
    vcBase = base;
    hookFunction((void *)(base + 0xe964), (void *)transformHook, (void **)&origTransform);
    hookFunction((void *)(base + 0xb82c), (void *)renderHook, (void **)&origRender);
}

__attribute__((constructor)) static void init(void) {
    _dyld_register_func_for_add_image(imageAdded);
}
