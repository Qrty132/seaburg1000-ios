TARGET = iphone:clang:5.1:5.0
ARCHS = armv7

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Seeburg1000
Seeburg1000_FILES = main.m AppDelegate.m PlayerViewController.m
Seeburg1000_FRAMEWORKS = UIKit Foundation CoreGraphics AVFoundation AudioToolbox MediaPlayer
Seeburg1000_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/application.mk

after-install::
	install.exec "su -c uicache mobile"
