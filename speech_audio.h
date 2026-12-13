#import <Foundation/Foundation.h>

// Feed MP3 data and control playback on the main queue.
@interface TTSSpeechAudio : NSObject
@property (nonatomic, readonly, getter=isPlaying) BOOL playing;
@property (nonatomic, copy) void (^didStart)(void);
@property (nonatomic, copy) void (^didFinish)(BOOL success);
- (void)appendData:(NSData *)data;
- (void)finishInput;
- (void)cancel;
@end
