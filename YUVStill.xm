#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef void (*FemBabeHookMessageFunction)(Class, SEL, IMP, IMP *);
typedef void (*SetYUVSampleBufferIMP)(id, SEL, CMSampleBufferRef);
typedef int (*EncodePhotoIMP)(id, SEL, int, CVPixelBufferRef, CMVideoDimensions,
                              uint32_t, id, id, id, id, CGRect, BOOL, id *, id *, int64_t *);

static SetYUVSampleBufferIMP originalSetYUVSampleBuffer;
static EncodePhotoIMP originalEncodePhoto;
static CVPixelBufferRef latestLiveFrame;
static NSObject *frameLock;
static NSObject *transferLock;
static CFTypeRef transferSession;

static BOOL FemBabeVirtualLiveEnabled(void) {
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"sharedInstance");
    SEL liveSelector = NSSelectorFromString(@"getLive");
    if (![engineClass respondsToSelector:singletonSelector]) return NO;
    id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
    return [engine respondsToSelector:liveSelector]
        && ((BOOL (*)(id, SEL))objc_msgSend)(engine, liveSelector);
}

static void FemBabeCacheLiveFrame(CVPixelBufferRef frame) {
    if (!frame) return;
    CVPixelBufferRetain(frame);
    CVPixelBufferRef previous;
    @synchronized(frameLock) {
        previous = latestLiveFrame;
        latestLiveFrame = frame;
    }
    if (previous) CVPixelBufferRelease(previous);
}

static CVPixelBufferRef FemBabeCopyLiveFrame(void) {
    @synchronized(frameLock) {
        if (latestLiveFrame) CVPixelBufferRetain(latestLiveFrame);
        return latestLiveFrame;
    }
}

static void FemBabeSetYUVSampleBuffer(id self, SEL command, CMSampleBufferRef sampleBuffer) {
    originalSetYUVSampleBuffer(self, command, sampleBuffer);
    if (!sampleBuffer || !FemBabeVirtualLiveEnabled()) return;
    FemBabeCacheLiveFrame(CMSampleBufferGetImageBuffer(sampleBuffer));
}

static CVPixelBufferRef FemBabeCreateStillBuffer(CVPixelBufferRef source, size_t width, size_t height) {
    if (!source) return NULL;
    if (@available(iOS 16.0, *)) {
    OSType format = CVPixelBufferGetPixelFormatType(source);
    NSDictionary *attributes = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
    };
    CVPixelBufferRef destination = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                            (__bridge CFDictionaryRef)attributes, &destination) != kCVReturnSuccess) {
        return NULL;
    }

    OSStatus status;
    @synchronized(transferLock) {
        VTPixelTransferSessionRef session = (VTPixelTransferSessionRef)transferSession;
        if (!transferSession) {
            status = VTPixelTransferSessionCreate(kCFAllocatorDefault, &session);
            if (status == noErr) {
                transferSession = session;
                VTSessionSetProperty(session, kVTPixelTransferPropertyKey_ScalingMode,
                                     kVTScalingMode_CropSourceToCleanAperture);
                VTSessionSetProperty(session, kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                                     kCVImageBufferColorPrimaries_ITU_R_709_2);
                VTSessionSetProperty(session, kVTPixelTransferPropertyKey_DestinationTransferFunction,
                                     kCVImageBufferTransferFunction_ITU_R_709_2);
                VTSessionSetProperty(session, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                     kCVImageBufferYCbCrMatrix_ITU_R_709_2);
            }
        }
        status = session
            ? VTPixelTransferSessionTransferImage(session, source, destination)
            : -1;
    }
    if (status != noErr) {
        CVPixelBufferRelease(destination);
        return NULL;
    }
    CVBufferPropagateAttachments(source, destination);
    CVBufferSetAttachment(destination, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(destination, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(destination, kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    return destination;
    }
    return NULL;
}

static int FemBabeEncodePhoto(id self, SEL command, int scheme,
                              CVPixelBufferRef pixelBuffer, CMVideoDimensions dimensions,
                              uint32_t processingFlags, id metadata, id thumbnailOptions,
                              id requestedSettings, id resolvedSettings, CGRect cropRect,
                              BOOL usePixelsOutsideCrop, id *containerOptionsOut,
                              id *encodingOptionsOut, int64_t *mainImageHandleInOut) {
    if (!FemBabeVirtualLiveEnabled()) {
        return originalEncodePhoto(self, command, scheme, pixelBuffer, dimensions,
                                   processingFlags, metadata, thumbnailOptions,
                                   requestedSettings, resolvedSettings, cropRect,
                                   usePixelsOutsideCrop, containerOptionsOut,
                                   encodingOptionsOut, mainImageHandleInOut);
    }
    CVPixelBufferRef source = FemBabeCopyLiveFrame();
    CVPixelBufferRef still = FemBabeCreateStillBuffer(source,
        CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer));
    if (source) CVPixelBufferRelease(source);
    CVPixelBufferRef encoded = still ?: pixelBuffer;
    CMVideoDimensions encodedDimensions = {
        (int32_t)CVPixelBufferGetWidth(encoded),
        (int32_t)CVPixelBufferGetHeight(encoded),
    };
    int result = originalEncodePhoto(self, command, scheme, encoded, encodedDimensions,
                                     processingFlags, metadata, thumbnailOptions,
                                     requestedSettings, resolvedSettings, cropRect,
                                     usePixelsOutsideCrop, containerOptionsOut,
                                     encodingOptionsOut, mainImageHandleInOut);
    if (still) CVPixelBufferRelease(still);
    return result;
}

static BOOL FemBabeInstallYUVStillHooks(void) {
    static BOOL installed;
    if (installed) return YES;
    FemBabeHookMessageFunction hook = (FemBabeHookMessageFunction)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    Class controllerClass = NSClassFromString(@"BWPhotoEncoderController");
    SEL setYUV = NSSelectorFromString(@"setYUVSampleBuffer:");
    SEL encode = NSSelectorFromString(@"_encodePhotoForEncodingScheme:pixelBuffer:imageDimensions:processingFlags:metadata:thumbnailOptions:requestedStillImageCaptureSettings:resolvedStillImageCaptureSettings:cropRect:usePixelsOutsideCrop:usedContainerOptionsOut:usedEncodingOptionsOut:mainImageHandleInOut:");
    if (!hook || !class_getInstanceMethod(engineClass, setYUV)
              || !class_getInstanceMethod(controllerClass, encode)) return NO;
    hook(engineClass, setYUV, (IMP)FemBabeSetYUVSampleBuffer, (IMP *)&originalSetYUVSampleBuffer);
    hook(controllerClass, encode, (IMP)FemBabeEncodePhoto, (IMP *)&originalEncodePhoto);
    installed = originalSetYUVSampleBuffer && originalEncodePhoto;
    return installed;
}

static void FemBabeInstallYUVStillHooksWhenReady(NSUInteger attempt) {
    if (FemBabeInstallYUVStillHooks() || attempt >= 40) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FemBabeInstallYUVStillHooksWhenReady(attempt + 1);
    });
}

__attribute__((constructor)) static void initializeYUVStill(void) {
    @autoreleasepool {
        frameLock = [NSObject new];
        transferLock = [NSObject new];
        FemBabeInstallYUVStillHooksWhenReady(0);
    }
}
