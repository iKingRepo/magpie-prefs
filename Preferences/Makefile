# 官方 roothide 规范（roothide/Developer: roothide.md / interface.md）：
#   · roothide 不再安装到固定 /var/jb，而是每次越狱装到随机命名的 jbroot 目录
#   · 依赖库 install_name 必须是 @loader_path/.jbroot/<绝对路径>
#   · 编译期用 THEOS_PACKAGE_SCHEME = roothide，theos 才会把 jbroot() 编成真实转换
#   · 同一份源码用 rootless scheme 编译时，jbroot() 自动变空 stub，故代码无需分叉
ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
THEOS_PACKAGE_SCHEME = roothide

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
	# LaunchDaemon plist 与运行时脚本（proxy.py / shim.mjs / magpie-add.mjs /
	# magpie-start）全部由 com.ikingrepo.magpie.engine 提供，此处不重复安装，
	# 否则 dpkg 会报 trying to overwrite 路径冲突，且会造成版本分叉。
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp Resources/Magpie.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/Magpie.plist$(ECHO_END)
	# 硬门禁：面板 bundle 内绝不允许出现引擎运行时文件（防 Resources 误混入）
	$(ECHO_NOTHING)rm -f $(THEOS_STAGING_DIR)/Library/PreferenceBundles/MagpiePrefs.bundle/magpie-start \
		$(THEOS_STAGING_DIR)/Library/PreferenceBundles/MagpiePrefs.bundle/proxy.py \
		$(THEOS_STAGING_DIR)/Library/PreferenceBundles/MagpiePrefs.bundle/shim.mjs \
		$(THEOS_STAGING_DIR)/Library/PreferenceBundles/MagpiePrefs.bundle/magpie-add.mjs$(ECHO_END)
