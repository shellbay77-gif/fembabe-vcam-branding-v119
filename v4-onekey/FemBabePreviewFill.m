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

// Still-photo pre-zoom (see FemBabeUI.h stillRenderHook): while SpringBoard publishes a fresh FB_PREZOOM_NOTIFY
// stamp, the frames it sends are already zoomed/panned from the full-resolution photo, so the camera daemon's own
// transform must not zoom them again. VCCamGraph copies the panel transform into a record once per frame (+0x00
// zoom, +0x08 rotation, +0x10 pan x, +0x18 pan y, then the colour filters); for those frames zoom reads 1 and pan
// 0. Rotation, flip and the colour filters are untouched (SpringBoard only pre-zooms with no rotation/flip).
#if __arm64e__
#define TRANSFORM_LOADER 0xd6b4
static const unsigned char transformLoaderStart[16] = {
 0x7f,0x23,0x03,0xd5,0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91};
#else
#define TRANSFORM_LOADER 0xd5cc
static const unsigned char transformLoaderStart[16] = {
 0xf4,0x4f,0xbe,0xa9,0xfd,0x7b,0x01,0xa9,0xfd,0x43,0x00,0x91,0xf3,0x03,0x00,0xaa};
#endif
static void (*originalTransformLoader)(uint8_t *);
static BOOL prezoomFresh(void) {
    static int token = -1;
    if (token < 0 && notify_register_check(FB_PREZOOM_NOTIFY, &token) != NOTIFY_STATUS_OK) { token = -1; return NO; }
    uint64_t stamp = 0;
    if (notify_get_state(token, &stamp) != NOTIFY_STATUS_OK || !stamp) return NO;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 100000000ull;
    return now >= stamp && now - stamp <= FB_PREZOOM_MAX_AGE;
}
static void transformLoader(uint8_t *record) {
    originalTransformLoader(record);
    if (!record || !prezoomFresh()) return;
    *(double *)(record + 0x00) = 1.0;
    *(double *)(record + 0x10) = 0.0;
    *(double *)(record + 0x18) = 0.0;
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
    if (!memcmp((void *)(base+TRANSFORM_LOADER),transformLoaderStart,sizeof transformLoaderStart))
        hook((void *)(base+TRANSFORM_LOADER),(void *)transformLoader,(void **)&originalTransformLoader);
}

__attribute__((constructor)) static void start(void) {
    _dyld_register_func_for_add_image(imageAdded);
}
