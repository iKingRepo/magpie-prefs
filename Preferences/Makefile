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
	# PreLoader 入口
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/Magpie.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/Magpie.plist$(ECHO_END)

	# LaunchDaemon（RootHide 会自动展开 ProgramArguments[0] 的 /var/jb 路径）
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/LaunchDaemons$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/com.ikingrepo.magpie.plist $(THEOS_STAGING_DIR)/Library/LaunchDaemons/com.ikingrepo.magpie.plist$(ECHO_END)

	# 运行时脚本（proxy.py / shim.mjs / magpie-add.mjs）
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/usr/share/magpie/etc$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/proxy.py $(THEOS_STAGING_DIR)/usr/share/magpie/etc/proxy.py$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/shim.mjs $(THEOS_STAGING_DIR)/usr/share/magpie/etc/shim.mjs$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/magpie-add.mjs $(THEOS_STAGING_DIR)/usr/share/magpie/etc/magpie-add.mjs$(ECHO_END)
