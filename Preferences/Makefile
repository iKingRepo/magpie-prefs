ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = MagpiePrefs
MagpiePrefs_FILES = MagpieRootListController.m
MagpiePrefs_INSTALL_PATH = /Library/PreferenceBundles
MagpiePrefs_FRAMEWORKS = UIKit Foundation
MagpiePrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
MagpiePrefs_LDFLAGS = -undefined dynamic_lookup
MagpiePrefs_RESOURCE_DIRS = Resources

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	# 只保留 PreLoader 入口。
	# LaunchDaemon plist 与运行时脚本（proxy.py / shim.mjs / magpie-add.mjs）
	# 全部由 com.ikingrepo.magpie.engine 提供，此处不重复安装，
	# 否则 dpkg 会报 trying to overwrite 路径冲突。
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/Magpie.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/Magpie.plist$(ECHO_END)
