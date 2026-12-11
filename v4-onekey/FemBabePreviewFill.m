// SOURCE CANDIDATE ONLY: requires an Apple arm64/arm64e link and device testing.
// A separate preview hook; existing CamFix/shutter source is not modified.
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>
#include <mach-o/dyld.h>
#include <dlfcn.h>
#include <ptrauth.h>
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
#include <stdatomic.h>
#include "preview_fill_geometry.h"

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
    if (!p.apply) return out;
    // CIImage builds a lazy graph: no CVPixelBuffer allocation, readback,
    // decode, compression, or extra render occurs here.
    CIImage *filled = [out imageByApplyingTransform:
                      CGAffineTransformMake(p.scale,0,0,p.scale,p.tx,p.ty)];
    if (!filled) return out;
    CGRect target = CGRectMake(0,0,dw,dh);
    CGRect ext = filled.extent;
    const double eps = 0.01;
    if (!isfinite(ext.origin.x) || !isfinite(ext.origin.y) ||
        !isfinite(ext.size.width) || !isfinite(ext.size.height) ||
        CGRectGetMinX(ext) > eps || CGRectGetMinY(ext) > eps ||
        CGRectGetMaxX(ext) < dw-eps || CGRectGetMaxY(ext) < dh-eps)
        return out;
    CIImage *cropped = [filled imageByCroppingToRect:target];
    if (!cropped) return out;
    if (covers) *covers = true;
    return cropped;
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
}

// ---- GPU compositing for VCCamGraph (4.0.96 test) ----
// VCCamGraph creates its two Core Image contexts (live preview compositor and render step) with
// kCIContextUseSoftwareRenderer = YES, so every injected frame is composited on the CPU. In Photo mode the camera's
// buffer is 12 MP (4032x3024) and the CPU only manages ~20 of the 30 frames a second; Video mode (~2 MP) keeps up.
// Here only contexts created by VCCamGraph get that one option turned off. Every other option is kept exactly
// (null working/output colour spaces = no colour conversion, no cached intermediates), so the pixel math is the same.
static IMP originalContextWithOptions;
static id contextWithOptionsHook(id self, SEL _cmd, NSDictionary *options) {
    Dl_info caller;
    void *ret = ptrauth_strip(__builtin_return_address(0), ptrauth_key_return_address);
    if ([options isKindOfClass:NSDictionary.class] && [options[kCIContextUseSoftwareRenderer] boolValue] &&
        dladdr(ret, &caller) && caller.dli_fname && strstr(caller.dli_fname, "/VCCamGraph.dylib")) {
        NSMutableDictionary *gpu = [options mutableCopy];
        gpu[kCIContextUseSoftwareRenderer] = @NO;
        options = gpu;
    }
    return ((id (*)(id, SEL, NSDictionary *))originalContextWithOptions)(self, _cmd, options);
}
static void installGPUContexts(void) {
    Method m = class_getClassMethod(CIContext.class, @selector(contextWithOptions:));
    if (!m) return;
    originalContextWithOptions = method_setImplementation(m, (IMP)contextWithOptionsHook);
}

__attribute__((constructor)) static void start(void) {
    installGPUContexts();
    _dyld_register_func_for_add_image(imageAdded);
}
