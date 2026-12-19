TARGET = iphone:clang:5.1:5.0
ARCHS = armv7

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Seeburg1000
Seeburg1000_FILES = main.m AppDelegate.m PlayerViewController.m
Seeburg1000_FRAMEWORKS = UIKit Foundation CoreGraphics ImageIO QuartzCore AVFoundation AudioToolbox MediaPlayer SystemConfiguration
Seeburg1000_CFLAGS = -fobjc-arc -Os
Seeburg1000_LDFLAGS = -Wl,-dead_strip

include $(THEOS_MAKE_PATH)/application.mk

ipa: stage
	@rm -rf .theos/ipa packages/$(APPLICATION_NAME).ipa
	@mkdir -p packages .theos/ipa/Payload
	@APP_SRC="$(THEOS_STAGING_DIR)/Applications/$(APPLICATION_NAME).app"; if [ ! -d "$$APP_SRC" ]; then APP_SRC="$(THEOS_OBJ_DIR)/$(APPLICATION_NAME).app"; fi; cp -R "$$APP_SRC" .theos/ipa/Payload/
	@cd .theos/ipa && /usr/bin/zip -qr ../../packages/$(APPLICATION_NAME).ipa Payload
	@rm -rf .theos/ipa
	@echo "==> Built packages/$(APPLICATION_NAME).ipa"
