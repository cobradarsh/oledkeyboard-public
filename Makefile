# OledKeyboard - OLED black iOS keyboard with colored key labels.
# Built on macOS with Xcode's clang (see .github/workflows/build.yml): the arm64e slice
# must carry the *versioned* ptrauth ABI (cpusubtype 0x80000002) or dyld refuses it in
# arm64e processes (SpringBoard, Messages, Settings...). The keyboard also runs inside
# App Store apps, which are arm64, so the dylib is fat: arm64 + arm64e.
THEOS_PACKAGE_SCHEME ?= roothide
ARCHS = arm64 arm64e
TARGET := iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = OledKeyboard
OledKeyboard_FILES = Tweak/OKBTweak.m
OledKeyboard_CFLAGS = -fobjc-arc
OledKeyboard_FRAMEWORKS = UIKit CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
