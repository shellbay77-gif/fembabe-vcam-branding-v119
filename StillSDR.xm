#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef void (*FemBabeHookMessageFunction)(Class, SEL, IMP, IMP *);

typedef int (*EncodePhotoIMP)(id, SEL, int, CVPixelBufferRef, CMVideoDimensions,
                              uint32_t, id, id, id, id, CGRect, BOOL, id *, id *, int64_t *);
typedef void (*AuxImagesIMP)(id, SEL, int, CMSampleBufferRef, id, id, uint32_t, int64_t);
typedef BOOL (*GainMapIMP)(id, SEL, int, CMSampleBufferRef, CMVideoDimensions, double, int64_t);
typedef BOOL (*GainMapMetadataIMP)(id, SEL, int, CMSampleBufferRef, int64_t);
typedef void (*NewAuxMediaIMP)(id, SEL, id, CMSampleBufferRef, id, id, uint32_t);
typedef void (*SetYUVSampleBufferIMP)(id, SEL, CMSampleBufferRef);
typedef int (*IntegerSettingGetterIMP)(id, SEL);
typedef BOOL (*BooleanSettingGetterIMP)(id, SEL);

static EncodePhotoIMP originalEncodePhoto;
static AuxImagesIMP originalAuxImages;
static GainMapIMP originalGainMap;
static GainMapMetadataIMP originalGainMapMetadata;
static NewAuxMediaIMP originalNewAuxMedia;
static SetYUVSampleBufferIMP originalSetYUVSampleBuffer;
static IntegerSettingGetterIMP originalHDRMode;
static IntegerSettingGetterIMP originalFusionMode;
static BooleanSettingGetterIMP originalDeferredProcessingEnabled;
static BooleanSettingGetterIMP originalNoiseReductionEnabled;
static BooleanSettingGetterIMP originalRedEyeReductionEnabled;
static CVPixelBufferRef latestVirtualFrame;
static NSObject *frameLock;

static BOOL FemBabeVirtualLiveEnabled(void) {
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    SEL singletonSelector = NSSelectorFromString(@"sharedInstance");
    SEL liveSelector = NSSelectorFromString(@"getLive");
    if (![engineClass respondsToSelector:singletonSelector]) return NO;
    id engine = ((id (*)(id, SEL))objc_msgSend)(engineClass, singletonSelector);
    if (![engine respondsToSelector:liveSelector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(engine, liveSelector);
}

static int FemBabeHDRMode(id self, SEL command) {
    return FemBabeVirtualLiveEnabled() ? 0 : originalHDRMode(self, command);
}

static int FemBabeFusionMode(id self, SEL command) {
    return FemBabeVirtualLiveEnabled() ? 0 : originalFusionMode(self, command);
}

static BOOL FemBabeDeferredProcessingEnabled(id self, SEL command) {
    return FemBabeVirtualLiveEnabled() ? NO : originalDeferredProcessingEnabled(self, command);
}

static BOOL FemBabeNoiseReductionEnabled(id self, SEL command) {
    return FemBabeVirtualLiveEnabled() ? NO : originalNoiseReductionEnabled(self, command);
}

static BOOL FemBabeRedEyeReductionEnabled(id self, SEL command) {
    return FemBabeVirtualLiveEnabled() ? NO : originalRedEyeReductionEnabled(self, command);
}

static void FemBabeCacheVirtualFrame(CVPixelBufferRef frame) {
    if (!frame) return;
    CVPixelBufferRetain(frame);
    CVPixelBufferRef previous;
    @synchronized(frameLock) {
        previous = latestVirtualFrame;
        latestVirtualFrame = frame;
    }
    if (previous) CVPixelBufferRelease(previous);
}

static CVPixelBufferRef FemBabeCopyVirtualFrame(void) {
    @synchronized(frameLock) {
        if (latestVirtualFrame) CVPixelBufferRetain(latestVirtualFrame);
        return latestVirtualFrame;
    }
}

static void FemBabeSetYUVSampleBuffer(id self, SEL command, CMSampleBufferRef sampleBuffer) {
    originalSetYUVSampleBuffer(self, command, sampleBuffer);
    if (!sampleBuffer || !FemBabeVirtualLiveEnabled()) return;
    CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (frame) FemBabeCacheVirtualFrame(frame);
}

static CVPixelBufferRef FemBabeCreateSDRBuffer(CVPixelBufferRef source, size_t width, size_t height) {
    if (!source) return NULL;
    NSDictionary *attributes = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
    };

    CVPixelBufferRef destination = NULL;
    CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                          kCVPixelFormatType_32BGRA,
                                          (__bridge CFDictionaryRef)attributes,
                                          &destination);
    if (status != kCVReturnSuccess || !destination) return NULL;

    static CIContext *context;
    static CGColorSpaceRef colorSpace;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        context = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace: [NSNull null]}];
        colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    });

    CIImage *image = [CIImage imageWithCVPixelBuffer:source];
    CGRect extent = image.extent;
    CGFloat scale = MAX(width / CGRectGetWidth(extent), height / CGRectGetHeight(extent));
    CIImage *scaled = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect scaledExtent = scaled.extent;
    CGRect crop = CGRectMake(CGRectGetMidX(scaledExtent) - width / 2.0,
                             CGRectGetMidY(scaledExtent) - height / 2.0,
                             width, height);
    CIImage *cropped = [[scaled imageByCroppingToRect:crop]
        imageByApplyingTransform:CGAffineTransformMakeTranslation(-crop.origin.x, -crop.origin.y)];
    [context render:cropped
    toCVPixelBuffer:destination
             bounds:CGRectMake(0, 0, width, height)
         colorSpace:colorSpace];

    CVBufferSetAttachment(destination, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(destination, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_sRGB,
                          kCVAttachmentMode_ShouldPropagate);
    return destination;
}

static void FemBabeDisablePhotoProcessing(id settings) {
    if (!settings) return;
    SEL intSelectors[] = {
        NSSelectorFromString(@"setHDRMode:"),
        NSSelectorFromString(@"setBravoImageFusionMode:"),
    };
    for (NSUInteger index = 0; index < sizeof(intSelectors) / sizeof(intSelectors[0]); index++) {
        SEL selector = intSelectors[index];
        if ([settings respondsToSelector:selector]) {
            ((void (*)(id, SEL, int))objc_msgSend)(settings, selector, 0);
        }
    }

    SEL boolSelectors[] = {
        NSSelectorFromString(@"setAutoDeferredProcessingEnabled:"),
        NSSelectorFromString(@"setAutoRedEyeReductionEnabled:"),
        NSSelectorFromString(@"setNoiseReductionEnabled:"),
        NSSelectorFromString(@"setBurstQualityCaptureEnabled:"),
    };
    for (NSUInteger index = 0; index < sizeof(boolSelectors) / sizeof(boolSelectors[0]); index++) {
        SEL selector = boolSelectors[index];
        if ([settings respondsToSelector:selector]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, selector, NO);
        }
    }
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

    CVPixelBufferRef virtualFrame = FemBabeCopyVirtualFrame();
    CVPixelBufferRef sourceBuffer = virtualFrame ?: pixelBuffer;
    size_t targetWidth = CVPixelBufferGetWidth(pixelBuffer);
    size_t targetHeight = CVPixelBufferGetHeight(pixelBuffer);
    CVPixelBufferRef sdrBuffer = FemBabeCreateSDRBuffer(sourceBuffer, targetWidth, targetHeight);
    if (virtualFrame) CVPixelBufferRelease(virtualFrame);
    CVPixelBufferRef encodedBuffer = sdrBuffer ?: pixelBuffer;
    FemBabeDisablePhotoProcessing(requestedSettings);
    CMVideoDimensions encodedDimensions = {
        (int32_t)CVPixelBufferGetWidth(encodedBuffer),
        (int32_t)CVPixelBufferGetHeight(encodedBuffer),
    };
    int result = originalEncodePhoto(self, command, scheme, encodedBuffer,
                                     encodedDimensions, 0, metadata, thumbnailOptions,
                                     requestedSettings, resolvedSettings, cropRect,
                                     usePixelsOutsideCrop, containerOptionsOut,
                                     encodingOptionsOut, mainImageHandleInOut);
    if (sdrBuffer) CVPixelBufferRelease(sdrBuffer);
    return result;
}

static void FemBabeAuxImages(id self, SEL command, int scheme,
                             CMSampleBufferRef sampleBuffer, id metadata,
                             id settings, uint32_t processingFlags, int64_t parentHandle) {
    originalAuxImages(self, command, scheme, sampleBuffer, metadata, settings,
                      FemBabeVirtualLiveEnabled() ? 0 : processingFlags, parentHandle);
}

static BOOL FemBabeGainMap(id self, SEL command, int scheme,
                           CMSampleBufferRef sampleBuffer, CMVideoDimensions dimensions,
                           double aspectRatio, int64_t parentHandle) {
    if (FemBabeVirtualLiveEnabled()) return NO;
    return originalGainMap(self, command, scheme, sampleBuffer, dimensions,
                           aspectRatio, parentHandle);
}

static BOOL FemBabeGainMapMetadata(id self, SEL command, int scheme,
                                   CMSampleBufferRef sampleBuffer, int64_t parentHandle) {
    if (FemBabeVirtualLiveEnabled()) return NO;
    return originalGainMapMetadata(self, command, scheme, sampleBuffer, parentHandle);
}

static void FemBabeNewAuxMedia(id self, SEL command, id input,
                               CMSampleBufferRef sampleBuffer, id mediaKey,
                               id metadata, uint32_t processingFlags) {
    if (FemBabeVirtualLiveEnabled()) return;
    originalNewAuxMedia(self, command, input, sampleBuffer, mediaKey, metadata, processingFlags);
}

static BOOL FemBabeInstallStillSDRHooks(void) {
    static BOOL installed;
    if (installed) return YES;
    FemBabeHookMessageFunction hookMessage = (FemBabeHookMessageFunction)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
    if (!hookMessage) return NO;
    Class controllerClass = NSClassFromString(@"BWPhotoEncoderController");
    Class engineClass = NSClassFromString(@"ifdsflwoWdasdYfsdfJd");
    Class settingsClass = NSClassFromString(@"FigCaptureStillImageSettings");
    if (!controllerClass || !engineClass || !settingsClass) return NO;

    SEL encodeSelector = NSSelectorFromString(@"_encodePhotoForEncodingScheme:pixelBuffer:imageDimensions:processingFlags:metadata:thumbnailOptions:requestedStillImageCaptureSettings:resolvedStillImageCaptureSettings:cropRect:usePixelsOutsideCrop:usedContainerOptionsOut:usedEncodingOptionsOut:mainImageHandleInOut:");
    SEL auxSelector = NSSelectorFromString(@"_addOrPrewarmAuxImagesIfNeededForEncodingScheme:sampleBuffer:metadata:stillImageSettings:processingFlags:parentImageHandle:");
    SEL gainMapSelector = NSSelectorFromString(@"_addGainMapForEncodingScheme:sampleBuffer:outputDimensions:primaryOutputAspectRatio:parentImageHandle:");
    SEL gainMapMetadataSelector = NSSelectorFromString(@"_addGainMapMetadataForEncodingScheme:sampleBuffer:parentImageHandle:");
    SEL newAuxSelector = NSSelectorFromString(@"inputReceivedNewAuxMedia:auxSbuf:attachedMediaKey:primaryImageMetadata:processingFlags:");
    SEL setYUVSelector = NSSelectorFromString(@"setYUVSampleBuffer:");
    SEL hdrModeSelector = NSSelectorFromString(@"HDRMode");
    SEL fusionModeSelector = NSSelectorFromString(@"bravoImageFusionMode");
    SEL deferredSelector = NSSelectorFromString(@"autoDeferredProcessingEnabled");
    SEL noiseSelector = NSSelectorFromString(@"noiseReductionEnabled");
    SEL redEyeSelector = NSSelectorFromString(@"autoRedEyeReductionEnabled");

    if (!class_getInstanceMethod(controllerClass, encodeSelector) ||
        !class_getInstanceMethod(engineClass, setYUVSelector)) return NO;
    hookMessage(engineClass, setYUVSelector, (IMP)FemBabeSetYUVSampleBuffer,
                (IMP *)&originalSetYUVSampleBuffer);
    if (class_getInstanceMethod(settingsClass, hdrModeSelector))
        hookMessage(settingsClass, hdrModeSelector, (IMP)FemBabeHDRMode, (IMP *)&originalHDRMode);
    if (class_getInstanceMethod(settingsClass, fusionModeSelector))
        hookMessage(settingsClass, fusionModeSelector, (IMP)FemBabeFusionMode, (IMP *)&originalFusionMode);
    if (class_getInstanceMethod(settingsClass, deferredSelector))
        hookMessage(settingsClass, deferredSelector, (IMP)FemBabeDeferredProcessingEnabled,
                    (IMP *)&originalDeferredProcessingEnabled);
    if (class_getInstanceMethod(settingsClass, noiseSelector))
        hookMessage(settingsClass, noiseSelector, (IMP)FemBabeNoiseReductionEnabled,
                    (IMP *)&originalNoiseReductionEnabled);
    if (class_getInstanceMethod(settingsClass, redEyeSelector))
        hookMessage(settingsClass, redEyeSelector, (IMP)FemBabeRedEyeReductionEnabled,
                    (IMP *)&originalRedEyeReductionEnabled);
    hookMessage(controllerClass, encodeSelector, (IMP)FemBabeEncodePhoto, (IMP *)&originalEncodePhoto);
    if (class_getInstanceMethod(controllerClass, auxSelector))
        hookMessage(controllerClass, auxSelector, (IMP)FemBabeAuxImages, (IMP *)&originalAuxImages);
    if (class_getInstanceMethod(controllerClass, gainMapSelector))
        hookMessage(controllerClass, gainMapSelector, (IMP)FemBabeGainMap, (IMP *)&originalGainMap);
    if (class_getInstanceMethod(controllerClass, gainMapMetadataSelector))
        hookMessage(controllerClass, gainMapMetadataSelector, (IMP)FemBabeGainMapMetadata, (IMP *)&originalGainMapMetadata);
    if (class_getInstanceMethod(controllerClass, newAuxSelector))
        hookMessage(controllerClass, newAuxSelector, (IMP)FemBabeNewAuxMedia, (IMP *)&originalNewAuxMedia);
    installed = originalEncodePhoto != NULL && originalSetYUVSampleBuffer != NULL;
    return installed;
}

static void FemBabeInstallStillSDRHooksWhenReady(NSUInteger attempt) {
    if (FemBabeInstallStillSDRHooks() || attempt >= 40) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        FemBabeInstallStillSDRHooksWhenReady(attempt + 1);
    });
}

__attribute__((constructor)) static void initializeStillSDR(void) {
    @autoreleasepool {
        frameLock = [NSObject new];
        FemBabeInstallStillSDRHooksWhenReady(0);
    }
}
