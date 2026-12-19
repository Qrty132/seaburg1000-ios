#import <Foundation/Foundation.h>

@class SeeburgStreamer;

@protocol SeeburgStreamerDelegate <NSObject>
@optional
- (void)streamerDidStartPlaying:(SeeburgStreamer *)streamer;
- (void)streamer:(SeeburgStreamer *)streamer didUpdateTrackTitle:(NSString *)title;
- (void)streamerDidFail:(SeeburgStreamer *)streamer;
@end

@interface SeeburgStreamer : NSObject {
    NSURL *_url;
    id<SeeburgStreamerDelegate> _delegate;
    volatile BOOL _stopping;
    BOOL _started;
    BOOL _headersParsed;
    BOOL _readingMetaLen;
    int _icyMetaInterval;
    int _icyBytesUntilMeta;
    int _icyMetaRemaining;
    NSMutableData *_metaBuffer;
    NSString *_lastTitle;
    CFReadStreamRef _readStream;
    CFRunLoopRef _streamRunLoop;
    CFRunLoopTimerRef _watchdogTimer;
    CFAbsoluteTime _lastDataTime;
    void *_audioFileStream;
    void *_audioQueue;
    void *_audioQueueBuffers[12];
    BOOL _inUse[12];
    int _fillBufferIndex;
    int _buffersUsed;
    UInt32 _bytesFilled;
    UInt32 _packetsFilled;
    void *_packetDescs;
    void *_mutexStorage;
    void *_condStorage;
}
@property (nonatomic, assign) id<SeeburgStreamerDelegate> delegate;

- (id)initWithURL:(NSURL *)url;
- (void)start;
- (void)stop;
- (void)pauseOutput;
- (void)resumeOutput;
@end
