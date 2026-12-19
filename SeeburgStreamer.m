#import "SeeburgStreamer.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CFNetwork/CFNetwork.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>

#define kNumAQBufs 12
#define kAQBufSize 16384
#define kAQMaxPacketDescs 512
#define kStallTimeoutSeconds 15.0

@interface SeeburgStreamer ()
- (void)handlePropertyChange:(AudioFileStreamID)inAudioFileStream property:(AudioFileStreamPropertyID)inPropertyID flags:(UInt32 *)ioFlags;
- (void)handleAudioPackets:(const void *)inInputData numberBytes:(UInt32)inNumberBytes numberPackets:(UInt32)inNumberPackets packetDescriptions:(AudioStreamPacketDescription *)inPacketDescriptions;
- (void)handleAudioQueueOutput:(AudioQueueRef)inAQ buffer:(AudioQueueBufferRef)inBuffer;
- (void)handleReadStreamEvent:(CFStreamEventType)eventType;
- (void)checkStreamStall;
@end

static void audioFileStreamPropertyListener(void *inClientData, AudioFileStreamID inAudioFileStream, AudioFileStreamPropertyID inPropertyID, UInt32 *ioFlags) {
    [(SeeburgStreamer *)inClientData handlePropertyChange:inAudioFileStream property:inPropertyID flags:ioFlags];
}

static void audioFileStreamPacketsCallback(void *inClientData, UInt32 inNumberBytes, UInt32 inNumberPackets, const void *inInputData, AudioStreamPacketDescription *inPacketDescriptions) {
    [(SeeburgStreamer *)inClientData handleAudioPackets:inInputData numberBytes:inNumberBytes numberPackets:inNumberPackets packetDescriptions:inPacketDescriptions];
}

static void audioQueueOutputCallback(void *inClientData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    [(SeeburgStreamer *)inClientData handleAudioQueueOutput:inAQ buffer:inBuffer];
}

static void readStreamClientCallback(CFReadStreamRef stream, CFStreamEventType eventType, void *clientCallBackInfo) {
    [(SeeburgStreamer *)clientCallBackInfo handleReadStreamEvent:eventType];
}

static void watchdogTimerCallback(CFRunLoopTimerRef timer, void *info) {
    [(SeeburgStreamer *)info checkStreamStall];
}

@implementation SeeburgStreamer
@synthesize delegate = _delegate;

- (id)initWithURL:(NSURL *)url {
    self = [super init];
    if (self) {
        _url = [url retain];
        _metaBuffer = [[NSMutableData alloc] init];
        _packetDescs = calloc(kAQMaxPacketDescs, sizeof(AudioStreamPacketDescription));
        _mutexStorage = malloc(sizeof(pthread_mutex_t));
        _condStorage = malloc(sizeof(pthread_cond_t));
        pthread_mutex_init((pthread_mutex_t *)_mutexStorage, NULL);
        pthread_cond_init((pthread_cond_t *)_condStorage, NULL);
    }
    return self;
}

- (void)dealloc {
    if (_mutexStorage) {
        pthread_mutex_destroy((pthread_mutex_t *)_mutexStorage);
        free(_mutexStorage);
        _mutexStorage = NULL;
    }
    if (_condStorage) {
        pthread_cond_destroy((pthread_cond_t *)_condStorage);
        free(_condStorage);
        _condStorage = NULL;
    }
    if (_packetDescs) {
        free(_packetDescs);
        _packetDescs = NULL;
    }
    [_lastTitle release];
    [_metaBuffer release];
    [_url release];
    [super dealloc];
}

- (void)notifyStartedOnMain {
    if (!_stopping && [_delegate respondsToSelector:@selector(streamerDidStartPlaying:)]) {
        [_delegate streamerDidStartPlaying:self];
    }
}

- (void)notifyTitleOnMain:(NSString *)title {
    if (!_stopping && [_delegate respondsToSelector:@selector(streamer:didUpdateTrackTitle:)]) {
        [_delegate streamer:self didUpdateTrackTitle:title];
    }
}

- (void)notifyFailedOnMain {
    if (!_stopping && [_delegate respondsToSelector:@selector(streamerDidFail:)]) {
        [_delegate streamerDidFail:self];
    }
}

- (void)start {
    _stopping = NO;
    [self retain];
    [NSThread detachNewThreadSelector:@selector(streamThreadMain) toTarget:self withObject:nil];
}

- (void)stop {
    _stopping = YES;
    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    pthread_cond_broadcast((pthread_cond_t *)_condStorage);
    CFRunLoopRef rl = _streamRunLoop;
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
    if (rl) {
        CFRunLoopStop(rl);
    }
}

- (void)pauseOutput {
    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    AudioQueueRef aq = (AudioQueueRef)_audioQueue;
    if (aq && _started && !_stopping) {
        AudioQueuePause(aq);
    }
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
}

- (void)resumeOutput {
    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    AudioQueueRef aq = (AudioQueueRef)_audioQueue;
    if (aq && _started && !_stopping) {
        AudioQueueStart(aq, NULL);
    }
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
}

- (void)checkStreamStall {
    if (_stopping) return;
    if ((CFAbsoluteTimeGetCurrent() - _lastDataTime) >= kStallTimeoutSeconds) {
        [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
        if (_streamRunLoop) CFRunLoopStop(_streamRunLoop);
    }
}

- (void)enqueueCurrentBuffer {
    if (_stopping || !_audioQueue || _bytesFilled == 0) return;

    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    if (_stopping || !_audioQueue) {
        pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
        return;
    }

    AudioQueueRef aq = (AudioQueueRef)_audioQueue;
    AudioQueueBufferRef fillBuf = (AudioQueueBufferRef)_audioQueueBuffers[_fillBufferIndex];
    fillBuf->mAudioDataByteSize = _bytesFilled;
    _inUse[_fillBufferIndex] = YES;
    _buffersUsed++;

    OSStatus err = (_packetsFilled > 0)
        ? AudioQueueEnqueueBuffer(aq, fillBuf, _packetsFilled, (AudioStreamPacketDescription *)_packetDescs)
        : AudioQueueEnqueueBuffer(aq, fillBuf, 0, NULL);

    if (err != noErr) {
        _inUse[_fillBufferIndex] = NO;
        _buffersUsed--;
        pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
        return;
    }

    if (!_started && _buffersUsed >= 3) {
        if (AudioQueueStart(aq, NULL) == noErr) {
            _started = YES;
            [self performSelectorOnMainThread:@selector(notifyStartedOnMain) withObject:nil waitUntilDone:NO];
        }
    }

    _fillBufferIndex = (_fillBufferIndex + 1) % kNumAQBufs;
    _bytesFilled = 0;
    _packetsFilled = 0;

    while (_inUse[_fillBufferIndex] && !_stopping) {
        pthread_cond_wait((pthread_cond_t *)_condStorage, (pthread_mutex_t *)_mutexStorage);
    }
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
}

- (void)handleAudioQueueOutput:(AudioQueueRef)inAQ buffer:(AudioQueueBufferRef)inBuffer {
    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    for (int i = 0; i < kNumAQBufs; i++) {
        if (_audioQueueBuffers[i] == inBuffer) {
            _inUse[i] = NO;
            if (_buffersUsed > 0) _buffersUsed--;
            break;
        }
    }
    pthread_cond_signal((pthread_cond_t *)_condStorage);
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
}

- (void)handlePropertyChange:(AudioFileStreamID)inAudioFileStream property:(AudioFileStreamPropertyID)inPropertyID flags:(UInt32 *)ioFlags {
    if (_stopping || inPropertyID != kAudioFileStreamProperty_ReadyToProducePackets) return;

    AudioStreamBasicDescription asbd;
    UInt32 asbdSize = sizeof(asbd);
    if (AudioFileStreamGetProperty(inAudioFileStream, kAudioFileStreamProperty_DataFormat, &asbdSize, &asbd) != noErr) return;

    AudioQueueRef aq = NULL;
    if (AudioQueueNewOutput(&asbd, audioQueueOutputCallback, self, NULL, NULL, 0, &aq) != noErr || !aq) {
        [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
        if (_streamRunLoop) CFRunLoopStop(_streamRunLoop);
        return;
    }

    UInt32 cookieSize = 0;
    Boolean writable = false;
    if (AudioFileStreamGetPropertyInfo(inAudioFileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &writable) == noErr && cookieSize > 0) {
        void *cookieData = malloc(cookieSize);
        if (cookieData) {
            if (AudioFileStreamGetProperty(inAudioFileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, cookieData) == noErr) {
                AudioQueueSetProperty(aq, kAudioQueueProperty_MagicCookie, cookieData, cookieSize);
            }
            free(cookieData);
        }
    }

    for (int i = 0; i < kNumAQBufs; i++) {
        AudioQueueBufferRef buf = NULL;
        AudioQueueAllocateBuffer(aq, kAQBufSize, &buf);
        _audioQueueBuffers[i] = buf;
        _inUse[i] = NO;
    }

    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    _audioQueue = aq;
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);
}

- (void)handleAudioPackets:(const void *)inInputData numberBytes:(UInt32)inNumberBytes numberPackets:(UInt32)inNumberPackets packetDescriptions:(AudioStreamPacketDescription *)inPacketDescriptions {
    if (_stopping || !_audioQueue) return;

    if (inPacketDescriptions != NULL) {
        AudioStreamPacketDescription *descs = (AudioStreamPacketDescription *)_packetDescs;
        for (UInt32 i = 0; i < inNumberPackets; i++) {
            if (_stopping) return;
            SInt64 packetOffset = inPacketDescriptions[i].mStartOffset;
            UInt32 packetSize = inPacketDescriptions[i].mDataByteSize;
            if (packetSize == 0 || packetSize > kAQBufSize) continue;

            if ((kAQBufSize - _bytesFilled) < packetSize || _packetsFilled >= kAQMaxPacketDescs) {
                [self enqueueCurrentBuffer];
                if (_stopping) return;
            }

            AudioQueueBufferRef fillBuf = (AudioQueueBufferRef)_audioQueueBuffers[_fillBufferIndex];
            memcpy((char *)fillBuf->mAudioData + _bytesFilled, (const char *)inInputData + packetOffset, packetSize);
            descs[_packetsFilled] = inPacketDescriptions[i];
            descs[_packetsFilled].mStartOffset = _bytesFilled;
            _bytesFilled += packetSize;
            _packetsFilled++;
        }
    } else {
        UInt32 offset = 0;
        while (offset < inNumberBytes) {
            if (_stopping) return;
            UInt32 space = kAQBufSize - _bytesFilled;
            if (space == 0) {
                [self enqueueCurrentBuffer];
                if (_stopping) return;
                space = kAQBufSize;
            }
            UInt32 copyLen = (inNumberBytes - offset < space) ? (inNumberBytes - offset) : space;
            AudioQueueBufferRef fillBuf = (AudioQueueBufferRef)_audioQueueBuffers[_fillBufferIndex];
            memcpy((char *)fillBuf->mAudioData + _bytesFilled, (const char *)inInputData + offset, copyLen);
            _bytesFilled += copyLen;
            offset += copyLen;
            if (_bytesFilled >= kAQBufSize) [self enqueueCurrentBuffer];
        }
    }
}

- (void)parseIcyMetadata:(NSData *)data {
    if ([data length] == 0) return;
    NSString *metaStr = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
    if (!metaStr) metaStr = [[[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] autorelease];
    if (!metaStr) return;

    NSRange startRange = [metaStr rangeOfString:@"StreamTitle='"];
    if (startRange.location == NSNotFound) return;
    NSUInteger titleStart = startRange.location + startRange.length;
    NSRange endRange = [metaStr rangeOfString:@"';" options:0 range:NSMakeRange(titleStart, [metaStr length] - titleStart)];
    if (endRange.location == NSNotFound) return;

    NSString *title = [[metaStr substringWithRange:NSMakeRange(titleStart, endRange.location - titleStart)]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([title length] > 0 && ![title isEqualToString:_lastTitle]) {
        [_lastTitle release];
        _lastTitle = [title copy];
        [self performSelectorOnMainThread:@selector(notifyTitleOnMain:) withObject:_lastTitle waitUntilDone:NO];
    }
}

- (void)handleReadStreamEvent:(CFStreamEventType)eventType {
    if (_stopping) {
        if (_streamRunLoop) CFRunLoopStop(_streamRunLoop);
        return;
    }

    if (eventType == kCFStreamEventHasBytesAvailable) {
        if (!_headersParsed) {
            _headersParsed = YES;
            AudioFileTypeID hint = kAudioFileMP3Type;
            CFHTTPMessageRef response = (CFHTTPMessageRef)CFReadStreamCopyProperty(_readStream, kCFStreamPropertyHTTPResponseHeader);
            if (response) {
                NSDictionary *headers = (NSDictionary *)CFHTTPMessageCopyAllHeaderFields(response);
                if (headers) {
                    for (NSString *key in headers) {
                        NSString *lower = [key lowercaseString];
                        if ([lower isEqualToString:@"icy-metaint"]) {
                            _icyMetaInterval = [[headers objectForKey:key] intValue];
                            _icyBytesUntilMeta = _icyMetaInterval;
                        } else if ([lower isEqualToString:@"content-type"]) {
                            NSString *ct = [[headers objectForKey:key] lowercaseString];
                            if ([ct rangeOfString:@"aac"].location != NSNotFound) hint = kAudioFileAAC_ADTSType;
                            else if ([ct rangeOfString:@"mpeg"].location != NSNotFound) hint = kAudioFileMP3Type;
                            else hint = 0;
                        }
                    }
                    [headers release];
                }
                CFRelease(response);
            }
            AudioFileStreamID afs = NULL;
            if (AudioFileStreamOpen(self, audioFileStreamPropertyListener, audioFileStreamPacketsCallback, hint, &afs) == noErr) {
                _audioFileStream = afs;
            } else {
                [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
                if (_streamRunLoop) CFRunLoopStop(_streamRunLoop);
                return;
            }
        }

        uint8_t buf[4096];
        CFIndex bytesRead = CFReadStreamRead(_readStream, buf, sizeof(buf));
        if (bytesRead <= 0) {
            if (bytesRead < 0) [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
            if (_streamRunLoop) CFRunLoopStop(_streamRunLoop);
            return;
        }

        _lastDataTime = CFAbsoluteTimeGetCurrent();

        if (_icyMetaInterval <= 0) {
            AudioFileStreamParseBytes((AudioFileStreamID)_audioFileStream, (UInt32)bytesRead, buf, 0);
        } else {
            CFIndex offset = 0;
            while (offset < bytesRead && !_stopping) {
                if (_readingMetaLen) {
                    int metaLen = (int)buf[offset++] * 16;
                    _readingMetaLen = NO;
                    if (metaLen > 0) {
                        [_metaBuffer setLength:0];
                        _icyMetaRemaining = metaLen;
                    } else {
                        _icyBytesUntilMeta = _icyMetaInterval;
                    }
                } else if (_icyMetaRemaining > 0) {
                    int remainInBuf = (int)(bytesRead - offset);
                    int take = (remainInBuf < _icyMetaRemaining) ? remainInBuf : _icyMetaRemaining;
                    [_metaBuffer appendBytes:(buf + offset) length:take];
                    offset += take;
                    _icyMetaRemaining -= take;
                    if (_icyMetaRemaining == 0) {
                        [self parseIcyMetadata:_metaBuffer];
                        [_metaBuffer setLength:0];
                        _icyBytesUntilMeta = _icyMetaInterval;
                    }
                } else {
                    int remainInBuf = (int)(bytesRead - offset);
                    int take = (remainInBuf < _icyBytesUntilMeta) ? remainInBuf : _icyBytesUntilMeta;
                    AudioFileStreamParseBytes((AudioFileStreamID)_audioFileStream, (UInt32)take, buf + offset, 0);
                    offset += take;
                    _icyBytesUntilMeta -= take;
                    if (_icyBytesUntilMeta == 0) _readingMetaLen = YES;
                }
            }
        }
    } else if (eventType == kCFStreamEventErrorOccurred || eventType == kCFStreamEventEndEncountered) {
        if (!_stopping) [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
        if (_streamRunLoop) CFRunLoopStop(_streamRunLoop);
    }
}

- (void)streamThreadMain {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];

    CFHTTPMessageRef request = CFHTTPMessageCreateRequest(kCFAllocatorDefault, CFSTR("GET"), (CFURLRef)_url, kCFHTTPVersion1_1);
    if (request) {
        CFHTTPMessageSetHeaderFieldValue(request, CFSTR("Icy-MetaData"), CFSTR("1"));
        CFHTTPMessageSetHeaderFieldValue(request, CFSTR("User-Agent"), CFSTR("Seeburg1000-iOS3/1.0"));
        _readStream = CFReadStreamCreateForHTTPRequest(kCFAllocatorDefault, request);
        CFRelease(request);
    }

    if (!_readStream) {
        [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
        [pool release];
        [self release];
        return;
    }

    CFReadStreamSetProperty(_readStream, kCFStreamPropertyHTTPShouldAutoredirect, kCFBooleanTrue);

    CFStreamClientContext ctx = {0, self, NULL, NULL, NULL};
    CFOptionFlags events = kCFStreamEventHasBytesAvailable | kCFStreamEventErrorOccurred | kCFStreamEventEndEncountered;
    CFReadStreamSetClient(_readStream, events, readStreamClientCallback, &ctx);

    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    _streamRunLoop = CFRunLoopGetCurrent();
    BOOL alreadyStopping = _stopping;
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);

    if (!alreadyStopping) {
        _lastDataTime = CFAbsoluteTimeGetCurrent();
        CFRunLoopTimerContext tctx = {0, self, NULL, NULL, NULL};
        _watchdogTimer = CFRunLoopTimerCreate(kCFAllocatorDefault, _lastDataTime + 5.0, 5.0, 0, 0, watchdogTimerCallback, &tctx);
        if (_watchdogTimer) {
            CFRunLoopAddTimer(_streamRunLoop, _watchdogTimer, kCFRunLoopDefaultMode);
        }

        CFReadStreamScheduleWithRunLoop(_readStream, _streamRunLoop, kCFRunLoopDefaultMode);
        if (CFReadStreamOpen(_readStream)) {
            CFRunLoopRun();
        } else {
            [self performSelectorOnMainThread:@selector(notifyFailedOnMain) withObject:nil waitUntilDone:NO];
        }
    }

    pthread_mutex_lock((pthread_mutex_t *)_mutexStorage);
    _stopping = YES;
    _streamRunLoop = NULL;
    AudioQueueRef aq = (AudioQueueRef)_audioQueue;
    _audioQueue = NULL;
    pthread_cond_broadcast((pthread_cond_t *)_condStorage);
    pthread_mutex_unlock((pthread_mutex_t *)_mutexStorage);

    if (_watchdogTimer) {
        CFRunLoopTimerInvalidate(_watchdogTimer);
        CFRelease(_watchdogTimer);
        _watchdogTimer = NULL;
    }

    if (_readStream) {
        CFReadStreamSetClient(_readStream, 0, NULL, NULL);
        CFReadStreamUnscheduleFromRunLoop(_readStream, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        CFReadStreamClose(_readStream);
        CFRelease(_readStream);
        _readStream = NULL;
    }

    if (aq) {
        AudioQueueStop(aq, true);
        AudioQueueDispose(aq, true);
    }

    if (_audioFileStream) {
        AudioFileStreamClose((AudioFileStreamID)_audioFileStream);
        _audioFileStream = NULL;
    }

    [pool release];
    [self release];
}

@end
