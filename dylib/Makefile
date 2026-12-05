THEOS ?= $(CURDIR)/../theos
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ZolaRK
ZolaRK_FILES = TweakRaw.xm TranslationsData.m ZolaTheme.m ZolaAntiRecall.m ZolaVoice.m ZolaVoicePCMInjector.m ZolaCompatibility.m ZolaMsgEditor.m ZolaAIReply.m ZolaFakeGPS.m ZolaCallRec.m ZolaScreenGuard.m fishhook.c
ZolaRK_CFLAGS = -fobjc-arc
ZolaRK_FRAMEWORKS = Foundation UIKit AVFoundation AudioToolbox CoreAudio UniformTypeIdentifiers Security CoreLocation MapKit
ZolaRK_LIBRARIES = z
ZolaRK_LDFLAGS = -install_name @rpath/ZolaRK.dylib
ZolaRK_USE_SUBSTRATE = 0

include $(THEOS_MAKE_PATH)/tweak.mk
