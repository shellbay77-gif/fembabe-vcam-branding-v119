#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef void (*FemBabeHookMessageFunction)(Class, SEL, IMP, IMP *);
typedef int (*EncodePhotoIMP)(id, SEL, int, CVPixelBufferRef, CMVideoDimensions,
                              uint32_t, id, id, id, id, CGRect, BOOL, id *, id *, int64_t *);

static EncodePhotoIMP originalEncodePhoto;

static BOOL FemBabeVirtualLiveEnabled(void) {
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"sharedInstance");
    SEL liveSelector = NSSelectorFromString(@"getLive");
    if (![engineClass respondsToSelector:singletonSelector]) return NO;
    id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
    return [engine respondsToSelector:liveSelector]
        && ((BOOL (*)(id, SEL))objc_msgSend)(engine, liveSelector);
}

static int FemBabeEncodePhoto(id self, SEL command, int scheme,
                              CVPixelBufferRef pixelBuffer, CMVideoDimensions dimensions,
                              uint32_t processingFlags, id metadata, id thumbnailOptions,
                              id requestedSettings, id resolvedSettings, CGRect cropRect,
                              BOOL usePixelsOutsideCrop, id *containerOptionsOut,
                              id *encodingOptionsOut, int64_t *mainImageHandleInOut) {
    id encodedMetadata = FemBabeVirtualLiveEnabled() ? @{} : metadata;
    return originalEncodePhoto(self, command, scheme, pixelBuffer, dimensions,
                               processingFlags, encodedMetadata, thumbnailOptions,
                               requestedSettings, resolvedSettings, cropRect,
                               usePixelsOutsideCrop, containerOptionsOut,
                               encodingOptionsOut, mainImageHandleInOut);
}

static BOOL FemBabeInstallMetadataHook(void) {
    static BOOL installed;
    if (installed) return YES;
    FemBabeHookMessageFunction hookMessage = (FemBabeHookMessageFunction)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
    Class controllerClass = NSClassFromString(@"BWPhotoEncoderController");
    SEL selector = NSSelectorFromString(@"_encodePhotoForEncodingScheme:pixelBuffer:imageDimensions:processingFlags:metadata:thumbnailOptions:requestedStillImageCaptureSettings:resolvedStillImageCaptureSettings:cropRect:usePixelsOutsideCrop:usedContainerOptionsOut:usedEncodingOptionsOut:mainImageHandleInOut:");
    if (!hookMessage || !class_getInstanceMethod(controllerClass, selector)) return NO;
    hookMessage(controllerClass, selector, (IMP)FemBabeEncodePhoto, (IMP *)&originalEncodePhoto);
    installed = originalEncodePhoto != NULL;
    return installed;
}

static void FemBabeInstallMetadataHookWhenReady(NSUInteger attempt) {
    if (FemBabeInstallMetadataHook() || attempt >= 40) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FemBabeInstallMetadataHookWhenReady(attempt + 1);
    });
}

__attribute__((constructor)) static void initializeMetadataClean(void) {
    @autoreleasepool {
        FemBabeInstallMetadataHookWhenReady(0);
    }
}
