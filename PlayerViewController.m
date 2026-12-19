#import "PlayerViewController.h"
#import "SeeburgStreamer.h"
#import <AudioToolbox/AudioToolbox.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <SystemConfiguration/SystemConfiguration.h>

static NSString * const kStreamURL = @"http://server10.reliastream.com/proxy/seeburg?mp=/stream";
static const char * const kStreamHost = "server10.reliastream.com";

@interface PlayerContainerView : UIView {
    id _layoutTarget;
}
@property (nonatomic, assign) id layoutTarget;
@end

@implementation PlayerContainerView
@synthesize layoutTarget = _layoutTarget;

- (void)layoutSubviews {
    [super layoutSubviews];
    if ([_layoutTarget respondsToSelector:@selector(layoutPlayerSubviews)]) {
        [_layoutTarget performSelector:@selector(layoutPlayerSubviews)];
    }
}
@end

@interface PlayerViewController () <SeeburgStreamerDelegate> {
    SeeburgStreamer *_streamer;
    UIImageView *_topBanner;
    UIImageView *_logoView;
    UIImageView *_recordView;
    UILabel *_trackLabel;
    UIButton *_playButton;
    MPVolumeView *_volumeView;
    NSTimer *_animTimer;
    NSArray *_frameDelays;
    NSUInteger _currentFrame;
    CGFloat _topBannerHeight;
    NSInteger _reconnectAttempt;
    BOOL _networkReachable;
    BOOL _isPlaying;
    BOOL _isStreamAudible;
    BOOL _isAppActive;
    SCNetworkReachabilityRef _reachability;
}
- (void)stopStream;
- (void)layoutPlayerSubviews;
- (void)handleReachabilityNumber:(NSNumber *)flagsNum;
- (void)handleAudioInterruptionBegin;
- (void)handleAudioInterruptionEnd;
- (void)handleHeadphonesUnplugged;
@end

static BOOL isPadDevice(void) {
    return ([[[UIDevice currentDevice] model] rangeOfString:@"iPad"].location != NSNotFound);
}

static BOOL isReachableFromFlags(SCNetworkReachabilityFlags flags) {
    BOOL reachable = ((flags & kSCNetworkReachabilityFlagsReachable) != 0);
    BOOL needsConn = ((flags & kSCNetworkReachabilityFlagsConnectionRequired) != 0);
    BOOL canAutoConn = ((flags & (kSCNetworkReachabilityFlagsConnectionOnDemand | kSCNetworkReachabilityFlagsConnectionOnTraffic)) != 0) &&
                       ((flags & kSCNetworkReachabilityFlagsInterventionRequired) == 0);
    return reachable && (!needsConn || canAutoConn);
}

static void reachabilityCallback(SCNetworkReachabilityRef target, SCNetworkReachabilityFlags flags, void *info) {
    PlayerViewController *vc = (PlayerViewController *)info;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    [vc performSelectorOnMainThread:@selector(handleReachabilityNumber:)
                         withObject:[NSNumber numberWithUnsignedInt:(unsigned int)flags]
                      waitUntilDone:NO];
    [pool release];
}

static void audioInterruptionCallback(void *inClientData, UInt32 inInterruptionState) {
    PlayerViewController *vc = (PlayerViewController *)inClientData;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    if (inInterruptionState == kAudioSessionBeginInterruption) {
        [vc performSelectorOnMainThread:@selector(handleAudioInterruptionBegin) withObject:nil waitUntilDone:NO];
    } else if (inInterruptionState == kAudioSessionEndInterruption) {
        [vc performSelectorOnMainThread:@selector(handleAudioInterruptionEnd) withObject:nil waitUntilDone:NO];
    }
    [pool release];
}

static void audioRouteChangeCallback(void *inClientData, AudioSessionPropertyID inID, UInt32 inDataSize, const void *inData) {
    if (inID != kAudioSessionProperty_AudioRouteChange || !inData) return;
    CFDictionaryRef routeDict = (CFDictionaryRef)inData;
    CFNumberRef reasonNum = (CFNumberRef)CFDictionaryGetValue(routeDict, CFSTR(kAudioSession_AudioRouteChangeKey_Reason));
    if (!reasonNum) return;
    SInt32 reason = 0;
    CFNumberGetValue(reasonNum, kCFNumberSInt32Type, &reason);
    if (reason == kAudioSessionRouteChangeReason_OldDeviceUnavailable) {
        PlayerViewController *vc = (PlayerViewController *)inClientData;
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        [vc performSelectorOnMainThread:@selector(handleHeadphonesUnplugged) withObject:nil waitUntilDone:NO];
        [pool release];
    }
}

@implementation PlayerViewController

- (UIImage *)bundleImageNamed:(NSString *)name ofType:(NSString *)ext {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
    if (!path) return nil;
    return [UIImage imageWithContentsOfFile:path];
}

- (void)loadView {
    PlayerContainerView *container = [[PlayerContainerView alloc] initWithFrame:[[UIScreen mainScreen] applicationFrame]];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    container.layoutTarget = self;
    self.view = container;
    [container release];
}

- (void)setupAudioSession {
    AudioSessionInitialize(NULL, NULL, audioInterruptionCallback, self);
    UInt32 category = kAudioSessionCategory_MediaPlayback;
    AudioSessionSetProperty(kAudioSessionProperty_AudioCategory, sizeof(category), &category);
    AudioSessionAddPropertyListener(kAudioSessionProperty_AudioRouteChange, audioRouteChangeCallback, self);
}

- (void)setupReachability {
    _networkReachable = YES;
    _reachability = SCNetworkReachabilityCreateWithName(NULL, kStreamHost);
    if (!_reachability) return;

    SCNetworkReachabilityFlags flags = 0;
    if (SCNetworkReachabilityGetFlags(_reachability, &flags)) {
        _networkReachable = isReachableFromFlags(flags);
    }

    SCNetworkReachabilityContext ctx = {0, self, NULL, NULL, NULL};
    if (SCNetworkReachabilitySetCallback(_reachability, reachabilityCallback, &ctx)) {
        SCNetworkReachabilityScheduleWithRunLoop(_reachability, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    }
}

- (void)showRecordFrame:(NSUInteger)index {
    NSString *name = [NSString stringWithFormat:@"record_f%03lu", (unsigned long)index];
    UIImage *img = [self bundleImageNamed:name ofType:@"png"];
    if (img) {
        _recordView.image = img;
    }
}

- (void)stopRecordAnimation {
    if (_animTimer) {
        [_animTimer invalidate];
        [_animTimer release];
        _animTimer = nil;
    }
}

- (void)scheduleNextFrameTimer {
    [self stopRecordAnimation];
    if ([_frameDelays count] <= 1) return;
    if (!_isPlaying || !_isStreamAudible || !_isAppActive) return;

    NSTimeInterval delay = 0.1;
    if (_currentFrame < [_frameDelays count]) {
        delay = [[_frameDelays objectAtIndex:_currentFrame] doubleValue];
        if (delay < 0.03) delay = 0.03;
    }
    _animTimer = [[NSTimer scheduledTimerWithTimeInterval:delay
                                                   target:self
                                                 selector:@selector(advanceRecordFrame:)
                                                 userInfo:nil
                                                  repeats:NO] retain];
}

- (void)advanceRecordFrame:(NSTimer *)timer {
    if (!_isPlaying || !_isStreamAudible || !_isAppActive || [_frameDelays count] == 0) {
        [self stopRecordAnimation];
        return;
    }
    _currentFrame = (_currentFrame + 1) % [_frameDelays count];
    [self showRecordFrame:_currentFrame];
    [self scheduleNextFrameTimer];
}

- (void)updateAnimationState {
    if (_isPlaying && _isStreamAudible && _isAppActive && _networkReachable) {
        if (!_animTimer) {
            [self scheduleNextFrameTimer];
        }
    } else {
        [self stopRecordAnimation];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _isAppActive = YES;

    [self setupAudioSession];
    [self setupReachability];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appWillResignActive) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];

    BOOL isPad = isPadDevice();
    UIImage *stripesImg = [self bundleImageNamed:(isPad ? @"stripes" : @"stripes_phone") ofType:@"png"];
    if (!stripesImg) stripesImg = [self bundleImageNamed:@"stripes" ofType:@"png"];

    if (stripesImg) {
        self.view.backgroundColor = [UIColor colorWithPatternImage:stripesImg];
    } else {
        self.view.backgroundColor = [UIColor colorWithRed:0.08f green:0.07f blue:0.06f alpha:1.0f];
    }

    UIImage *bannerImg = [self bundleImageNamed:(isPad ? @"bg" : @"bg_phone") ofType:@"png"];
    if (!bannerImg) bannerImg = [self bundleImageNamed:@"bg" ofType:@"png"];
    if (bannerImg) {
        _topBannerHeight = bannerImg.size.height;
        _topBanner = [[UIImageView alloc] initWithImage:bannerImg];
        _topBanner.contentMode = UIViewContentModeTopLeft;
        _topBanner.clipsToBounds = YES;
        _topBanner.opaque = YES;
        [self.view addSubview:_topBanner];
    }

    _logoView = [[UIImageView alloc] initWithImage:[self bundleImageNamed:@"logo" ofType:@"png"]];
    _logoView.contentMode = UIViewContentModeScaleAspectFit;
    [self.view addSubview:_logoView];

    NSString *delaysPath = [[NSBundle mainBundle] pathForResource:@"record_delays" ofType:@"plist"];
    if (delaysPath) {
        _frameDelays = [[NSArray alloc] initWithContentsOfFile:delaysPath];
    }

    _recordView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _recordView.contentMode = UIViewContentModeScaleAspectFit;
    [self showRecordFrame:0];
    [self.view addSubview:_recordView];

    _trackLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _trackLabel.backgroundColor = [UIColor colorWithWhite:0.0f alpha:0.55f];
    _trackLabel.textColor = [UIColor colorWithRed:0.96f green:0.92f blue:0.82f alpha:1.0f];
    _trackLabel.font = [UIFont boldSystemFontOfSize:(isPad ? 16.0f : 13.0f)];
    _trackLabel.textAlignment = UITextAlignmentCenter;
    _trackLabel.lineBreakMode = UILineBreakModeTailTruncation;
    _trackLabel.layer.cornerRadius = 8.0f;
    _trackLabel.layer.masksToBounds = YES;
    _trackLabel.hidden = YES;
    [self.view addSubview:_trackLabel];

    _playButton = [[UIButton buttonWithType:UIButtonTypeRoundedRect] retain];
    _playButton.titleLabel.font = [UIFont boldSystemFontOfSize:(isPad ? 22.0f : 19.0f)];
    [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
    [_playButton setTitle:@"Play" forState:UIControlStateNormal];
    [_playButton addTarget:self action:@selector(togglePlayback) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_playButton];

    _volumeView = [[MPVolumeView alloc] initWithFrame:CGRectZero];
    [self.view addSubview:_volumeView];

    [self layoutPlayerSubviews];
}

- (void)layoutPlayerSubviews {
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    BOOL isPad = isPadDevice();

    if (_topBanner) {
        _topBanner.frame = CGRectMake(0.0f, 0.0f, w, _topBannerHeight);
    }

    if (isPad) {
        BOOL compactHeight = (h < 800.0f);
        CGFloat logoW = MIN(w - 60.0f, 520.0f);
        CGFloat logoH = compactHeight ? 125.0f : 165.0f;
        CGFloat logoY = compactHeight ? 14.0f : 24.0f;
        _logoView.frame = CGRectMake((w - logoW) / 2.0f, logoY, logoW, logoH);

        CGFloat volY = h - (compactHeight ? 54.0f : 65.0f);
        _volumeView.frame = CGRectMake((w - 300.0f) / 2.0f, volY, 300.0f, 34.0f);

        CGFloat playY = h - (compactHeight ? 120.0f : 135.0f);
        _playButton.frame = CGRectMake((w - 220.0f) / 2.0f, playY, 220.0f, 54.0f);

        CGFloat trackH = compactHeight ? 28.0f : 30.0f;
        CGFloat trackW = MIN(w - 80.0f, 520.0f);
        CGFloat trackY = playY - trackH - 10.0f;
        _trackLabel.frame = CGRectMake((w - trackW) / 2.0f, trackY, trackW, trackH);

        CGFloat topBound = logoY + logoH + 10.0f;
        CGFloat availableH = trackY - topBound - 10.0f;
        CGFloat gifSize = MIN(w - 80.0f, availableH);
        if (gifSize > 410.0f) gifSize = 410.0f;
        if (gifSize < 220.0f) gifSize = 220.0f;
        CGFloat gifY = topBound + (availableH - gifSize) / 2.0f;
        _recordView.frame = CGRectMake((w - gifSize) / 2.0f, gifY, gifSize, gifSize);
    } else if (w > h) {
        CGFloat margin = 14.0f;
        CGFloat gifSize = MIN(h - 24.0f, w * 0.44f);
        _recordView.frame = CGRectMake(margin, (h - gifSize) / 2.0f, gifSize, gifSize);

        CGFloat rightX = margin + gifSize + 14.0f;
        CGFloat rightW = w - rightX - margin;
        CGFloat logoH = MIN(84.0f, h * 0.30f);
        _logoView.frame = CGRectMake(rightX, 10.0f, rightW, logoH);

        CGFloat trackY = logoH + 16.0f;
        _trackLabel.frame = CGRectMake(rightX, trackY, rightW, 24.0f);

        CGFloat btnW = MIN(190.0f, rightW);
        CGFloat playY = trackY + 32.0f;
        _playButton.frame = CGRectMake(rightX + (rightW - btnW) / 2.0f, playY, btnW, 42.0f);

        CGFloat volW = MIN(240.0f, rightW);
        CGFloat volY = MIN(h - 38.0f, playY + 54.0f);
        _volumeView.frame = CGRectMake(rightX + (rightW - volW) / 2.0f, volY, volW, 30.0f);
    } else {
        CGFloat logoW = w - 36.0f;
        CGFloat logoH = 82.0f;
        CGFloat logoY = 8.0f;
        _logoView.frame = CGRectMake((w - logoW) / 2.0f, logoY, logoW, logoH);

        CGFloat volW = w - 44.0f;
        CGFloat volY = h - 40.0f;
        _volumeView.frame = CGRectMake((w - volW) / 2.0f, volY, volW, 30.0f);

        CGFloat playY = h - 94.0f;
        _playButton.frame = CGRectMake((w - 190.0f) / 2.0f, playY, 190.0f, 42.0f);

        CGFloat trackW = w - 32.0f;
        CGFloat trackY = playY - 30.0f;
        _trackLabel.frame = CGRectMake((w - trackW) / 2.0f, trackY, trackW, 24.0f);

        CGFloat topBound = logoY + logoH + 6.0f;
        CGFloat availableH = trackY - topBound - 8.0f;
        CGFloat gifSize = MIN(w - 48.0f, availableH);
        if (gifSize < 140.0f) gifSize = 140.0f;
        CGFloat gifY = topBound + (availableH - gifSize) / 2.0f;
        _recordView.frame = CGRectMake((w - gifSize) / 2.0f, gifY, gifSize, gifSize);
    }
}

- (void)teardownStreamer {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
    if (_streamer) {
        _streamer.delegate = nil;
        [_streamer stop];
        [_streamer release];
        _streamer = nil;
    }
    _isStreamAudible = NO;
}

- (void)startStream {
    [self teardownStreamer];
    _isPlaying = YES;

    if (!_networkReachable) {
        [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
        [_playButton setTitle:@"Waiting for Wi-Fi..." forState:UIControlStateNormal];
        [self updateAnimationState];
        return;
    }

    AudioSessionSetActive(true);

    NSURL *url = [NSURL URLWithString:kStreamURL];
    _streamer = [[SeeburgStreamer alloc] initWithURL:url];
    _streamer.delegate = self;
    [_streamer start];

    [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
    [_playButton setTitle:@"Connecting..." forState:UIControlStateNormal];
    [self updateAnimationState];
}

- (void)stopStream {
    _isPlaying = NO;
    _reconnectAttempt = 0;
    [self teardownStreamer];
    [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
    [_playButton setTitle:@"Play" forState:UIControlStateNormal];
    _trackLabel.text = nil;
    _trackLabel.hidden = YES;
    [self updateAnimationState];
    AudioSessionSetActive(false);
}

- (NSTimeInterval)nextBackoffDelay {
    static const NSTimeInterval kDelays[] = {3.0, 6.0, 15.0, 30.0};
    NSInteger idx = _reconnectAttempt;
    if (idx < 0) idx = 0;
    if (idx > 3) idx = 3;
    _reconnectAttempt++;
    return kDelays[idx];
}

- (void)reconnectStream {
    if (!_isPlaying || !_networkReachable) return;
    [self startStream];
}

- (void)scheduleReconnectWithBackoff {
    if (!_isPlaying) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
    if (!_networkReachable) {
        [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
        [_playButton setTitle:@"Waiting for Wi-Fi..." forState:UIControlStateNormal];
        return;
    }
    [self performSelector:@selector(reconnectStream) withObject:nil afterDelay:[self nextBackoffDelay]];
}

- (void)togglePlayback {
    if (_isPlaying) {
        [self stopStream];
    } else {
        _reconnectAttempt = 0;
        [self startStream];
    }
}

- (void)streamerDidStartPlaying:(SeeburgStreamer *)streamer {
    if (streamer != _streamer || !_isPlaying) return;
    _reconnectAttempt = 0;
    _isStreamAudible = YES;
    [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
    [_playButton setTitle:@"Stop" forState:UIControlStateNormal];
    [self updateAnimationState];
}

- (void)streamer:(SeeburgStreamer *)streamer didUpdateTrackTitle:(NSString *)title {
    if (streamer != _streamer || !_isPlaying) return;
    if ([title length] > 0) {
        _trackLabel.text = [NSString stringWithFormat:@"  %@  ", title];
        _trackLabel.hidden = NO;
    }
}

- (void)streamerDidFail:(SeeburgStreamer *)streamer {
    if (streamer != _streamer || !_isPlaying) return;
    _isStreamAudible = NO;
    [UIApplication sharedApplication].networkActivityIndicatorVisible = _networkReachable;
    [_playButton setTitle:(_networkReachable ? @"Reconnecting..." : @"Waiting for Wi-Fi...") forState:UIControlStateNormal];
    [self updateAnimationState];
    [self scheduleReconnectWithBackoff];
}

- (void)handleReachabilityNumber:(NSNumber *)flagsNum {
    SCNetworkReachabilityFlags flags = (SCNetworkReachabilityFlags)[flagsNum unsignedIntValue];
    BOOL wasReachable = _networkReachable;
    BOOL nowReachable = isReachableFromFlags(flags);
    _networkReachable = nowReachable;

    if (!_isPlaying) return;

    if (!nowReachable) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
        _isStreamAudible = NO;
        [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
        [_playButton setTitle:@"Waiting for Wi-Fi..." forState:UIControlStateNormal];
        [self updateAnimationState];
    } else if (!wasReachable) {
        _reconnectAttempt = 0;
        [self startStream];
    }
}

- (void)handleAudioInterruptionBegin {
    if (_isPlaying) {
        [_streamer pauseOutput];
        [self stopRecordAnimation];
    }
}

- (void)handleAudioInterruptionEnd {
    if (_isPlaying) {
        AudioSessionSetActive(true);
        [_streamer resumeOutput];
        [self updateAnimationState];
    }
}

- (void)handleHeadphonesUnplugged {
    if (_isPlaying) {
        [self stopStream];
    }
}

- (void)appWillResignActive {
    _isAppActive = NO;
    [self stopRecordAnimation];
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    if (!_isAppActive || !_isPlaying) {
        [self stopRecordAnimation];
        _recordView.image = nil;
    }
}

- (void)appDidBecomeActive {
    _isAppActive = YES;
    if (!_recordView.image) {
        [self showRecordFrame:_currentFrame];
    }
    [self updateAnimationState];
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)interfaceOrientation {
    if (isPadDevice()) {
        return YES;
    }
    return (interfaceOrientation != UIInterfaceOrientationPortraitUpsideDown);
}

- (void)dealloc {
    if (_reachability) {
        SCNetworkReachabilitySetCallback(_reachability, NULL, NULL);
        SCNetworkReachabilityUnscheduleFromRunLoop(_reachability, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        CFRelease(_reachability);
        _reachability = NULL;
    }
    AudioSessionRemovePropertyListenerWithUserData(kAudioSessionProperty_AudioRouteChange, audioRouteChangeCallback, self);
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopRecordAnimation];
    [self teardownStreamer];
    [_frameDelays release];
    [_topBanner release];
    [_logoView release];
    [_recordView release];
    [_trackLabel release];
    [_playButton release];
    [_volumeView release];
    [super dealloc];
}

@end
