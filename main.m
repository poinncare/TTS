#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <Vision/Vision.h>
#import "speech_audio.h"
#include <fcntl.h>

static NSString *const ShortcutPreference = @"selectionShortcut";
static const UInt32 ShortcutModifierMask = controlKey | optionKey | shiftKey | cmdKey;
static const EventHotKeyID SelectionHotKeyID = {0x54545321, 1};

static NSString *ShortcutTitle(UInt32 keyCode, UInt32 modifiers) {
    NSString *key;
    switch (keyCode) {
        case kVK_Space: key = @"Пробел"; break;
        case kVK_Return: key = @"↩"; break;
        case kVK_Tab: key = @"⇥"; break;
        case kVK_Delete: key = @"⌫"; break;
        case kVK_ForwardDelete: key = @"⌦"; break;
        case kVK_LeftArrow: key = @"←"; break;
        case kVK_RightArrow: key = @"→"; break;
        case kVK_UpArrow: key = @"↑"; break;
        case kVK_DownArrow: key = @"↓"; break;
        case kVK_Home: key = @"↖"; break;
        case kVK_End: key = @"↘"; break;
        case kVK_PageUp: key = @"⇞"; break;
        case kVK_PageDown: key = @"⇟"; break;
        default: break;
    }
    NSDictionary *functionKeys = @{
        @(kVK_F1): @"F1", @(kVK_F2): @"F2", @(kVK_F3): @"F3", @(kVK_F4): @"F4",
        @(kVK_F5): @"F5", @(kVK_F6): @"F6", @(kVK_F7): @"F7", @(kVK_F8): @"F8",
        @(kVK_F9): @"F9", @(kVK_F10): @"F10", @(kVK_F11): @"F11", @(kVK_F12): @"F12",
        @(kVK_F13): @"F13", @(kVK_F14): @"F14", @(kVK_F15): @"F15", @(kVK_F16): @"F16",
        @(kVK_F17): @"F17", @(kVK_F18): @"F18", @(kVK_F19): @"F19", @(kVK_F20): @"F20"
    };
    key = key ?: functionKeys[@(keyCode)];
    if (!key) {
        TISInputSourceRef source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource();
        CFDataRef data = source ? TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) : NULL;
        if (data) {
            UniChar characters[8];
            UniCharCount length = 0;
            UInt32 deadKey = 0;
            OSStatus result = UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(data),
                (UInt16)keyCode, kUCKeyActionDown, 0, LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask,
                &deadKey, 8, &length, characters);
            if (result == noErr && length > 0) {
                key = [[NSString stringWithCharacters:characters length:length] uppercaseString];
            }
        }
        if (source) CFRelease(source);
    }
    NSMutableString *title = [NSMutableString string];
    if (modifiers & controlKey) [title appendString:@"⌃"];
    if (modifiers & optionKey) [title appendString:@"⌥"];
    if (modifiers & shiftKey) [title appendString:@"⇧"];
    if (modifiers & cmdKey) [title appendString:@"⌘"];
    [title appendString:key ?: [NSString stringWithFormat:@"Клавиша %u", (unsigned)keyCode]];
    return title;
}

static id AccessibilityValue(AXUIElementRef element, CFStringRef attribute) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, attribute, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static NSString *SelectedText(pid_t pid, BOOL *secureField) {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.25f);
    id focused = AccessibilityValue(app, kAXFocusedUIElementAttribute);
    CFRelease(app);
    if (!focused || CFGetTypeID((__bridge CFTypeRef)focused) != AXUIElementGetTypeID()) return nil;
    AXUIElementRef element = (__bridge AXUIElementRef)focused;
    AXUIElementSetMessagingTimeout(element, 0.25f);
    *secureField = [AccessibilityValue(element, kAXSubroleAttribute) isEqual:(__bridge NSString *)kAXSecureTextFieldSubrole];
    if (*secureField) return nil;
    id text = AccessibilityValue(element, kAXSelectedTextAttribute);
    return [text isKindOfClass:NSString.class] ? text : nil;
}

static NSArray<NSPasteboardItem *> *SnapshotPasteboard(NSPasteboard *board) {
    NSMutableArray *snapshot = [NSMutableArray array];
    for (NSPasteboardItem *item in board.pasteboardItems) {
        NSPasteboardItem *copy = [NSPasteboardItem new];
        for (NSPasteboardType type in item.types) {
            NSData *data = [item dataForType:type];
            if (!data || ![copy setData:data forType:type]) return nil;
        }
        [snapshot addObject:copy];
    }
    return snapshot;
}

static NSString *PasteboardText(NSPasteboard *board) {
    NSString *text = [board stringForType:NSPasteboardTypeString];
    if (text.length) return text;
    NSData *rtf = [board dataForType:NSPasteboardTypeRTF];
    return rtf ? [[[NSAttributedString alloc] initWithRTF:rtf documentAttributes:NULL] string] : nil;
}

static BOOL PostCopy(pid_t pid) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, kVK_ANSI_C, true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, kVK_ANSI_C, false);
    if (down && up) {
        CGEventSetFlags(down, kCGEventFlagMaskCommand);
        CGEventSetFlags(up, kCGEventFlagMaskCommand);
        CGEventPostToPid(pid, down);
        CGEventPostToPid(pid, up);
    }
    BOOL posted = down && up;
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    return posted;
}

@interface TTSApp : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *status;
@property (nonatomic, strong) NSWindow *voiceWindow;
@property (nonatomic, strong) NSButton *stopButton;
@property (nonatomic, strong) NSTextField *shortcutHint;
@property (nonatomic, strong) NSButton *shortcutButton;
@property (nonatomic, strong) id shortcutMonitor;
@property (nonatomic, strong) NSTask *speech;
@property (nonatomic, strong) TTSSpeechAudio *player;
@property BOOL readingSelection;
@property NSUInteger generation;
@property EventHotKeyRef selectionHotKey;
@property EventHandlerRef hotKeyHandler;
@property UInt32 shortcutKeyCode;
@property UInt32 shortcutModifiers;
- (void)readFrontmostSelection;
@end

static OSStatus HandleSelectionHotKey(EventHandlerCallRef next, EventRef event, void *context) {
    EventHotKeyID hotKey;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                          sizeof(hotKey), NULL, &hotKey) != noErr ||
        hotKey.signature != SelectionHotKeyID.signature || hotKey.id != SelectionHotKeyID.id) {
        return eventNotHandledErr;
    }
    TTSApp *app = (__bridge TTSApp *)context;
    if (app.shortcutMonitor || NSApp.isActive) return noErr;
    dispatch_async(dispatch_get_main_queue(), ^{ [app readFrontmostSelection]; });
    return noErr;
}

@implementation TTSApp

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [NSMenu new];
    menu.delegate = self;
    menu.autoenablesItems = NO;
    [self menuNeedsUpdate:menu];
    self.status.menu = menu;
    [self updateStatus];

    NSApp.servicesProvider = self;
    NSUpdateDynamicServices();
    NSDictionary *savedShortcut = [NSUserDefaults.standardUserDefaults dictionaryForKey:ShortcutPreference];
    NSNumber *keyCode = savedShortcut[@"keyCode"];
    NSNumber *modifiers = savedShortcut[@"modifiers"];
    self.shortcutKeyCode = kVK_ANSI_R;
    self.shortcutModifiers = controlKey | shiftKey;
    if ([keyCode isKindOfClass:NSNumber.class] && [modifiers isKindOfClass:NSNumber.class] &&
        keyCode.integerValue >= 0 && keyCode.integerValue <= 126 &&
        (modifiers.unsignedIntValue & (controlKey | cmdKey | optionKey))) {
        self.shortcutKeyCode = keyCode.unsignedIntValue;
        self.shortcutModifiers = modifiers.unsignedIntValue & ShortcutModifierMask;
    }
    EventTypeSpec hotKeyEvent = {kEventClassKeyboard, kEventHotKeyReleased};
    EventHandlerRef handler = NULL;
    if (InstallEventHandler(GetApplicationEventTarget(), HandleSelectionHotKey, 1, &hotKeyEvent,
                            (__bridge void *)self, &handler) == noErr) {
        self.hotKeyHandler = handler;
        [self registerSelectionShortcut];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self stop:nil];
    if (self.shortcutMonitor) [NSEvent removeMonitor:self.shortcutMonitor];
    if (self.selectionHotKey) UnregisterEventHotKey(self.selectionHotKey);
    if (self.hotKeyHandler) RemoveEventHandler(self.hotKeyHandler);
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    [self updateShortcutHint];
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    [self cancelShortcutRecording];
}

- (void)windowWillClose:(NSNotification *)notification {
    [self cancelShortcutRecording];
}

- (BOOL)applicationOpenUntitledFile:(NSApplication *)sender {
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--background"]) return YES;
    dispatch_async(dispatch_get_main_queue(), ^{ [self showVoiceWindow:nil]; });
    return YES;
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    [self showVoiceWindow:nil];
    return NO;
}

- (void)showVoiceWindow:(id)sender {
    if (!self.voiceWindow) {
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable;
        self.voiceWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 490, 205)
                                                      styleMask:style backing:NSBackingStoreBuffered defer:NO];
        self.voiceWindow.title = @"Настройки TTS";
        self.voiceWindow.releasedWhenClosed = NO;
        self.voiceWindow.delegate = self;
        [self.voiceWindow center];

        NSTextField *label = [NSTextField labelWithString:@"Голос Ava (Microsoft Edge)"];
        NSButton *preview = [NSButton buttonWithTitle:@"Прослушать" target:self action:@selector(previewVoice:)];
        NSStackView *voiceRow = [NSStackView stackViewWithViews:@[label, preview]];
        voiceRow.alignment = NSLayoutAttributeFirstBaseline;

        NSTextField *shortcutLabel = [NSTextField labelWithString:@"Сочетание"];
        self.shortcutButton = [NSButton buttonWithTitle:@"" target:self action:@selector(recordShortcut:)];
        self.shortcutButton.accessibilityLabel = @"Изменить сочетание клавиш";
        self.shortcutButton.toolTip = @"Нажми и введи новое сочетание. Esc — отмена.";
        NSStackView *shortcutRow = [NSStackView stackViewWithViews:@[shortcutLabel, self.shortcutButton]];
        shortcutRow.alignment = NSLayoutAttributeFirstBaseline;

        NSButton *clipboard = [NSButton buttonWithTitle:@"Озвучить из буфера" target:self action:@selector(speakClipboard:)];
        self.stopButton = [NSButton buttonWithTitle:@"Остановить" target:self action:@selector(stop:)];
        NSStackView *buttons = [NSStackView stackViewWithViews:@[clipboard, self.stopButton]];

        self.shortcutHint = [NSTextField wrappingLabelWithString:@""];
        self.shortcutHint.textColor = NSColor.secondaryLabelColor;
        NSStackView *content = [NSStackView stackViewWithViews:@[voiceRow, shortcutRow, buttons, self.shortcutHint]];
        content.orientation = NSUserInterfaceLayoutOrientationVertical;
        content.alignment = NSLayoutAttributeLeading;
        content.spacing = 12;
        content.translatesAutoresizingMaskIntoConstraints = NO;
        NSView *view = self.voiceWindow.contentView;
        [view addSubview:content];
        [NSLayoutConstraint activateConstraints:@[
            [content.topAnchor constraintEqualToAnchor:view.topAnchor constant:18],
            [content.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:20],
            [content.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-20],
            [self.shortcutHint.widthAnchor constraintEqualToAnchor:content.widthAnchor]
        ]];
    }
    [self updateStatus];
    [self updateShortcutHint];
    [NSApp activate];
    [self.voiceWindow makeKeyAndOrderFront:nil];
}

- (void)updateShortcutHint {
    if (self.shortcutMonitor) return;
    NSString *title = ShortcutTitle(self.shortcutKeyCode, self.shortcutModifiers);
    self.shortcutButton.title = title;
    self.shortcutHint.stringValue = self.selectionHotKey
        ? [NSString stringWithFormat:@"Выдели текст и нажми %@. Для смены сочетания нажми кнопку выше.", title]
        : @"Не удалось включить сочетание. Нажми кнопку выше и выбери другое.";
}

- (BOOL)registerSelectionShortcut {
    if (self.selectionHotKey) return YES;
    if (!self.hotKeyHandler) return NO;
    EventHotKeyRef hotKey = NULL;
    OSStatus result = RegisterEventHotKey(self.shortcutKeyCode, self.shortcutModifiers, SelectionHotKeyID,
        GetApplicationEventTarget(), kEventHotKeyExclusive, &hotKey);
    if (result == noErr) self.selectionHotKey = hotKey;
    [self updateShortcutHint];
    return result == noErr;
}

- (void)cancelShortcutRecording {
    if (!self.shortcutMonitor) return;
    [NSEvent removeMonitor:self.shortcutMonitor];
    self.shortcutMonitor = nil;
    [self registerSelectionShortcut];
    [self updateShortcutHint];
}

- (void)recordShortcut:(id)sender {
    if (self.shortcutMonitor) {
        [self cancelShortcutRecording];
        return;
    }
    if (self.selectionHotKey) {
        UnregisterEventHotKey(self.selectionHotKey);
        self.selectionHotKey = NULL;
    }
    self.shortcutButton.title = @"Нажми сочетание…";
    self.shortcutHint.stringValue = @"Удерживай ⌘, ⌃ или ⌥ и нажми клавишу. Esc — отмена.";
    __weak TTSApp *weakSelf = self;
    self.shortcutMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
        handler:^NSEvent *(NSEvent *event) {
        TTSApp *app = weakSelf;
        if (!app) return event;
        if (event.keyCode == kVK_Escape) {
            [app cancelShortcutRecording];
            return nil;
        }
        if (event.isARepeat) return nil;
        UInt32 modifiers = 0;
        if (event.modifierFlags & NSEventModifierFlagControl) modifiers |= controlKey;
        if (event.modifierFlags & NSEventModifierFlagCommand) modifiers |= cmdKey;
        if (event.modifierFlags & NSEventModifierFlagOption) modifiers |= optionKey;
        if (event.modifierFlags & NSEventModifierFlagShift) modifiers |= shiftKey;
        if (!(modifiers & (controlKey | cmdKey | optionKey))) {
            app.shortcutHint.stringValue = @"Добавь ⌘, ⌃ или ⌥ к выбранной клавише. Esc — отмена.";
            return nil;
        }
        EventHotKeyRef hotKey = NULL;
        OSStatus result = RegisterEventHotKey(event.keyCode, modifiers, SelectionHotKeyID,
            GetApplicationEventTarget(), kEventHotKeyExclusive, &hotKey);
        if (result != noErr) {
            app.shortcutHint.stringValue = @"Сочетание недоступно. Попробуй другое или нажми Esc.";
            return nil;
        }
        [NSEvent removeMonitor:app.shortcutMonitor];
        app.shortcutMonitor = nil;
        app.selectionHotKey = hotKey;
        app.shortcutKeyCode = event.keyCode;
        app.shortcutModifiers = modifiers;
        [NSUserDefaults.standardUserDefaults setObject:@{
            @"keyCode": @(event.keyCode), @"modifiers": @(modifiers)
        } forKey:ShortcutPreference];
        [app updateShortcutHint];
        return nil;
    }];
    if (!self.shortcutMonitor) [self registerSelectionShortcut];
}

- (void)requestAccessibility:(id)sender {
    NSDictionary *options = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options)) {
        NSURL *settings = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
        [NSWorkspace.sharedWorkspace openURL:settings];
    }
    [self updateShortcutHint];
}

- (NSMenuItem *)item:(NSString *)title action:(SEL)action enabled:(BOOL)enabled {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    item.enabled = enabled;
    return item;
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    [menu addItem:[self item:@"Открыть окно TTS…" action:@selector(showVoiceWindow:) enabled:YES]];
    if (!AXIsProcessTrusted()) {
        [menu addItem:[self item:@"Разрешить чтение выделенного текста…" action:@selector(requestAccessibility:) enabled:YES]];
    }
    [menu addItem:[self item:@"Озвучить из буфера" action:@selector(speakClipboard:) enabled:YES]];
    [menu addItem:[self item:@"Остановить" action:@selector(stop:) enabled:self.speech || self.player]];
    [menu addItem:[self item:@"Прослушать Ava" action:@selector(previewVoice:) enabled:YES]];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[self item:@"Выйти из TTS" action:@selector(quit:) enabled:YES]];
}

- (void)previewVoice:(id)sender {
    [self speak:@"Проверим новый голос. Could you read this message out loud? Если всё хорошо, we're ready to go."
   emptyMessage:@""];
}

- (void)speakSelection:(NSPasteboard *)pasteboard userData:(NSString *)userData error:(NSString **)error {
    [self speak:PasteboardText(pasteboard) emptyMessage:@"Сначала выдели текст."];
}

- (void)readFrontmostSelection {
    if (self.readingSelection) return;
    if (!AXIsProcessTrusted()) {
        [self requestAccessibility:nil];
        return;
    }
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!front) return;
    pid_t pid = front.processIdentifier;
    self.readingSelection = YES;
    NSUInteger generation = self.generation;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL secureField = NO;
        NSString *text = [SelectedText(pid, &secureField)
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation || secureField ||
                NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier != pid) {
                self.readingSelection = NO;
            } else if (text.length) {
                self.readingSelection = NO;
                [self speak:text emptyMessage:@""];
            } else {
                [self copySelectionFrom:pid generation:generation];
            }
        });
    });
}

- (void)copySelectionFrom:(pid_t)pid generation:(NSUInteger)generation {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    NSInteger originalCount = board.changeCount;
    NSArray<NSPasteboardItem *> *snapshot = SnapshotPasteboard(board);
    if (!snapshot || board.changeCount != originalCount) {
        self.readingSelection = NO;
        [self showError:@"Буфер обмена занят. Скопируй текст вручную и нажми «Озвучить из буфера» в TTS."];
        return;
    }
    if (!PostCopy(pid)) {
        self.readingSelection = NO;
        [self showError:@"Не удалось скопировать выделение. Скопируй текст вручную и нажми «Озвучить из буфера» в TTS."];
        return;
    }
    [self waitForCopyFrom:pid originalCount:originalCount lastCount:originalCount
                 snapshot:snapshot remaining:20 generation:generation];
}

- (void)waitForCopyFrom:(pid_t)pid originalCount:(NSInteger)originalCount lastCount:(NSInteger)lastCount
               snapshot:(NSArray<NSPasteboardItem *> *)snapshot remaining:(NSUInteger)remaining
             generation:(NSUInteger)generation {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        NSPasteboard *board = NSPasteboard.generalPasteboard;
        NSInteger current = board.changeCount;
        BOOL sameApp = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == pid;
        if (sameApp && current != originalCount && (current == lastCount || remaining == 0)) {
            NSString *text = [PasteboardText(board) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (board.changeCount == current) {
                [board clearContents];
                if (snapshot.count) [board writeObjects:snapshot];
                self.readingSelection = NO;
                if (generation == self.generation) {
                    [self speak:text emptyMessage:@"Не удалось получить текст. Выдели его или скопируй нужную область экрана."];
                }
                return;
            }
        }
        if (sameApp && remaining > 0) {
            [self waitForCopyFrom:pid originalCount:originalCount lastCount:current
                         snapshot:snapshot remaining:remaining - 1 generation:generation];
            return;
        }
        self.readingSelection = NO;
        if (sameApp && generation == self.generation) {
            [self showError:@"Приложение не скопировало текст. Выдели его или скопируй область экрана (Control + Shift + Command + 4), затем нажми «Озвучить из буфера» в TTS."];
        }
    });
}

- (void)speakClipboard:(id)sender {
    NSPasteboard *board = NSPasteboard.generalPasteboard;
    NSString *text = [PasteboardText(board) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length) {
        [self speak:text emptyMessage:@""];
        return;
    }
    NSData *image = [board dataForType:NSPasteboardTypePNG] ?: [board dataForType:NSPasteboardTypeTIFF]
        ?: [board dataForType:@"public.jpeg"];
    if (!image.length) {
        [self showError:@"Сначала скопируй текст или область экрана (Control + Shift + Command + 4)."];
        return;
    }
    NSUInteger generation = self.generation;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        VNRecognizeTextRequest *request = [VNRecognizeTextRequest new];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.automaticallyDetectsLanguage = YES;
        NSArray *supported = [request supportedRecognitionLanguagesAndReturnError:NULL];
        if ([supported containsObject:@"ru-RU"] && [supported containsObject:@"en-US"]) {
            request.recognitionLanguages = @[@"ru-RU", @"en-US"];
        }
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithData:image options:@{}];
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        if ([handler performRequests:@[request] error:NULL]) {
            for (VNRecognizedTextObservation *observation in request.results) {
                NSString *line = [observation topCandidates:1].firstObject.string;
                if (line.length) [lines addObject:line];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation == self.generation) {
                [self speak:[lines componentsJoinedByString:@"\n"] emptyMessage:@"На изображении не удалось распознать текст."];
            }
        });
    });
}

- (void)speak:(NSString *)input emptyMessage:(NSString *)emptyMessage {
    NSString *text = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length) { [self showError:emptyMessage]; return; }
    [self stop:nil];
    NSUInteger generation = self.generation;
    TTSSpeechAudio *player = [TTSSpeechAudio new];
    if (!player) {
        [self showError:@"Не удалось подготовить воспроизведение аудио."];
        return;
    }
    NSData *inputData = [text dataUsingEncoding:NSUTF8StringEncoding];
    NSURL *helper = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"tts-edge/tts-edge"];
    NSTask *task = [NSTask new];
    task.executableURL = helper;
    NSPipe *inputPipe = [NSPipe pipe];
    NSPipe *outputPipe = [NSPipe pipe];
    task.standardInput = inputPipe;
    task.standardOutput = outputPipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSFileHandle *writer = inputPipe.fileHandleForWriting;
    fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1);
    if (![task launchAndReturnError:NULL]) {
        [self showError:@"Не удалось запустить озвучку Ava. Переустанови TTS."];
        return;
    }
    self.speech = task;
    self.player = player;
    __weak TTSApp *weakSelf = self;
    player.didStart = ^{
        [weakSelf updateStatus];
    };
    player.didFinish = ^(BOOL success) {
        TTSApp *app = weakSelf;
        if (!app || generation != app.generation) return;
        if (success) {
            app.player = nil;
            [app updateStatus];
        } else {
            [app stop:nil];
            [app showError:@"Не удалось воспроизвести аудио."];
        }
    };
    [self updateStatus];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL sent = [writer writeData:inputData error:NULL];
        [writer closeAndReturnError:NULL];
        NSFileHandle *reader = outputPipe.fileHandleForReading;
        NSError *readError = nil;
        while (true) {
            NSData *chunk = [reader readDataUpToLength:4096 error:&readError];
            if (!chunk.length) break;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (generation == self.generation) [player appendData:chunk];
            });
        }
        [reader closeAndReturnError:NULL];
        [task waitUntilExit];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation != self.generation) return;
            self.speech = nil;
            if (!sent || readError || task.terminationStatus != 0) {
                [self stop:nil];
                [self showError:@"Ava недоступна. Проверь интернет-соединение и попробуй ещё раз."];
                return;
            }
            [player finishInput];
        });
    });
}

- (void)stop:(id)sender {
    self.generation += 1;
    if (self.speech.running) [self.speech terminate];
    self.speech = nil;
    [self.player cancel];
    self.player = nil;
    [self updateStatus];
}

- (void)updateStatus {
    BOOL pending = self.speech || self.player;
    self.status.button.title = self.player.playing ? @"▶ TTS" : pending ? @"TTS…" : @"TTS";
    self.status.button.toolTip = @"Ava · Microsoft Edge";
    self.stopButton.enabled = pending;
}

- (void)showError:(NSString *)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"TTS";
        alert.informativeText = message;
        [NSApp activate];
        [alert runModal];
    });
}

- (void)quit:(id)sender {
    [NSApp terminate:nil];
}

@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        TTSApp *delegate = [TTSApp new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
