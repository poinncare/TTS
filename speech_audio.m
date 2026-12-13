#import "speech_audio.h"
#import <AudioToolbox/AudioToolbox.h>

enum { BufferCount = 4, BufferCapacity = 8192, PacketCapacity = 256 };
// Edge's 48 kbps MP3 uses about 6000 bytes per second.
static const UInt32 StartBufferBytes = 2304;

@interface TTSPacketBatch : NSObject
@property (nonatomic, strong) NSData *audio;
@property (nonatomic, strong) NSData *descriptions;
@end

@implementation TTSPacketBatch
@end

@interface TTSSpeechAudio ()
@property (nonatomic, readwrite, getter=isPlaying) BOOL playing;
- (void)collectPackets:(UInt32)size count:(UInt32)count bytes:(const void *)bytes
          descriptions:(const AudioStreamPacketDescription *)descriptions;
@end

static void StreamProperty(void *context, AudioFileStreamID stream, AudioFileStreamPropertyID property,
                           AudioFileStreamPropertyFlags *flags) {
    if (property == kAudioFileStreamProperty_DataFormat) {
        *flags |= kAudioFileStreamPropertyFlag_CacheProperty;
    }
}

static void StreamPackets(void *context, UInt32 size, UInt32 count, const void *bytes,
                          AudioStreamPacketDescription *descriptions) {
    TTSSpeechAudio *audio = (__bridge TTSSpeechAudio *)context;
    [audio collectPackets:size count:count bytes:bytes descriptions:descriptions];
}

@implementation TTSSpeechAudio {
    AudioFileStreamID _stream;
    AudioQueueRef _queue;
    AudioQueueBufferRef _available[BufferCount];
    UInt32 _availableCount;
    NSUInteger _bufferedBytes;
    NSMutableArray<TTSPacketBatch *> *_pending;
    BOOL _inputFinished;
    BOOL _draining;
    BOOL _completionScheduled;
    BOOL _cancelled;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    if (AudioFileStreamOpen((__bridge void *)self, StreamProperty, StreamPackets, kAudioFileMP3Type, &_stream) != noErr) {
        return nil;
    }
    _pending = [NSMutableArray array];
    return self;
}

- (void)appendData:(NSData *)data {
    if (_completionScheduled || _cancelled || _inputFinished || !data.length) return;
    if (AudioFileStreamParseBytes(_stream, (UInt32)data.length, data.bytes, 0) != noErr) {
        [self complete:NO];
        return;
    }
    [self pump];
}

- (void)finishInput {
    if (_completionScheduled || _cancelled || _inputFinished) return;
    if (AudioFileStreamParseBytes(_stream, 0, NULL, 0) != noErr) {
        [self complete:NO];
        return;
    }
    _inputFinished = YES;
    [self pump];
}

- (void)collectPackets:(UInt32)size count:(UInt32)count bytes:(const void *)bytes
          descriptions:(const AudioStreamPacketDescription *)descriptions {
    if (!size || !count) return;
    TTSPacketBatch *batch = [TTSPacketBatch new];
    batch.audio = [NSData dataWithBytes:bytes length:size];
    if (descriptions) batch.descriptions = [NSData dataWithBytes:descriptions length:count * sizeof(*descriptions)];
    [_pending addObject:batch];
}

- (BOOL)prepareQueue {
    AudioStreamBasicDescription format = {0};
    UInt32 size = sizeof(format);
    if (AudioFileStreamGetProperty(_stream, kAudioFileStreamProperty_DataFormat, &size, &format) != noErr) return NO;
    __weak TTSSpeechAudio *weakSelf = self;
    dispatch_queue_t callbacks = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    if (AudioQueueNewOutputWithDispatchQueue(&_queue, &format, 0, callbacks,
            ^(AudioQueueRef queue, AudioQueueBufferRef buffer) {
                dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf recycleBuffer:buffer]; });
            }) != noErr) {
        return NO;
    }
    for (UInt32 i = 0; i < BufferCount; i++) {
        if (AudioQueueAllocateBufferWithPacketDescriptions(_queue, BufferCapacity, PacketCapacity, &_available[i]) != noErr) {
            return NO;
        }
        _availableCount++;
    }
    return YES;
}

- (void)recycleBuffer:(AudioQueueBufferRef)buffer {
    if (_cancelled || _completionScheduled) return;
    _available[_availableCount++] = buffer;
    [self pump];
}

- (void)pump {
    if (_cancelled || _completionScheduled || _draining) return;
    if (!_queue) {
        if (!_pending.count) {
            if (_inputFinished) [self complete:NO];
            return;
        }
        if (![self prepareQueue]) {
            [self complete:NO];
            return;
        }
    }

    while (_availableCount && _pending.count) {
        TTSPacketBatch *batch = _pending.firstObject;
        AudioQueueBufferRef buffer = _available[--_availableCount];
        NSUInteger count = batch.descriptions.length / sizeof(AudioStreamPacketDescription);
        if (batch.audio.length > buffer->mAudioDataBytesCapacity || count > buffer->mPacketDescriptionCapacity) {
            [self complete:NO];
            return;
        }
        [batch.audio getBytes:buffer->mAudioData length:batch.audio.length];
        buffer->mAudioDataByteSize = (UInt32)batch.audio.length;
        [batch.descriptions getBytes:buffer->mPacketDescriptions length:batch.descriptions.length];
        buffer->mPacketDescriptionCount = (UInt32)count;
        if (AudioQueueEnqueueBuffer(_queue, buffer, 0, NULL) != noErr) {
            [self complete:NO];
            return;
        }
        _bufferedBytes += batch.audio.length;
        [_pending removeObjectAtIndex:0];
    }

    if (!self.playing && (_bufferedBytes >= StartBufferBytes || !_availableCount || _inputFinished)) {
        if (AudioQueueStart(_queue, NULL) != noErr) {
            [self complete:NO];
            return;
        }
        self.playing = YES;
        if (self.didStart) self.didStart();
    }
    if (_inputFinished && !_pending.count) {
        _draining = YES;
        if (AudioQueueStop(_queue, false) != noErr) {
            [self complete:NO];
            return;
        }
        [self waitForDrain];
    }
}

- (void)waitForDrain {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self->_cancelled || self->_completionScheduled) return;
        UInt32 running = 0;
        UInt32 size = sizeof(running);
        if (AudioQueueGetProperty(self->_queue, kAudioQueueProperty_IsRunning, &running, &size) != noErr) {
            [self complete:NO];
        } else if (running) {
            [self waitForDrain];
        } else {
            [self complete:YES];
        }
    });
}

- (void)complete:(BOOL)success {
    if (_completionScheduled) return;
    _completionScheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_cancelled) return;
        void (^completion)(BOOL) = self.didFinish;
        [self cancel];
        if (completion) completion(success);
    });
}

- (void)cancel {
    _cancelled = YES;
    self.playing = NO;
    self.didStart = nil;
    self.didFinish = nil;
    [_pending removeAllObjects];
    if (_stream) AudioFileStreamClose(_stream);
    _stream = NULL;
    if (_queue) AudioQueueDispose(_queue, true);
    _queue = NULL;
}

- (void)dealloc {
    if (_stream) AudioFileStreamClose(_stream);
    if (_queue) AudioQueueDispose(_queue, true);
}
@end
