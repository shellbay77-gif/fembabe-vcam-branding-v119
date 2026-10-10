# FemBabe branding companion for the existing VCam package.

ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = fembabe_branding fembabe_live_sync fembabe_still_sdr fembabe_deferred_off fembabe_metadata_clean fembabe_yuv_still
fembabe_branding_FILES = Tweak.xm SessionClock.mm SessionClockProtocol.mm
fembabe_branding_FRAMEWORKS = UIKit Foundation Security
fembabe_branding_CFLAGS = -fobjc-arc -O2
fembabe_branding_LDFLAGS = -fobjc-arc

fembabe_live_sync_FILES = LiveSync.xm
fembabe_live_sync_FRAMEWORKS = Foundation
fembabe_live_sync_CFLAGS = -fobjc-arc -O2
fembabe_live_sync_LDFLAGS = -fobjc-arc

fembabe_still_sdr_FILES = StillSDR.xm
fembabe_still_sdr_FRAMEWORKS = Foundation CoreGraphics CoreImage CoreMedia CoreVideo
fembabe_still_sdr_CFLAGS = -fobjc-arc -O2
fembabe_still_sdr_LDFLAGS = -fobjc-arc

fembabe_deferred_off_FILES = DeferredOff.xm
fembabe_deferred_off_FRAMEWORKS = Foundation
fembabe_deferred_off_CFLAGS = -fobjc-arc -O2
fembabe_deferred_off_LDFLAGS = -fobjc-arc

fembabe_metadata_clean_FILES = MetadataClean.xm
fembabe_metadata_clean_FRAMEWORKS = Foundation CoreGraphics CoreMedia CoreVideo
fembabe_metadata_clean_CFLAGS = -fobjc-arc -O2
fembabe_metadata_clean_LDFLAGS = -fobjc-arc

fembabe_yuv_still_FILES = YUVStill.xm
fembabe_yuv_still_FRAMEWORKS = Foundation CoreMedia CoreVideo VideoToolbox
fembabe_yuv_still_CFLAGS = -fobjc-arc -O2
fembabe_yuv_still_LDFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
