// SOURCE CANDIDATE ONLY: requires an Apple arm64/arm64e link and device testing.
// A separate preview hook; existing CamFix/shutter source is not modified.
#import <CoreImage/CoreImage.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <ptrauth.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <stdatomic.h>
#include "preview_fill_geometry.h"
#include "fb_view_rect.h"
#include <notify.h>
#include <time.h>

// ABI reconstructed from the two verified preview call sites, NOT the shutter
// composer. Integer arguments x0..x7, the coverage pointer on stack, zoom in d0.
typedef CIImage *(*PreviewFn)(CIImage *, uint64_t, uint64_t, uint64_t,
                             uint64_t, uint64_t, uint64_t, const void *,
                             bool *, double);
static PreviewFn originalPreview;
static uintptr_t engineBase;
static atomic_flag installing = ATOMIC_FLAG_INIT;

#if __arm64e__
#define PREVIEW_FN 0x10740
#define PREVIEW_CALL 0x10280
static const unsigned char previewStart[24] = {
 0x7f,0x23,0x03,0xd5,0xff,0x43,0x07,0xd1,0xef,0x3b,0x14,0x6d,
 0xed,0x33,0x15,0x6d,0xeb,0x2b,0x16,0x6d,0xe9,0x23,0x17,0x6d};
static const unsigned char previewCall[4] = {0x30,0x01,0x00,0x94};
#else
#define PREVIEW_FN 0x10600
#define PREVIEW_CALL 0x10144
static const unsigned char previewStart[24] = {
 0xff,0x43,0x07,0xd1,0xef,0x3b,0x14,0x6d,0xed,0x33,0x15,0x6d,
 0xeb,0x2b,0x16,0x6d,0xe9,0x23,0x17,0x6d,0xfc,0x6f,0x18,0xa9};
static const unsigned char previewCall[4] = {0x2f,0x01,0x00,0x94};
#endif

// Publish which part of the source the live preview shows (fractions, see fb_view_rect.h) so the shutter in
// SpringBoard can cut a zoomed/panned photo from the full-resolution original with the same framing.
// Only written when it changes (zoom/pan steps), never per frame.
static void publishView(CGRect drawn, uint64_t dw, uint64_t dh, uint64_t mirror, uint64_t settings) {
    static int token = -1, stampToken = -1; static uint64_t last, lastStamp;
    // Live preview frames only. At the shutter the same call draws one photo frame into a sideways 1920x1440
    // destination with settings=1 (measured live 2026-12-12: preview 828x1792 settings=0, shutter 1920x1440
    // settings=1); its region is rotated, and publishing it made the photo wider and shifted.
    if (settings != 0) return;
    FBViewRect r;
    if (!fb_view_visible(drawn.origin.x, drawn.origin.y, drawn.size.width, drawn.size.height,
                         (double)dw, (double)dh, (int)(mirror & 1), &r)) return;
    uint64_t v = fb_view_pack(r);
    if (token < 0 && notify_register_check(FB_VIEW_NOTIFY, &token) != NOTIFY_STATUS_OK) { token = -1; return; }
    if (v != last && notify_set_state(token, v) == NOTIFY_STATUS_OK) last = v;
    static int dstToken = -1; static uint64_t lastDst;
    uint64_t dst = ((dw & 0xffffffffull) << 32) | (dh & 0xffffffffull);
    if (dst != lastDst && (dstToken >= 0 || notify_register_check(FB_DST_NOTIFY, &dstToken) == NOTIFY_STATUS_OK) &&
        notify_set_state(dstToken, dst) == NOTIFY_STATUS_OK) lastDst = dst;
    // Freshness stamp, about once a second (not per frame): the shutter ignores a region older than 2 s.
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 100000000ull;
    if (now - lastStamp < 10) return;
    if (stampToken < 0 && notify_register_check(FB_VIEW_STAMP_NOTIFY, &stampToken) != NOTIFY_STATUS_OK) { stampToken = -1; return; }
    if (notify_set_state(stampToken, now) == NOTIFY_STATUS_OK) lastStamp = now;
}

static CIImage *previewFill(CIImage *image, uint64_t sw, uint64_t sh,
                           uint64_t dw, uint64_t dh, uint64_t mirror,
                           uint64_t settings, const void *snapshot,
                           bool *covers, double zoom) {
    uintptr_t caller = (uintptr_t)ptrauth_strip(__builtin_return_address(0),
                                               ptrauth_key_return_address);
    CIImage *out = originalPreview(image,sw,sh,dw,dh,mirror,settings,
                                   snapshot,covers,zoom);
    // The alternate preview helper caller is intentionally outside this test.
    // The shutter calls a different function and cannot enter this hook.
    if (caller != engineBase + PREVIEW_CALL + 4 || !out)
        return out;
    CGRect e = out.extent;
    FBPreviewFill p = fb_preview_fill(e.origin.x,e.origin.y,
                                     e.size.width,e.size.height,dw,dh);
    if (!p.apply) { publishView(e,dw,dh,mirror,settings); return out; }
    // CIImage builds a lazy graph: no CVPixelBuffer allocation, readback,
    // decode, compression, or extra render occurs here.
    CIImage *filled = [out imageByApplyingTransform:
                      CGAffineTransformMake(p.scale,0,0,p.scale,p.tx,p.ty)];
    if (!filled) return out;
    CGRect target = CGRectMake(0,0,dw,dh);
    CGRect ext = filled.extent;
    const double eps = 0.01;
    if (!isfinite(ext.origin.x) || !isfinite(ext.origin.y) ||
        !isfinite(ext.size.width) || !isfinite(ext.size.height))
        return out;
    CIImage *cropped = [filled imageByCroppingToRect:target];
    if (!cropped) return out;
    publishView(ext,dw,dh,mirror,settings);
    // Zoomed out past the edges: the picture no longer covers the frame, so leave the engine's coverage
    // answer as it was (it draws its normal background around the picture, like any camera zoomed out).
    if (covers && CGRectGetMinX(ext) <= eps && CGRectGetMinY(ext) <= eps &&
        CGRectGetMaxX(ext) >= dw-eps && CGRectGetMaxY(ext) >= dh-eps)
        *covers = true;
    return cropped;
}

// Crop-first gallery preview, camera side. SpringBoard pre-zooms still frames (zoom/pan inside the pixels) and writes
// that frame's header with identity zoom/pan plus bit 63 as a marker (packed form, see FemBabeUI.h). VCCamGraph
// applies each frame's header (slot reader -> packed setter 0xccac / float setter 0xcb68), but tap notifications also
// set zoom/pan directly (0x10c50) - on a pre-zoomed frame that would zoom it twice until the next frame's header.
// So: the packed setter records whether the frame on screen is pre-zoomed (marker) and strips the marker; the float
// setter (never used for marked frames) clears it; while it is set, tap notifications keep their rotation/flip but
// get identity zoom/pan. Ordinary frames (no marker) restore normal behaviour immediately.
#if __arm64e__
#define VCC_PACKED_SETTER 0xccac
#define VCC_FLOAT_SETTER 0xcb68
#define VCC_NOTIFY_SETTER 0x10c50
static const unsigned char packedSetterStart[16] = {0x40,0x08,0x00,0xb4,0x7f,0x23,0x03,0xd5,0xeb,0x2b,0xbb,0x6d,0xe9,0x23,0x01,0x6d};
static const unsigned char floatSetterStart[16] = {0x7f,0x23,0x03,0xd5,0xeb,0x2b,0xbb,0x6d,0xe9,0x23,0x01,0x6d,0xf6,0x57,0x02,0xa9};
static const unsigned char notifySetterStart[16] = {0x7f,0x23,0x03,0xd5,0xeb,0x2b,0xba,0x6d,0xe9,0x23,0x01,0x6d,0xf8,0x5f,0x02,0xa9};
#else
#define VCC_PACKED_SETTER 0xcc60
#define VCC_FLOAT_SETTER 0xcb30
#define VCC_NOTIFY_SETTER 0x10ae8
static const unsigned char packedSetterStart[16] = {0xa0,0x07,0x00,0xb4,0xeb,0x2b,0xbb,0x6d,0xe9,0x23,0x01,0x6d,0xf6,0x57,0x02,0xa9};
static const unsigned char floatSetterStart[16] = {0xeb,0x2b,0xbb,0x6d,0xe9,0x23,0x01,0x6d,0xf6,0x57,0x02,0xa9,0xf4,0x4f,0x03,0xa9};
static const unsigned char notifySetterStart[16] = {0xeb,0x2b,0xba,0x6d,0xe9,0x23,0x01,0x6d,0xf8,0x5f,0x02,0xa9,0xf6,0x57,0x03,0xa9};
#endif
#define FB_PREZOOM_MARK (1ull << 63)
#define FB_IDENTITY_ZOOM_PAN (200ull | (10000ull << 16) | (10000ull << 32))
static _Atomic int prezoomOnScreen;
static _Atomic uint64_t prezoomZoomPan;   // zoom/pan bits of the marked header on screen (identity, or the fill zoom)
static uint64_t (*originalPackedSetter)(uint64_t);
static uint64_t (*originalFloatSetter)(int, int, float, float, float);
static uint64_t (*originalNotifySetter)(uint64_t);
static uint64_t packedSetter(uint64_t packed) {
    if (packed & FB_PREZOOM_MARK) atomic_store(&prezoomZoomPan, packed & 0xFFFFFFFFFFFFull);
    atomic_store(&prezoomOnScreen, (packed & FB_PREZOOM_MARK) ? 1 : 0);
    return originalPackedSetter(packed & ~FB_PREZOOM_MARK);
}
static uint64_t floatSetter(int rotation, int flip, float zoom, float panX, float panY) {
    atomic_store(&prezoomOnScreen, 0);
    return originalFloatSetter(rotation, flip, zoom, panX, panY);
}
static uint64_t notifySetter(uint64_t packed) {
    if (packed && atomic_load(&prezoomOnScreen))
        packed = (packed & ~0xFFFFFFFFFFFFull) | (atomic_load(&prezoomZoomPan) ?: FB_IDENTITY_ZOOM_PAN);   // keep rotation/flip
    return originalNotifySetter(packed & ~FB_PREZOOM_MARK);
}
static void installPrezoomCameraSide(uintptr_t base, void (*hook)(void *, void *, void **)) {
    if (memcmp((void *)(base + VCC_PACKED_SETTER), packedSetterStart, 16) ||
        memcmp((void *)(base + VCC_FLOAT_SETTER), floatSetterStart, 16) ||
        memcmp((void *)(base + VCC_NOTIFY_SETTER), notifySetterStart, 16)) return;   // all three or none
    hook((void *)(base + VCC_FLOAT_SETTER), (void *)floatSetter, (void **)&originalFloatSetter);
    hook((void *)(base + VCC_NOTIFY_SETTER), (void *)notifySetter, (void **)&originalNotifySetter);
    hook((void *)(base + VCC_PACKED_SETTER), (void *)packedSetter, (void **)&originalPackedSetter);
}

static void imageAdded(const struct mach_header *header, intptr_t slide) {
    (void)slide;
    Dl_info info;
    if (!dladdr(header,&info) || !info.dli_fname ||
        !strstr(info.dli_fname,"/VCCamGraph.dylib")) return;
    uintptr_t base = (uintptr_t)header;
    if (memcmp((void *)(base+PREVIEW_FN),previewStart,sizeof previewStart) ||
        memcmp((void *)(base+PREVIEW_CALL),previewCall,sizeof previewCall))
        return;
    void (*hook)(void *,void *,void **) = dlsym(RTLD_DEFAULT,"MSHookFunction");
    if (!hook || atomic_flag_test_and_set_explicit(&installing,memory_order_acquire))
        return;
    engineBase = base;
    hook((void *)(base+PREVIEW_FN),(void *)previewFill,(void **)&originalPreview);
    installPrezoomCameraSide(base, hook);
}

__attribute__((constructor)) static void start(void) {
    _dyld_register_func_for_add_image(imageAdded);
}
