#import "PlayerViewController.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <ImageIO/ImageIO.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <SystemConfiguration/SystemConfiguration.h>

static NSString * const kStreamURL = @"http://server10.reliastream.com/proxy/seeburg?mp=/stream";
static const char * const kStreamHost = "server10.reliastream.com";

static void *kPlayerItemStatusContext = &kPlayerItemStatusContext;
static void *kPlayerItemBufferEmptyContext = &kPlayerItemBufferEmptyContext;
static void *kPlayerItemKeepUpContext = &kPlayerItemKeepUpContext;
static void *kPlayerItemTimedMetadataContext = &kPlayerItemTimedMetadataContext;

@interface PlayerViewController () <AVAudioSessionDelegate> {
    CGImageSourceRef _gifSource;
    SCNetworkReachabilityRef _reachability;
}
@property (strong, nonatomic) AVPlayer *player;
@property (strong, nonatomic) AVPlayerItem *playerItem;
@property (strong, nonatomic) UIImageView *topBanner;
@property (strong, nonatomic) UIImageView *logoView;
@property (strong, nonatomic) UIImageView *recordView;
@property (strong, nonatomic) UILabel *trackLabel;
@property (strong, nonatomic) UIButton *playButton;
@property (strong, nonatomic) MPVolumeView *volumeView;
@property (strong, nonatomic) MPMediaItemArtwork *cachedArtwork;
@property (strong, nonatomic) CADisplayLink *displayLink;
@property (strong, nonatomic) NSArray *gifDelays;
@property (copy, nonatomic) NSString *currentTrackTitle;
@property (assign, nonatomic) size_t gifFrameCount;
@property (assign, nonatomic) size_t gifCurrentFrame;
@property (assign, nonatomic) CFTimeInterval gifElapsed;
@property (assign, nonatomic) CFTimeInterval lastDisplayTimestamp;
@property (assign, nonatomic) CGFloat gifMaxPixelSize;
@property (assign, nonatomic) CGFloat topBannerHeight;
@property (assign, nonatomic) NSInteger reconnectAttempt;
@property (assign, nonatomic) BOOL networkReachable;
@property (assign, nonatomic) BOOL isPlaying;
@property (assign, nonatomic) BOOL isInBackground;
- (void)stopStream;
- (void)handleReachabilityFlags:(SCNetworkReachabilityFlags)flags;
@end

static BOOL isReachableFromFlags(SCNetworkReachabilityFlags flags) {
    BOOL reachable = ((flags & kSCNetworkReachabilityFlagsReachable) != 0);
    BOOL needsConn = ((flags & kSCNetworkReachabilityFlagsConnectionRequired) != 0);
    BOOL canAutoConn = ((flags & (kSCNetworkReachabilityFlagsConnectionOnDemand | kSCNetworkReachabilityFlagsConnectionOnTraffic)) != 0) &&
                       ((flags & kSCNetworkReachabilityFlagsInterventionRequired) == 0);
    return reachable && (!needsConn || canAutoConn);
}

static void reachabilityCallback(SCNetworkReachabilityRef target, SCNetworkReachabilityFlags flags, void *info) {
    PlayerViewController *vc = (__bridge PlayerViewController *)info;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc handleReachabilityFlags:flags];
    });
}

static void audioRouteChangeCallback(void *inClientData, AudioSessionPropertyID inID, UInt32 inDataSize, const void *inData) {
    if (inID != kAudioSessionProperty_AudioRouteChange || !inData) return;
    CFDictionaryRef routeDict = (CFDictionaryRef)inData;
    CFNumberRef reasonNum = (CFNumberRef)CFDictionaryGetValue(routeDict, CFSTR(kAudioSession_AudioRouteChangeKey_Reason));
    if (!reasonNum) return;
    SInt32 reason = 0;
    CFNumberGetValue(reasonNum, kCFNumberSInt32Type, &reason);
    if (reason == kAudioSessionRouteChangeReason_OldDeviceUnavailable) {
        PlayerViewController *vc = (__bridge PlayerViewController *)inClientData;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (vc.isPlaying) {
                [vc stopStream];
            }
        });
    }
}

@implementation PlayerViewController

- (UIImage *)bundleImageNamed:(NSString *)name ofType:(NSString *)ext {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
    if (!path) return nil;
    return [UIImage imageWithContentsOfFile:path];
}

- (UIImage *)downsampledImageNamed:(NSString *)name ofType:(NSString *)ext maxPixelSize:(CGFloat)maxPixelSize {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext];
    if (!path) return nil;
    NSURL *url = [NSURL fileURLWithPath:path];
    NSDictionary *srcOpts = [NSDictionary dictionaryWithObject:(__bridge id)kCFBooleanFalse
                                                        forKey:(__bridge id)kCGImageSourceShouldCache];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
    if (!src) return [UIImage imageWithContentsOfFile:path];

    NSDictionary *thumbOpts = [NSDictionary dictionaryWithObjectsAndKeys:
                               (__bridge id)kCFBooleanTrue, (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways,
                               (__bridge id)kCFBooleanTrue, (__bridge id)kCGImageSourceCreateThumbnailWithTransform,
                               (__bridge id)kCFBooleanFalse, (__bridge id)kCGImageSourceShouldCache,
                               [NSNumber numberWithInt:(int)maxPixelSize], (__bridge id)kCGImageSourceThumbnailMaxPixelSize,
                               nil];
    CGImageRef cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)thumbOpts);
    CFRelease(src);
    if (!cgImg) return [UIImage imageWithContentsOfFile:path];

    UIImage *result = [UIImage imageWithCGImage:cgImg scale:[[UIScreen mainScreen] scale] orientation:UIImageOrientationUp];
    CGImageRelease(cgImg);
    return result;
}

- (UIImage *)cropImage:(UIImage *)image rect:(CGRect)rect scale:(CGFloat)scale {
    CGImageRef cgRef = image.CGImage;
    if (!cgRef) return image;
    CGImageRef cropped = CGImageCreateWithImageInRect(cgRef, rect);
    if (!cropped) return image;
    UIImage *result = [UIImage imageWithCGImage:cropped scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(cropped);
    return result;
}

- (void)closeGifSource {
    if (_gifSource) {
        CFRelease(_gifSource);
        _gifSource = NULL;
    }
    self.gifFrameCount = 0;
}

- (void)openGifSource {
    if (_gifSource) return;
    NSString *path = [[NSBundle mainBundle] pathForResource:@"record" ofType:@"gif"];
    if (!path) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    NSDictionary *srcOpts = [NSDictionary dictionaryWithObject:(__bridge id)kCFBooleanFalse
                                                        forKey:(__bridge id)kCGImageSourceShouldCache];
    _gifSource = CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)srcOpts);
    if (!_gifSource) return;

    self.gifFrameCount = CGImageSourceGetCount(_gifSource);
    if (!self.gifDelays && self.gifFrameCount > 0) {
        NSMutableArray *delays = [NSMutableArray arrayWithCapacity:self.gifFrameCount];
        for (size_t i = 0; i < self.gifFrameCount; i++) {
            NSTimeInterval delay = 0.1;
            CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(_gifSource, i, NULL);
            if (props) {
                NSDictionary *dict = (__bridge NSDictionary *)props;
                NSDictionary *gifDict = [dict objectForKey:(__bridge NSString *)kCGImagePropertyGIFDictionary];
                if (gifDict) {
                    NSNumber *delayNum = [gifDict objectForKey:(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime];
                    if (!delayNum) {
                        delayNum = [gifDict objectForKey:(__bridge NSString *)kCGImagePropertyGIFDelayTime];
                    }
                    if (delayNum && [delayNum doubleValue] >= 0.02) {
                        delay = [delayNum doubleValue];
                    }
                }
                CFRelease(props);
            }
            [delays addObject:[NSNumber numberWithDouble:delay]];
        }
        self.gifDelays = delays;
    }
}

- (void)renderGifFrameAtIndex:(size_t)index {
    if (!_gifSource || index >= self.gifFrameCount) return;
    NSDictionary *opts = [NSDictionary dictionaryWithObjectsAndKeys:
                          (__bridge id)kCFBooleanTrue, (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways,
                          (__bridge id)kCFBooleanTrue, (__bridge id)kCGImageSourceCreateThumbnailWithTransform,
                          (__bridge id)kCFBooleanFalse, (__bridge id)kCGImageSourceShouldCache,
                          [NSNumber numberWithInt:(int)self.gifMaxPixelSize], (__bridge id)kCGImageSourceThumbnailMaxPixelSize,
                          nil];
    CGImageRef cgImg = CGImageSourceCreateThumbnailAtIndex(_gifSource, index, (__bridge CFDictionaryRef)opts);
    if (!cgImg) {
        NSDictionary *fallbackOpts = [NSDictionary dictionaryWithObject:(__bridge id)kCFBooleanFalse
                                                                 forKey:(__bridge id)kCGImageSourceShouldCache];
        cgImg = CGImageSourceCreateImageAtIndex(_gifSource, index, (__bridge CFDictionaryRef)fallbackOpts);
    }
    if (cgImg) {
        self.recordView.image = [UIImage imageWithCGImage:cgImg];
        CGImageRelease(cgImg);
    }
}

- (void)displayLinkTick:(CADisplayLink *)link {
    if (!_gifSource || self.gifFrameCount <= 1) return;
    if (self.lastDisplayTimestamp == 0.0) {
        self.lastDisplayTimestamp = link.timestamp;
        return;
    }
    CFTimeInterval dt = link.timestamp - self.lastDisplayTimestamp;
    self.lastDisplayTimestamp = link.timestamp;
    if (dt > 0.5 || dt < 0.0) dt = 0.0;

    self.gifElapsed += dt;
    NSTimeInterval frameDelay = 0.1;
    if (self.gifCurrentFrame < [self.gifDelays count]) {
        frameDelay = [[self.gifDelays objectAtIndex:self.gifCurrentFrame] doubleValue];
    }
    if (self.gifElapsed >= frameDelay) {
        self.gifElapsed -= frameDelay;
        if (self.gifElapsed > frameDelay) self.gifElapsed = 0.0;
        self.gifCurrentFrame = (self.gifCurrentFrame + 1) % self.gifFrameCount;
        [self renderGifFrameAtIndex:self.gifCurrentFrame];
    }
}

- (void)setupReachability {
    self.networkReachable = YES;
    _reachability = SCNetworkReachabilityCreateWithName(NULL, kStreamHost);
    if (!_reachability) return;

    SCNetworkReachabilityFlags flags = 0;
    if (SCNetworkReachabilityGetFlags(_reachability, &flags)) {
        self.networkReachable = isReachableFromFlags(flags);
    }

    SCNetworkReachabilityContext ctx = {0, (__bridge void *)self, NULL, NULL, NULL};
    if (SCNetworkReachabilitySetCallback(_reachability, reachabilityCallback, &ctx)) {
        SCNetworkReachabilityScheduleWithRunLoop(_reachability, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    }
}

- (void)handleReachabilityFlags:(SCNetworkReachabilityFlags)flags {
    BOOL wasReachable = self.networkReachable;
    BOOL nowReachable = isReachableFromFlags(flags);
    self.networkReachable = nowReachable;

    if (!self.isPlaying) return;

    if (!nowReachable) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
        [self.playButton setTitle:@"Waiting for Wi-Fi..." forState:UIControlStateNormal];
        [self updateAnimationState];
    } else if (!wasReachable) {
        self.reconnectAttempt = 0;
        [self startStream];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];

    [[AVAudioSession sharedInstance] setDelegate:self];
    AudioSessionAddPropertyListener(kAudioSessionProperty_AudioRouteChange, audioRouteChangeCallback, (__bridge void *)self);
    [self setupReachability];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(appWillEnterForeground) name:UIApplicationWillEnterForegroundNotification object:nil];

    BOOL isPad = (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad);
    CGFloat screenScale = [[UIScreen mainScreen] scale];
    CGFloat bgScale = isPad ? 1.0 : 2.0;
    self.gifMaxPixelSize = (isPad ? 410.0 : 280.0) * screenScale;

    UIImage *stripesRaw = [self bundleImageNamed:@"stripes" ofType:@"png"];
    UIImage *bgRaw = [self bundleImageNamed:@"bg" ofType:@"png"];

    if (stripesRaw && stripesRaw.CGImage) {
        UIImage *scaledStripes = [UIImage imageWithCGImage:stripesRaw.CGImage scale:bgScale orientation:UIImageOrientationUp];
        self.view.backgroundColor = [UIColor colorWithPatternImage:scaledStripes];
    } else if (bgRaw && bgRaw.CGImage) {
        CGFloat imgW = (CGFloat)CGImageGetWidth(bgRaw.CGImage);
        CGFloat imgH = (CGFloat)CGImageGetHeight(bgRaw.CGImage);
        CGFloat stripeStartX = (CGFloat)(int)(imgW * 0.48);
        CGRect stripeRect = CGRectMake(stripeStartX, 0, imgW - stripeStartX, imgH);
        UIImage *stripesOnly = [self cropImage:bgRaw rect:stripeRect scale:bgScale];
        self.view.backgroundColor = [UIColor colorWithPatternImage:stripesOnly];
    } else {
        self.view.backgroundColor = [UIColor colorWithRed:0.08 green:0.07 blue:0.06 alpha:1.0];
    }

    if (bgRaw && bgRaw.CGImage) {
        CGFloat imgH = (CGFloat)CGImageGetHeight(bgRaw.CGImage);
        self.topBannerHeight = imgH / bgScale;
        UIImage *scaledBanner = [UIImage imageWithCGImage:bgRaw.CGImage scale:bgScale orientation:UIImageOrientationUp];
        self.topBanner = [[UIImageView alloc] initWithImage:scaledBanner];
        self.topBanner.contentMode = UIViewContentModeTopLeft;
        self.topBanner.clipsToBounds = YES;
        self.topBanner.opaque = YES;
        [self.view addSubview:self.topBanner];
    }

    CGFloat logoMaxPx = (isPad ? 520.0 : 320.0) * screenScale;
    UIImage *logoImage = [self downsampledImageNamed:@"logo" ofType:@"png" maxPixelSize:logoMaxPx];
    self.logoView = [[UIImageView alloc] initWithImage:logoImage];
    self.logoView.contentMode = UIViewContentModeScaleAspectFit;
    [self.view addSubview:self.logoView];

    self.recordView = [[UIImageView alloc] initWithFrame:CGRectZero];
    self.recordView.contentMode = UIViewContentModeScaleAspectFit;
    [self openGifSource];
    [self renderGifFrameAtIndex:0];
    [self.view addSubview:self.recordView];

    self.trackLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.trackLabel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
    self.trackLabel.textColor = [UIColor colorWithRed:0.96 green:0.92 blue:0.82 alpha:1.0];
    self.trackLabel.font = [UIFont boldSystemFontOfSize:(isPad ? 16.0 : 13.0)];
    self.trackLabel.textAlignment = UITextAlignmentCenter;
    self.trackLabel.lineBreakMode = UILineBreakModeTailTruncation;
    self.trackLabel.layer.cornerRadius = 8.0;
    self.trackLabel.layer.masksToBounds = YES;
    self.trackLabel.hidden = YES;
    [self.view addSubview:self.trackLabel];

    self.playButton = [UIButton buttonWithType:UIButtonTypeRoundedRect];
    self.playButton.titleLabel.font = [UIFont boldSystemFontOfSize:(isPad ? 22.0 : 19.0)];
    [self.playButton setTitle:@"Play" forState:UIControlStateNormal];
    [self.playButton addTarget:self action:@selector(togglePlayback) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.playButton];

    self.volumeView = [[MPVolumeView alloc] initWithFrame:CGRectZero];
    [self.view addSubview:self.volumeView];

    self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(displayLinkTick:)];
    self.displayLink.frameInterval = 2;
    self.displayLink.paused = YES;
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [[UIApplication sharedApplication] beginReceivingRemoteControlEvents];
    [self becomeFirstResponder];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];

    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    BOOL isPad = (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad);

    if (self.topBanner) {
        self.topBanner.frame = CGRectMake(0, 0, w, self.topBannerHeight);
    }

    if (isPad) {
        BOOL compactHeight = (h < 800.0);
        CGFloat logoW = MIN(w - 60.0, 520.0);
        CGFloat logoH = compactHeight ? 125.0 : 165.0;
        CGFloat logoY = compactHeight ? 14.0 : 24.0;
        self.logoView.frame = CGRectMake((w - logoW) / 2.0, logoY, logoW, logoH);

        CGFloat volY = h - (compactHeight ? 54.0 : 65.0);
        self.volumeView.frame = CGRectMake((w - 300.0) / 2.0, volY, 300.0, 34.0);

        CGFloat playY = h - (compactHeight ? 120.0 : 135.0);
        self.playButton.frame = CGRectMake((w - 220.0) / 2.0, playY, 220.0, 54.0);

        CGFloat trackH = compactHeight ? 28.0 : 30.0;
        CGFloat trackW = MIN(w - 80.0, 520.0);
        CGFloat trackY = playY - trackH - 10.0;
        self.trackLabel.frame = CGRectMake((w - trackW) / 2.0, trackY, trackW, trackH);

        CGFloat topBound = logoY + logoH + 10.0;
        CGFloat availableH = trackY - topBound - 10.0;
        CGFloat gifSize = MIN(w - 80.0, availableH);
        if (gifSize > 410.0) gifSize = 410.0;
        if (gifSize < 220.0) gifSize = 220.0;
        CGFloat gifY = topBound + (availableH - gifSize) / 2.0;
        self.recordView.frame = CGRectMake((w - gifSize) / 2.0, gifY, gifSize, gifSize);
    } else if (w > h) {
        CGFloat margin = 14.0;
        CGFloat gifSize = MIN(h - 24.0, w * 0.44);
        self.recordView.frame = CGRectMake(margin, (h - gifSize) / 2.0, gifSize, gifSize);

        CGFloat rightX = margin + gifSize + 14.0;
        CGFloat rightW = w - rightX - margin;
        CGFloat logoH = MIN(84.0, h * 0.30);
        self.logoView.frame = CGRectMake(rightX, 10.0, rightW, logoH);

        CGFloat trackY = logoH + 16.0;
        self.trackLabel.frame = CGRectMake(rightX, trackY, rightW, 24.0);

        CGFloat btnW = MIN(190.0, rightW);
        CGFloat playY = trackY + 32.0;
        self.playButton.frame = CGRectMake(rightX + (rightW - btnW) / 2.0, playY, btnW, 42.0);

        CGFloat volW = MIN(240.0, rightW);
        CGFloat volY = MIN(h - 38.0, playY + 54.0);
        self.volumeView.frame = CGRectMake(rightX + (rightW - volW) / 2.0, volY, volW, 30.0);
    } else {
        BOOL tallPhone = (h >= 500.0);
        CGFloat logoW = w - 36.0;
        CGFloat logoH = tallPhone ? 96.0 : 80.0;
        CGFloat logoY = tallPhone ? 12.0 : 8.0;
        self.logoView.frame = CGRectMake((w - logoW) / 2.0, logoY, logoW, logoH);

        CGFloat volW = w - 44.0;
        CGFloat volY = h - (tallPhone ? 44.0 : 40.0);
        self.volumeView.frame = CGRectMake((w - volW) / 2.0, volY, volW, 30.0);

        CGFloat playH = tallPhone ? 44.0 : 42.0;
        CGFloat playY = h - (tallPhone ? 104.0 : 94.0);
        self.playButton.frame = CGRectMake((w - 190.0) / 2.0, playY, 190.0, playH);

        CGFloat trackW = w - 32.0;
        CGFloat trackY = playY - 30.0;
        self.trackLabel.frame = CGRectMake((w - trackW) / 2.0, trackY, trackW, 24.0);

        CGFloat topBound = logoY + logoH + 6.0;
        CGFloat availableH = trackY - topBound - 8.0;
        CGFloat gifSize = MIN(w - 48.0, availableH);
        if (gifSize < 140.0) gifSize = 140.0;
        CGFloat gifY = topBound + (availableH - gifSize) / 2.0;
        self.recordView.frame = CGRectMake((w - gifSize) / 2.0, gifY, gifSize, gifSize);
    }
}

- (void)updateAnimationState {
    BOOL shouldAnimate = (self.isPlaying && !self.isInBackground && self.networkReachable &&
                          self.playerItem && self.playerItem.status == AVPlayerItemStatusReadyToPlay &&
                          !self.playerItem.playbackBufferEmpty);
    if (shouldAnimate) {
        if (!_gifSource) {
            [self openGifSource];
        }
        if (self.displayLink.paused) {
            self.lastDisplayTimestamp = 0.0;
            self.displayLink.paused = NO;
        }
    } else {
        self.displayLink.paused = YES;
        self.lastDisplayTimestamp = 0.0;
    }
}

- (MPMediaItemArtwork *)nowPlayingArtwork {
    if (!self.cachedArtwork) {
        UIImage *artImage = [self bundleImageNamed:@"cover" ofType:@"png"];
        if (!artImage) {
            artImage = [self bundleImageNamed:@"Icon-72@2x" ofType:@"png"];
        }
        if (artImage) {
            self.cachedArtwork = [[MPMediaItemArtwork alloc] initWithImage:artImage];
        }
    }
    return self.cachedArtwork;
}

- (void)updateNowPlayingInfoWithRate:(double)rate {
    Class centerClass = NSClassFromString(@"MPNowPlayingInfoCenter");
    if (!centerClass) return;

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if ([self.currentTrackTitle length] > 0) {
        [info setObject:self.currentTrackTitle forKey:MPMediaItemPropertyTitle];
        [info setObject:@"Seeburg 1000" forKey:MPMediaItemPropertyArtist];
    } else {
        [info setObject:@"Seeburg 1000" forKey:MPMediaItemPropertyTitle];
        [info setObject:@"Background Music Library" forKey:MPMediaItemPropertyArtist];
    }
    [info setObject:[NSNumber numberWithDouble:rate] forKey:MPNowPlayingInfoPropertyPlaybackRate];

    MPMediaItemArtwork *artwork = [self nowPlayingArtwork];
    if (artwork) {
        [info setObject:artwork forKey:MPMediaItemPropertyArtwork];
    }

    [[centerClass defaultCenter] setNowPlayingInfo:info];
}

- (void)updateTrackDisplay:(NSString *)title {
    NSString *trimmed = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed length] > 0) {
        self.currentTrackTitle = trimmed;
        self.trackLabel.text = [NSString stringWithFormat:@"  %@  ", trimmed];
        self.trackLabel.hidden = NO;
    } else {
        self.currentTrackTitle = nil;
        self.trackLabel.text = nil;
        self.trackLabel.hidden = YES;
    }
    [self updateNowPlayingInfoWithRate:(self.isPlaying ? 1.0 : 0.0)];
}

- (void)teardownPlayer {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];

    if (self.playerItem) {
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:self.playerItem];
        [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:self.playerItem];
        [self.playerItem removeObserver:self forKeyPath:@"status" context:kPlayerItemStatusContext];
        [self.playerItem removeObserver:self forKeyPath:@"playbackBufferEmpty" context:kPlayerItemBufferEmptyContext];
        [self.playerItem removeObserver:self forKeyPath:@"playbackLikelyToKeepUp" context:kPlayerItemKeepUpContext];
        [self.playerItem removeObserver:self forKeyPath:@"timedMetadata" context:kPlayerItemTimedMetadataContext];
        self.playerItem = nil;
    }

    if (self.player) {
        [self.player pause];
        self.player = nil;
    }
}

- (void)startStream {
    [self teardownPlayer];

    self.isPlaying = YES;

    if (!self.networkReachable) {
        [self.playButton setTitle:@"Waiting for Wi-Fi..." forState:UIControlStateNormal];
        [self updateAnimationState];
        return;
    }

    [[AVAudioSession sharedInstance] setActive:YES error:nil];

    NSURL *url = [NSURL URLWithString:kStreamURL];
    self.playerItem = [AVPlayerItem playerItemWithURL:url];
    [self.playerItem addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:kPlayerItemStatusContext];
    [self.playerItem addObserver:self forKeyPath:@"playbackBufferEmpty" options:NSKeyValueObservingOptionNew context:kPlayerItemBufferEmptyContext];
    [self.playerItem addObserver:self forKeyPath:@"playbackLikelyToKeepUp" options:NSKeyValueObservingOptionNew context:kPlayerItemKeepUpContext];
    [self.playerItem addObserver:self forKeyPath:@"timedMetadata" options:NSKeyValueObservingOptionNew context:kPlayerItemTimedMetadataContext];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(streamInterruptedOrEnded:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:self.playerItem];
    [nc addObserver:self selector:@selector(streamInterruptedOrEnded:) name:AVPlayerItemDidPlayToEndTimeNotification object:self.playerItem];

    self.player = [AVPlayer playerWithPlayerItem:self.playerItem];
    [self.player play];

    [self.playButton setTitle:@"Connecting..." forState:UIControlStateNormal];
    [self updateNowPlayingInfoWithRate:1.0];
}

- (void)stopStream {
    self.isPlaying = NO;
    self.reconnectAttempt = 0;
    [self teardownPlayer];
    [self.playButton setTitle:@"Play" forState:UIControlStateNormal];
    [self updateTrackDisplay:nil];
    [self updateAnimationState];
    [[AVAudioSession sharedInstance] setActive:NO withFlags:AVAudioSessionSetActiveFlags_NotifyOthersOnDeactivation error:nil];
}

- (NSTimeInterval)nextBackoffDelay {
    static const NSTimeInterval kDelays[] = {3.0, 6.0, 15.0, 30.0};
    NSInteger idx = self.reconnectAttempt;
    if (idx < 0) idx = 0;
    if (idx > 3) idx = 3;
    self.reconnectAttempt++;
    return kDelays[idx];
}

- (void)reconnectStream {
    if (!self.isPlaying || !self.networkReachable) return;
    [self startStream];
}

- (void)scheduleReconnectWithBackoff {
    if (!self.isPlaying) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
    if (!self.networkReachable) {
        [self.playButton setTitle:@"Waiting for Wi-Fi..." forState:UIControlStateNormal];
        return;
    }
    NSTimeInterval delay = [self nextBackoffDelay];
    [self performSelector:@selector(reconnectStream) withObject:nil afterDelay:delay];
}

- (void)togglePlayback {
    if (self.isPlaying) {
        [self stopStream];
    } else {
        self.reconnectAttempt = 0;
        [self startStream];
    }
}

- (void)streamInterruptedOrEnded:(NSNotification *)note {
    if (!self.isPlaying) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isPlaying) return;
        [self.playButton setTitle:(self.networkReachable ? @"Reconnecting..." : @"Waiting for Wi-Fi...") forState:UIControlStateNormal];
        [self updateAnimationState];
        [self scheduleReconnectWithBackoff];
    });
}

- (void)handleTimedMetadata:(NSArray *)metadata {
    if (![metadata count]) return;
    NSString *foundTitle = nil;
    for (AVMetadataItem *item in metadata) {
        NSString *val = [item stringValue];
        if ([val length] == 0) continue;
        NSString *keyDesc = [NSString stringWithFormat:@"%@", item.key];
        if ([[item commonKey] isEqualToString:AVMetadataCommonKeyTitle] ||
            [keyDesc rangeOfString:@"StreamTitle"].location != NSNotFound) {
            foundTitle = val;
            break;
        }
        if (!foundTitle) {
            foundTitle = val;
        }
    }
    if ([foundTitle length] > 0) {
        [self updateTrackDisplay:foundTitle];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == kPlayerItemStatusContext) {
        AVPlayerItemStatus status = self.playerItem.status;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.isPlaying) return;
            if (status == AVPlayerItemStatusReadyToPlay) {
                self.reconnectAttempt = 0;
                [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
                [self.playButton setTitle:@"Stop" forState:UIControlStateNormal];
                [self.player play];
                [self updateAnimationState];
            } else if (status == AVPlayerItemStatusFailed) {
                [self.playButton setTitle:(self.networkReachable ? @"Reconnecting..." : @"Waiting for Wi-Fi...") forState:UIControlStateNormal];
                [self updateAnimationState];
                [self scheduleReconnectWithBackoff];
            }
        });
    } else if (context == kPlayerItemBufferEmptyContext) {
        BOOL empty = self.playerItem.playbackBufferEmpty;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.isPlaying || !empty) return;
            [self.playButton setTitle:(self.networkReachable ? @"Buffering..." : @"Waiting for Wi-Fi...") forState:UIControlStateNormal];
            [self updateAnimationState];
            [self scheduleReconnectWithBackoff];
        });
    } else if (context == kPlayerItemKeepUpContext) {
        BOOL keepUp = self.playerItem.playbackLikelyToKeepUp;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.isPlaying || !keepUp) return;
            self.reconnectAttempt = 0;
            [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(reconnectStream) object:nil];
            [self.playButton setTitle:@"Stop" forState:UIControlStateNormal];
            [self.player play];
            [self updateAnimationState];
        });
    } else if (context == kPlayerItemTimedMetadataContext) {
        NSArray *meta = [self.playerItem timedMetadata];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.isPlaying) return;
            [self handleTimedMetadata:meta];
        });
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (void)appDidEnterBackground {
    self.isInBackground = YES;
    self.displayLink.paused = YES;
    self.lastDisplayTimestamp = 0.0;
    [self closeGifSource];
}

- (void)appWillEnterForeground {
    self.isInBackground = NO;
    [self openGifSource];
    [self renderGifFrameAtIndex:self.gifCurrentFrame];
    [self updateAnimationState];
}

- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    if (self.isInBackground) {
        [self closeGifSource];
        self.cachedArtwork = nil;
    }
}

- (void)beginInterruption {
    if (self.isPlaying) {
        [self.player pause];
        self.displayLink.paused = YES;
        [self updateNowPlayingInfoWithRate:0.0];
    }
}

- (void)endInterruptionWithFlags:(NSUInteger)flags {
    if (self.isPlaying && (flags & AVAudioSessionInterruptionFlags_ShouldResume)) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        [self.player play];
        [self updateAnimationState];
        [self updateNowPlayingInfoWithRate:1.0];
    }
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (void)remoteControlReceivedWithEvent:(UIEvent *)event {
    if (event.type != UIEventTypeRemoteControl) return;
    switch (event.subtype) {
        case UIEventSubtypeRemoteControlPlay:
            if (!self.isPlaying) {
                self.reconnectAttempt = 0;
                [self startStream];
            }
            break;
        case UIEventSubtypeRemoteControlPause:
        case UIEventSubtypeRemoteControlStop:
            if (self.isPlaying) [self stopStream];
            break;
        case UIEventSubtypeRemoteControlTogglePlayPause:
            [self togglePlayback];
            break;
        default:
            break;
    }
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)interfaceOrientation {
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        return YES;
    }
    return (interfaceOrientation != UIInterfaceOrientationPortraitUpsideDown);
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (NSUInteger)supportedInterfaceOrientations {
    NSUInteger portrait = (1 << UIInterfaceOrientationPortrait);
    NSUInteger left = (1 << UIInterfaceOrientationLandscapeLeft);
    NSUInteger right = (1 << UIInterfaceOrientationLandscapeRight);
    NSUInteger upsideDown = (1 << UIInterfaceOrientationPortraitUpsideDown);
    if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad) {
        return (portrait | left | right | upsideDown);
    }
    return (portrait | left | right);
}

- (void)dealloc {
    if (_reachability) {
        SCNetworkReachabilitySetCallback(_reachability, NULL, NULL);
        SCNetworkReachabilityUnscheduleFromRunLoop(_reachability, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        CFRelease(_reachability);
        _reachability = NULL;
    }
    [self.displayLink invalidate];
    [self closeGifSource];
    AudioSessionRemovePropertyListenerWithUserData(kAudioSessionProperty_AudioRouteChange, audioRouteChangeCallback, (__bridge void *)self);
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[AVAudioSession sharedInstance] setDelegate:nil];
    [self teardownPlayer];
}

@end
