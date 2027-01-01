TARGET := iphone:clang:16.5:15.0
ARCHS = arm64
THEOS_PACKAGE_SCHEME = rootless
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = StageProto
StageProto_FILES = Stage.m
StageProto_CFLAGS = -fobjc-arc
StageProto_FRAMEWORKS = UIKit CoreGraphics QuartzCore CallKit AudioToolbox

BUNDLE_NAME = StageCC
StageCC_FILES = StageCC.m
StageCC_CFLAGS = -fobjc-arc
StageCC_FRAMEWORKS = UIKit
StageCC_PRIVATE_FRAMEWORKS = ControlCenterUIKit
StageCC_INSTALL_PATH = /Library/ControlCenter/Bundles

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences $(THEOS_STAGING_DIR)/Library/ControlCenter/Bundles/StageCC.bundle
	cp StagePrefs.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/StageProto.plist
	cp StageCCInfo.plist $(THEOS_STAGING_DIR)/Library/ControlCenter/Bundles/StageCC.bundle/Info.plist
