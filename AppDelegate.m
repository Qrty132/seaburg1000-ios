#import "AppDelegate.h"
#import "PlayerViewController.h"

@implementation AppDelegate
@synthesize window = _window;
@synthesize viewController = _viewController;

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]] autorelease];
    self.viewController = [[[PlayerViewController alloc] init] autorelease];

    if ([self.window respondsToSelector:@selector(setRootViewController:)]) {
        [self.window performSelector:@selector(setRootViewController:) withObject:self.viewController];
    } else {
        self.viewController.view.frame = [[UIScreen mainScreen] applicationFrame];
        [self.window addSubview:self.viewController.view];
    }

    [self.window makeKeyAndVisible];
    return YES;
}

- (void)dealloc {
    [_viewController release];
    [_window release];
    [super dealloc];
}

@end
