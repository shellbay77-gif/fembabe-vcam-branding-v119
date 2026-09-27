# FemBabe branding companion for the existing VCam package.

ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = fembabe_branding fembabe_live_sync fembabe_still_sdr
fembabe_branding_FILES = Tweak.xm
fembabe_branding_FRAMEWORKS = UIKit Foundation
fembabe_branding_CFLAGS = -fobjc-arc -O2
fembabe_branding_LDFLAGS = -fobjc-arc

fembabe_live_sync_FILES = LiveSync.xm
fembabe_live_sync_FRAMEWORKS = Foundation
fembabe_live_sync_CFLAGS = -fobjc-arc -O2
fembabe_live_sync_LDFLAGS = -fobjc-arc

fembabe_still_sdr_FILES = StillSDR.xm
fembabe_still_sdr_FRAMEWORKS = Foundation CoreGraphics CoreImage CoreMedia CoreVideo
fembabe_still_sdr_LIBRARIES = substrate
fembabe_still_sdr_CFLAGS = -fobjc-arc -O2
fembabe_still_sdr_LDFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
