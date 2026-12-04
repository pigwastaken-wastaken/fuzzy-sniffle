TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = Instagram

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = IGDump
IGDump_FILES = IGDump.m
IGDump_FRAMEWORKS = Foundation UIKit
IGDump_CFLAGS = -fobjc-arc
IGDump_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
