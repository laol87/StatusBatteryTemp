export THEOS_PACKAGE_SCHEME = rootless
export ARCHS = arm64 arm64e
export TARGET = iphone:clang:latest:16.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = StatusBatteryTemp

StatusBatteryTemp_FILES = Tweak.x
StatusBatteryTemp_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
StatusBatteryTemp_FRAMEWORKS = UIKit Foundation CoreGraphics IOKit

include $(THEOS_MAKE_PATH)/tweak.mk
