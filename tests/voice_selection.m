#define main TTSApplicationMain
#import "../main.m"
#undef main

@interface SelectionTestApp : TTSApp
@property NSUInteger previews;
@end
@implementation SelectionTestApp
- (void)loadVoicesShowingErrors:(BOOL)showErrors {}
- (void)speak:(NSString *)text emptyMessage:(NSString *)message { self.previews++; }
@end

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        id previous = [defaults objectForKey:VoicePreference];
        [defaults setObject:@"oldVoice" forKey:VoicePreference];
        SelectionTestApp *app = [SelectionTestApp new];
        app.voices = @[@{@"voice_id": @"oldVoice", @"name": @"Old"}, @{@"voice_id": @"newVoice", @"name": @"New"}];
        [app showVoiceWindow:nil];
        [app.voicePicker selectItemAtIndex:1];
        BOOL ok = [app.selectedVoice isEqualToString:@"newVoice"] && app.previews == 1;
        if (previous) [defaults setObject:previous forKey:VoicePreference]; else [defaults removeObjectForKey:VoicePreference];
        [app.voiceWindow close];
        if (!ok) { NSLog(@"Changing the selection must save and preview the new voice"); return 1; }
        NSLog(@"Voice selection check passed");
    }
    return 0;
}
