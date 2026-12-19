#import <UIKit/UIKit.h>

@class PlayerViewController;

@interface AppDelegate : NSObject <UIApplicationDelegate> {
    UIWindow *_window;
    PlayerViewController *_viewController;
}
@property (nonatomic, retain) UIWindow *window;
@property (nonatomic, retain) PlayerViewController *viewController;
@end
