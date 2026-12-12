#define main TTSApplicationMain
#import "../main.m"
#undef main

@interface QuotaResponse : NSURLProtocol
@end

@implementation QuotaResponse
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }

- (void)startLoading {
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:401 HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
    NSString *body = @"{\"detail\":{\"status\":\"quota_exceeded\",\"message\":\"This request exceeds your quota.\"}}";
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:[body dataUsingEncoding:NSUTF8StringEncoding]];
    [self.client URLProtocolDidFinishLoading:self];
}

- (void)stopLoading {}
@end

@interface QuotaTestApp : TTSApp
@property (nonatomic, copy) NSString *localText;
@end

@implementation QuotaTestApp
- (void)speakLocally:(NSString *)text { self.localText = text; }
@end

int main(void) {
    @autoreleasepool {
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://api.elevenlabs.io"]
            statusCode:401 HTTPVersion:@"HTTP/1.1" headerFields:nil];
        BOOL quotaExceeded = NO;
        NSData *quotaMessage = [@"{\"detail\":{\"message\":\"This request exceeds your quota of 10000. You have 187 credits remaining, while 516 credits are required for this request.\"}}"
            dataUsingEncoding:NSUTF8StringEncoding];
        RequestError(response, nil, quotaMessage, &quotaExceeded);
        if (!quotaExceeded) { NSLog(@"The quota message must trigger local playback"); return 1; }
        NSData *invalidKey = [@"{\"detail\":{\"status\":\"invalid_api_key\",\"message\":\"Invalid API key\"}}"
            dataUsingEncoding:NSUTF8StringEncoding];
        RequestError(response, nil, invalidKey, &quotaExceeded);
        if (quotaExceeded) { NSLog(@"An invalid key must remain an authentication error"); return 1; }

        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.protocolClasses = @[QuotaResponse.class];
        QuotaTestApp *app = [QuotaTestApp new];
        app.session = [NSURLSession sessionWithConfiguration:config];
        NSString *text = @"Проверка озвучивания.";
        [app requestSpeech:text voice:DefaultVoice key:@"test" generation:0 retried:NO];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
        while (!app.localText && deadline.timeIntervalSinceNow > 0) {
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        [app.session invalidateAndCancel];
        if (![app.localText isEqualToString:text] || app.speech) {
            NSLog(@"A quota rejection must send the original text to local playback");
            return 1;
        }
        NSLog(@"Quota fallback checks passed");
    }
    return 0;
}
