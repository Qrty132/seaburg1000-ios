TARGET = iphone:clang:3.1.3:3.0
ARCHS = armv6 armv7

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Seeburg1000
Seeburg1000_FILES = main.m AppDelegate.m SeeburgStreamer.m PlayerViewController.m
Seeburg1000_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore AudioToolbox CFNetwork MediaPlayer SystemConfiguration
Seeburg1000_CFLAGS = -fno-objc-arc -Os -Wno-deprecated-declarations
Seeburg1000_LDFLAGS = -Wl,-dead_strip

include $(THEOS_MAKE_PATH)/application.mk

ipa: stage
	@rm -rf .theos/ipa packages/$(APPLICATION_NAME)-iOS3-armv6.ipa
	@mkdir -p packages .theos/ipa/Payload
	@APP_SRC="$(THEOS_STAGING_DIR)/Applications/$(APPLICATION_NAME).app"; if [ ! -d "$$APP_SRC" ]; then APP_SRC="$(THEOS_OBJ_DIR)/$(APPLICATION_NAME).app"; fi; cp -R "$$APP_SRC" .theos/ipa/Payload/
	@cd .theos/ipa && /usr/bin/zip -qr ../../packages/$(APPLICATION_NAME)-iOS3-armv6.ipa Payload
	@rm -rf .theos/ipa
	@echo "==> Built packages/$(APPLICATION_NAME)-iOS3-armv6.ipa"
