ARCHS = arm64 arm64e
TARGET := iphone:clang:16.5:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = OledKeyboardPrefs
OledKeyboardPrefs_FILES = OKBRootListController.m
OledKeyboardPrefs_FRAMEWORKS = UIKit
OledKeyboardPrefs_PRIVATE_FRAMEWORKS = Preferences
OledKeyboardPrefs_INSTALL_PATH = /Library/PreferenceBundles
OledKeyboardPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
