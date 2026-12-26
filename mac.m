// The Mac underneath Clot: menu bar, push-to-talk key, microphone, paste, downloads, one HTTP call.
// No decisions live here. main.blood calls these functions and runs the loop.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreAudio/CoreAudio.h>
#import <Security/Security.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/mman.h>

enum { EV_NONE, EV_DOWN, EV_UP, EV_CANCEL, EV_MENU, EV_FETCHED, EV_REWRITE, EV_DOWN_FULL = 8 };
enum { OURS = 0x636c6f74 };  // marks the keystrokes Clot sends itself

static double now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static NSString *str(const uint8_t *p, size_t n) { return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @""; }
static int64_t give(NSString *s, uint8_t *out, size_t cap) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length > cap) return -1;
    memcpy(out, d.bytes, d.length);
    return (int64_t)d.length;
}

extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);

// MARK: events

static NSLock *lock;
static NSMutableArray<NSNumber *> *queue;
static int choice;
static _Atomic double up_at;

static void post(int kind) {
    [lock lock]; [queue addObject:@(kind)]; [lock unlock];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                    windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:YES];
}

// MARK: push-to-talk key

static _Atomic int ptt_key = kVK_RightCommand;
static _Atomic int full_key = -1;  // the same with Full cleanup, -1 for none
static int held_key;
static _Atomic bool held;
static _Atomic bool touched = true;  // typed or clicked since the last paste
static CFMachPortRef tap;

static uint64_t bit_for(int key) {
    switch (key) {
        case kVK_RightCommand: return 0x10;   // NX_DEVICERCMDKEYMASK
        case kVK_RightOption: return 0x40;    // NX_DEVICERALTKEYMASK
        case kVK_RightControl: return 0x2000; // NX_DEVICERCTLKEYMASK
        default: return kCGEventFlagMaskSecondaryFn;
    }
}

static CGEventRef on_key(CGEventTapProxy p, CGEventType type, CGEventRef e, void *u) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(tap, true);
        if (held) { held = false; post(EV_CANCEL); }  // the release may have been missed
        return e;
    }
    if (CGEventGetIntegerValueField(e, kCGEventSourceUserData) == OURS) return e;
    // Control-Option-R belongs to Clot, so the app in front never sees it and nothing counts as typed.
    const CGEventFlags all = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand | kCGEventFlagMaskShift;
    if (type == kCGEventKeyDown && CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode) == kVK_ANSI_R
        && (CGEventGetFlags(e) & all) == (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) {
        if (held) { held = false; post(EV_CANCEL); }
        if (!CGEventGetIntegerValueField(e, kCGKeyboardEventAutorepeat)) post(EV_REWRITE);
        return NULL;
    }
    if (type != kCGEventFlagsChanged) touched = true;
    if (type == kCGEventLeftMouseDown) return e;
    int key = (int)CGEventGetIntegerValueField(e, kCGKeyboardEventKeycode);
    if (type == kCGEventFlagsChanged && (held ? key == held_key : key == ptt_key || key == full_key)) {
        bool down = CGEventGetFlags(e) & bit_for(key);
        if (down && !held) { held = true; held_key = key; post(key == ptt_key ? EV_DOWN : EV_DOWN_FULL); }
        else if (!down && held) { held = false; up_at = now_ms(); post(EV_UP); }
    } else if (held && (type == kCGEventKeyDown || type == kCGEventFlagsChanged)) {
        held = false;  // the key is being used for a shortcut, not for talking
        post(EV_CANCEL);
    }
    return e;
}

static void tap_thread(void) {
    pthread_setname_np("clot.key");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    while (!AXIsProcessTrusted()) sleep(1);  // starts working the moment access is granted, no relaunch
    CGEventMask mask = CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventLeftMouseDown);
    while (!(tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, on_key, NULL))) sleep(1);
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(NULL, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    CFRunLoopRun();
}

void clot_set_keys(int32_t key, int32_t full) { ptt_key = key; full_key = full; }
double clot_ms_since_up(void) { return now_ms() - up_at; }

// MARK: microphone. The audio thread only copies into a ring; Blood resamples.

#define RING (1u << 18)  // about 5.5 s at 48 kHz, read every 20 ms
static float *ring;
static _Atomic uint64_t wrote;
static uint64_t took;
static AudioDeviceID mic = kAudioObjectUnknown;
static AudioDeviceIOProcID proc;
static double mic_rate, mic_lag;
static bool mic_on;

static OSStatus on_audio(AudioObjectID d, const AudioTimeStamp *t, const AudioBufferList *in, const AudioTimeStamp *it,
                         AudioBufferList *o, const AudioTimeStamp *ot, void *u) {
    if (!in || !in->mNumberBuffers || !in->mBuffers[0].mData) return noErr;
    const AudioBuffer *b = &in->mBuffers[0];
    uint32_t ch = b->mNumberChannels ? b->mNumberChannels : 1, n = b->mDataByteSize / (4 * ch);
    const float *x = b->mData;
    uint64_t w = atomic_load_explicit(&wrote, memory_order_relaxed);
    for (uint32_t i = 0; i < n; i++) ring[(w + i) & (RING - 1)] = x[i * ch];
    atomic_store_explicit(&wrote, w + n, memory_order_release);
    return noErr;
}

static AudioDeviceID default_mic(void) {
    AudioDeviceID d = kAudioObjectUnknown; UInt32 n = sizeof d;
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &n, &d);
    return d;
}

/// Opens the current default microphone. Returns its sample rate, 0 when there is none.
double clot_mic_start(void) {
    AudioDeviceID d = default_mic();
    if (d == kAudioObjectUnknown) return 0;
    if (d != mic) {
        if (proc) AudioDeviceDestroyIOProcID(mic, proc);
        proc = NULL; mic = d;
        if (AudioDeviceCreateIOProcID(d, on_audio, NULL, &proc)) { proc = NULL; mic = kAudioObjectUnknown; return 0; }
        AudioObjectPropertyAddress f = {kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain};
        UInt32 frames = 256;  // about 5 ms: how stale the last sound can be at release
        AudioObjectSetPropertyData(d, &f, 0, NULL, sizeof frames, &frames);
    }
    AudioStreamBasicDescription s; UInt32 n = sizeof s;
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(d, &a, 0, NULL, &n, &s) || !(s.mFormatFlags & kAudioFormatFlagIsFloat) || s.mBitsPerChannel != 32) return 0;
    mic_rate = s.mSampleRate;
    UInt32 late = 0;
    AudioObjectPropertySelector parts[] = {kAudioDevicePropertyLatency, kAudioDevicePropertySafetyOffset, kAudioDevicePropertyBufferFrameSize};
    for (int i = 0; i < 3; i++) {
        UInt32 v = 0; n = sizeof v; a.mSelector = parts[i];
        if (!AudioObjectGetPropertyData(d, &a, 0, NULL, &n, &v)) late += v;
    }
    mic_lag = MIN(late / mic_rate * 1000, 250);
    took = atomic_load(&wrote);
    if (AudioDeviceStart(d, proc)) return 0;
    mic_on = true;
    return mic_rate;
}

/// How long after a sound its samples arrive, by the device's own account, in ms.
double clot_mic_lag(void) { return mic_lag; }

uint64_t clot_mic_read(float *out, size_t cap) {
    uint64_t w = atomic_load_explicit(&wrote, memory_order_acquire), n = w - took;
    if (n > cap) n = cap;
    for (uint64_t i = 0; i < n; i++) out[i] = ring[(took + i) & (RING - 1)];
    took += n;
    return n;
}

void clot_mic_stop(void) {
    if (mic_on) AudioDeviceStop(mic, proc);
    mic_on = false;
}

// MARK: what is already there

static pid_t pasted_in;

static pid_t front(void) { return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier; }

/// Is the cursor still where the last paste left it, as far as anyone can tell?
bool clot_undisturbed(void) { return !touched && front() == pasted_in; }

static CFTypeRef ax(AXUIElementRef e, CFStringRef name) {
    CFTypeRef v = NULL;
    return AXUIElementCopyAttributeValue(e, name, &v) ? NULL : v;
}

/// The last characters before the cursor. -1 when the app does not say.
int64_t clot_before(uint8_t *out, size_t cap) {
    AXUIElementRef a = AXUIElementCreateApplication(front());
    AXUIElementSetMessagingTimeout(a, 0.1);  // sound is already being recorded, so this costs no words
    AXUIElementRef f = ax(a, kAXFocusedUIElementAttribute);
    CFRelease(a);
    if (!f) return -1;
    AXUIElementSetMessagingTimeout(f, 0.1);
    int64_t got = -1;
    CFTypeRef sel = ax(f, kAXSelectedTextRangeAttribute);
    CFRange r;
    if (sel && AXValueGetValue(sel, kAXValueTypeCFRange, &r) && r.location >= 0) {
        CFIndex n = MIN(r.location, 40);
        CFRange want = CFRangeMake(r.location - n, n);
        if (!n) got = 0;
        else {
            AXValueRef v = AXValueCreate(kAXValueTypeCFRange, &want);
            CFTypeRef s = NULL;
            if (!AXUIElementCopyParameterizedAttributeValue(f, kAXStringForRangeParameterizedAttribute, v, &s) && s && CFGetTypeID(s) == CFStringGetTypeID())
                got = give((__bridge NSString *)s, out, cap);
            if (s) CFRelease(s);
            CFRelease(v);
        }
    }
    if (sel) CFRelease(sel);
    CFRelease(f);
    return got;
}

/// Does macOS know this lower-case spelling? Names and weekdays are only known with a capital.
bool clot_is_word(const uint8_t *p, size_t n) {
    return ![NSSpellChecker.sharedSpellChecker checkSpellingOfString:str(p, n) startingAt:0 language:@"en" wrap:NO inSpellDocumentWithTag:0 wordCount:NULL].length;
}

// MARK: paste

static NSArray<NSPasteboardItem *> *saved;
static NSInteger saved_at = -1, pasted_at = -1;

/// Copies the clipboard aside. Runs at key down, so a large clipboard costs nothing at release.
void clot_paste_prepare(void) {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    // Our own words from a moment ago may still be there: `saved` then holds what was there before them.
    if (pb.changeCount == saved_at || pb.changeCount == pasted_at) return;
    NSMutableArray *all = [NSMutableArray array];
    for (NSPasteboardItem *it in pb.pasteboardItems) {
        // A copied password is not put back: its app would no longer know to clear it.
        if ([it.types containsObject:@"org.nspasteboard.ConcealedType"] || [it.types containsObject:@"org.nspasteboard.TransientType"]) continue;
        NSPasteboardItem *copy = [NSPasteboardItem new];
        for (NSPasteboardType t in it.types) { NSData *d = [it dataForType:t]; if (d) [copy setData:d forType:t]; }
        [all addObject:copy];
    }
    saved = all; saved_at = pb.changeCount;
}

static void press(CGKeyCode key, CGEventFlags flags) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStatePrivate);
    for (int down = 1; down >= 0; down--) {
        CGEventRef e = CGEventCreateKeyboardEvent(src, key, down);
        CGEventSetFlags(e, flags);
        CGEventSetIntegerValueField(e, kCGEventSourceUserData, OURS);
        CGEventPost(kCGSessionEventTap, e);
        CFRelease(e);
    }
    CFRelease(src);
}

/// Selects `s` when it is right before the cursor and the app lets us. The next paste then replaces it.
static bool select_before(NSString *s) {
    AXUIElementRef a = AXUIElementCreateApplication(front());
    AXUIElementSetMessagingTimeout(a, 0.3);
    AXUIElementRef f = ax(a, kAXFocusedUIElementAttribute);
    CFRelease(a);
    if (!f) return false;
    AXUIElementSetMessagingTimeout(f, 0.3);
    CFIndex n = (CFIndex)s.length;
    CFTypeRef cursor = NULL;
    AXValueRef want = NULL;
    CFRange r, w = {0, n};
    bool ok = false;
    // A terminal lets its screen be selected, but a paste lands at the prompt all the same. Only a field that can be edited counts.
    Boolean edits = false;
    AXUIElementIsAttributeSettable(f, kAXValueAttribute, &edits);
    // Both waits end when the talk key goes down: the microphone is waiting for this.
    // First, the paste itself may not have arrived: a rewrite made while talking is ready before the app has read the clipboard.
    for (int i = 0; edits && !want && i < 15 && !touched && !held; i++) {
        if (i) usleep(20000);
        CFTypeRef sel = ax(f, kAXSelectedTextRangeAttribute), there = NULL;
        if (sel && AXValueGetValue(sel, kAXValueTypeCFRange, &r) && r.length == 0 && r.location >= n) {
            w.location = r.location - n;
            AXValueRef v = AXValueCreate(kAXValueTypeCFRange, &w);
            if (!AXUIElementCopyParameterizedAttributeValue(f, kAXStringForRangeParameterizedAttribute, v, &there) && there
                && CFGetTypeID(there) == CFStringGetTypeID() && [(__bridge NSString *)there isEqual:s]) {
                want = v; cursor = CFRetain(sel);
            } else CFRelease(v);
            if (there) CFRelease(there);
        }
        if (sel) CFRelease(sel);
    }
    if (want && !AXUIElementSetAttributeValue(f, kAXSelectedTextRangeAttribute, want)) {
        // Some apps say yes and do nothing, web pages say yes and do it a moment later.
        for (int i = 0; i < 15 && !ok && !touched && !held; i++) {
            if (i) usleep(20000);
            CFTypeRef now = ax(f, kAXSelectedTextRangeAttribute);
            ok = now && AXValueGetValue(now, kAXValueTypeCFRange, &r) && r.location == w.location && r.length == n;
            if (now) CFRelease(now);
        }
        if (!ok && !touched) AXUIElementSetAttributeValue(f, kAXSelectedTextRangeAttribute, cursor);  // back to where it was
    }
    if (want) CFRelease(want);
    if (cursor) CFRelease(cursor);
    CFRelease(f);
    return ok;
}

static int64_t slack;  // extra ms an app may need to get to the paste

void clot_paste(const uint8_t *p, size_t n);

/// Terminals can't select what is at the prompt, but they are quick with keys.
static bool in_terminal(void) {
    return [@[@"com.superlogical.rex", @"com.apple.Terminal", @"com.mitchellh.ghostty", @"dev.herdr.app", @"com.googlecode.iterm2",
              @"net.kovidgoyal.kitty", @"com.github.wez.wezterm", @"org.alacritty", @"dev.warp.Warp-Stable"]
        containsObject:NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier ?: @""];
}

/// Puts `p` where the last paste, `old`, is. False when that can't be done safely, and then nothing has changed.
/// Terminals get one Delete per character. Nothing else does: in a slow web page the keys were still arriving while
/// the next words landed, and with the old words already selected the first one took them and the rest ate the text before.
// ponytail: up to 600 characters that way. Some terminals fold a long paste into a placeholder, and more would eat into what is before it.
bool clot_swap(const uint8_t *old, size_t old_n, const uint8_t *p, size_t n) {
    NSString *was = str(old, old_n);
    if (touched || front() != pasted_in) return false;
    __block int count = 0;
    if (!select_before(was)) {
        if (touched || held || !in_terminal()) return false;
        [was enumerateSubstringsInRange:NSMakeRange(0, was.length) options:NSStringEnumerationByComposedCharacterSequences | NSStringEnumerationSubstringNotRequired
                             usingBlock:^(NSString *s, NSRange a, NSRange b, BOOL *stop) { count++; }];
        if (count > 600) return false;
        for (int i = 0; i < count; i++) press(kVK_Delete, 0);
    }
    slack = count * 3;
    clot_paste(p, n);
    slack = 0;
    return true;
}

void clot_beep(void) { NSBeep(); }

void clot_paste(const uint8_t *p, size_t n) {
    clot_paste_prepare();  // again only if the clipboard changed while talking
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSPasteboardItem *it = [NSPasteboardItem new];
    [it setString:str(p, n) forType:NSPasteboardTypeString];
    [it setData:NSData.data forType:@"org.nspasteboard.TransientType"];  // clipboard managers skip it
    [pb prepareForNewContentsWithOptions:NSPasteboardContentsCurrentHostOnly];  // dictation stays off Universal Clipboard
    [pb writeObjects:@[it]];
    NSInteger mine = pasted_at = pb.changeCount;
    pasted_in = front();
    touched = false;
    press(kVK_ANSI_V, kCGEventFlagMaskCommand);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (400 + slack) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (pb.changeCount != mine) return;  // something else was copied since: leave it
        [pb clearContents];
        if (saved.count) [pb writeObjects:saved];
        saved = nil; saved_at = pasted_at = -1;
    });
}

// MARK: menu

@interface ClotApp : NSObject <NSApplicationDelegate, NSURLSessionTaskDelegate>
@end
static NSStatusItem *item;
static NSMenu *menu, *into;  // `into` is the submenu being filled, if any
static ClotApp *app;

@implementation ClotApp
- (void)pick:(NSMenuItem *)m { choice = (int)m.tag; post(EV_MENU); }
/// Speech goes only to the address in the settings, never on to where that one points.
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t willPerformHTTPRedirection:(NSHTTPURLResponse *)r
        newRequest:(NSURLRequest *)q completionHandler:(void (^)(NSURLRequest *))go { go(nil); }
@end

void clot_open(void) {
    lock = [NSLock new]; queue = [NSMutableArray array];
    ring = mmap(NULL, RING * sizeof(float), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    [NSApplication sharedApplication];
    app = [ClotApp new];
    NSApp.delegate = app;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    // Accessory apps have no default Edit menu; without one, Cmd+V and Cmd+A do nothing in the API key prompt.
    NSMenu *bar = [NSMenu new], *edit = [[NSMenu alloc] initWithTitle:@"Edit"];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenuItem *slot = [NSMenuItem new];
    slot.submenu = edit;
    [bar addItem:slot];
    NSApp.mainMenu = bar;
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    menu = [NSMenu new];
    menu.autoenablesItems = NO;
    item.menu = menu;
    [NSApp finishLaunching];
    static id<NSObject> awake __attribute__((unused));
    awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical
                                                         reason:@"Push to talk"];
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {}];
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});
    [NSThread detachNewThreadWithBlock:^{ tap_thread(); }];
}

/// 0 ready, 1 no Accessibility access, 2 no microphone access.
int32_t clot_access(void) {
    if (!AXIsProcessTrusted()) return 1;
    return [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] == AVAuthorizationStatusAuthorized ? 0 : 2;
}

/// Runs the app until something happens or `ms` pass (negative: no limit).
int32_t clot_next(double ms) {
    // Blood has no autorelease pool of its own, so what the calls since the last one left behind is freed here.
    static void *pool;
    if (pool) objc_autoreleasePoolPop(pool);
    pool = objc_autoreleasePoolPush();
    NSDate *until = ms < 0 ? NSDate.distantFuture : [NSDate dateWithTimeIntervalSinceNow:ms / 1000];
    for (;;) @autoreleasepool {
        [lock lock];
        int kind = queue.count ? queue.firstObject.intValue : EV_NONE;
        if (queue.count) [queue removeObjectAtIndex:0];
        [lock unlock];
        if (kind) return kind;
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:until inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!e) return EV_NONE;
        if (e.type != NSEventTypeApplicationDefined) [NSApp sendEvent:e];
    }
}

int32_t clot_choice(void) { return choice; }

/// 0 idle, 1 listening, 2 needs attention.
void clot_icon(int32_t state) {
    NSString *name = state == 1 ? @"drop.fill" : state == 2 ? @"drop.triangle" : @"drop";
    NSImage *im = [NSImage imageWithSystemSymbolName:name accessibilityDescription:@"Clot"];
    if (state == 1) im = [im imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[NSColor.systemRedColor]]];
    else im.template = YES;
    item.button.image = im;
}

void clot_menu_clear(void) { [menu removeAllItems]; into = nil; }

/// What is added next goes into a submenu with this title. An empty title ends it.
void clot_menu_sub(const uint8_t *p, size_t n) {
    into = nil;
    if (!n) return;
    NSMenuItem *m = [[NSMenuItem alloc] initWithTitle:str(p, n) action:nil keyEquivalent:@""];
    m.submenu = [NSMenu new];
    [menu addItem:m];
    into = m.submenu;
}

/// tag 0: a heading. tag -1: a separator. tag -2: a hint, grey.
void clot_menu_add(int32_t tag, const uint8_t *p, size_t n, bool on) {
    if (tag == -1) { [menu addItem:NSMenuItem.separatorItem]; return; }
    NSString *t = str(p, n);
    if (tag == -2) { [menu addItem:[NSMenuItem sectionHeaderWithTitle:t]]; return; }
    if (tag == 0) {
        // White on a pill in the icon's deep red, because what is behind a see-through menu can hide red text.
        NSTextField *l = [NSTextField labelWithString:t];
        l.font = [NSFont systemFontOfSize:12 weight:NSFontWeightBold];
        l.textColor = NSColor.whiteColor;
        [l sizeToFit];
        CGFloat x = 22; // lines up with the choices under it
        if (@available(macOS 27, *)) x = 28;
        l.frameOrigin = NSMakePoint(x, (30 - l.frame.size.height) / 2);
        CGFloat wide = NSMaxX(l.frame) + 20;
        NSBox *pill = [[NSBox alloc] initWithFrame:NSMakeRect(5, 2, wide - 10, 26)];
        pill.boxType = NSBoxCustom;
        pill.borderWidth = 0;
        pill.cornerRadius = 13;
        pill.fillColor = [NSColor colorWithSRGBRed:0.59 green:0.024 blue:0.024 alpha:0.6];
        pill.autoresizingMask = NSViewWidthSizable;
        NSMenuItem *h = [NSMenuItem new];
        h.view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, wide, 30)];
        h.view.autoresizingMask = NSViewWidthSizable; // as wide as the menu
        [h.view addSubview:pill];
        [h.view addSubview:l];
        [menu addItem:h];
        return;
    }
    NSMenuItem *m = [[NSMenuItem alloc] initWithTitle:t action:@selector(pick:) keyEquivalent:@""];
    m.target = app; m.tag = tag; m.state = on;
    [into ?: menu addItem:m];
}

void clot_open_path(const uint8_t *p, size_t n) {
    [NSWorkspace.sharedWorkspace openURLs:@[[NSURL fileURLWithPath:str(p, n)]]
                     withApplicationAtURL:[NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.TextEdit"]
                            configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
}

int32_t clot_macos(void) { return (int32_t)NSProcessInfo.processInfo.operatingSystemVersion.majorVersion; }

/// Says something once, in front of everything, and waits for OK.
void clot_tell(const uint8_t *title, size_t title_n, const uint8_t *text, size_t text_n) {
    NSAlert *a = [NSAlert new];
    a.messageText = str(title, title_n);
    a.informativeText = str(text, text_n);
    [NSApp activate];
    [a runModal];
}

/// Opens the pane of System Settings that grants what is missing.
void clot_settings(int32_t tag) {
    NSString *pane = tag == 90 ? @"Privacy_Accessibility" : @"Privacy_Microphone";
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane]]];
}

// MARK: API key, kept in the Keychain under the server it was entered for, and sent to no other

static NSString *origin(NSURL *u) {
    return [NSString stringWithFormat:@"%@://%@:%@", u.scheme.lowercaseString, u.host.lowercaseString, u.port ?: @"default"];
}

static NSDictionary *key_query(NSURL *u) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"com.tommyent.clot", (__bridge id)kSecAttrAccount: origin(u)};
}

static NSString *api_key(NSURL *u) {
    NSMutableDictionary *q = [key_query(u) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef d = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &d)) return @"";
    return [[NSString alloc] initWithData:CFBridgingRelease(d) encoding:NSUTF8StringEncoding] ?: @"";
}

void clot_ask_key(const uint8_t *url, size_t url_n) {
    NSURL *u = [NSURL URLWithString:str(url, url_n)];
    NSAlert *a = [NSAlert new];
    a.messageText = [NSString stringWithFormat:@"API key for %@", u.host ?: @"the remote model"];
    a.informativeText = @"Kept in your Keychain. Leave it empty to remove the key.";
    [a addButtonWithTitle:@"Save"]; [a addButtonWithTitle:@"Cancel"];
    NSSecureTextField *f = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
    a.accessoryView = f; a.window.initialFirstResponder = f;
    [NSApp activate];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    SecItemDelete((__bridge CFDictionaryRef)key_query(u));
    if (!f.stringValue.length) return;
    NSMutableDictionary *q = [key_query(u) mutableCopy];
    q[(__bridge id)kSecValueData] = [f.stringValue dataUsingEncoding:NSUTF8StringEncoding];
    SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}

// MARK: network

/// POSTs `body` and waits. Returns the reply's length, -1 for no answer or too long a reply, or minus the HTTP status.
// ponytail: blocks the main thread for up to 10 s; move to a poll like the Apple engine if remote becomes the daily driver.
int64_t clot_post(const uint8_t *url, size_t url_n, const uint8_t *type, size_t type_n, const uint8_t *body, size_t body_n, uint8_t *out, size_t cap) {
    NSURL *u = [NSURL URLWithString:str(url, url_n)];
    bool local = [@[@"localhost", @"127.0.0.1", @"::1"] containsObject:u.host ?: @""];
    if (!u || !([u.scheme isEqual:@"https"] || (local && [u.scheme isEqual:@"http"]))) return -1;  // never send speech or a key in the clear
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:10];
    r.HTTPMethod = @"POST";
    r.HTTPBody = [NSData dataWithBytes:body length:body_n];
    [r setValue:str(type, type_n) forHTTPHeaderField:@"Content-Type"];
    NSString *key = api_key(u);
    if (key.length) [r setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    __block int64_t got = -1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        if (d && code == 200 && d.length <= cap) { memcpy(out, d.bytes, d.length); got = (int64_t)d.length; }
        else if (code >= 300) got = -code;
        dispatch_semaphore_signal(done);
    }];
    task.delegate = [ClotApp new];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);  // the request itself times out
    return got;
}

static _Atomic int fetch_state;  // -1 failed, 0 idle, 1..100 percent, 101 done
static NSURLSessionDownloadTask *fetch;

/// Downloads a model, checks its SHA-256, then moves it into place.
void clot_fetch(const uint8_t *url, size_t url_n, const uint8_t *path, size_t path_n, const uint8_t *sha, size_t sha_n) {
    if (fetch_state > 0 && fetch_state < 101) return;
    fetch_state = 1;
    NSString *dest = str(path, path_n), *want = str(sha, sha_n);
    fetch = [NSURLSession.sharedSession downloadTaskWithURL:[NSURL URLWithString:str(url, url_n)] completionHandler:^(NSURL *tmp, NSURLResponse *r, NSError *e) {
        int state = -1;
        NSData *d = tmp ? [NSData dataWithContentsOfURL:tmp options:NSDataReadingMappedIfSafe error:nil] : nil;
        if (d) {
            unsigned char h[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_CTX c; CC_SHA256_Init(&c);
            for (NSUInteger i = 0; i < d.length; i += 1 << 24) CC_SHA256_Update(&c, (const char *)d.bytes + i, (CC_LONG)MIN(d.length - i, 1u << 24));
            CC_SHA256_Final(h, &c);
            NSMutableString *hex = [NSMutableString string];
            for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", h[i]];
            NSURL *to = [NSURL fileURLWithPath:dest];
            if ([hex isEqual:want] && [NSFileManager.defaultManager replaceItemAtURL:to withItemAtURL:tmp backupItemName:nil options:0 resultingItemURL:nil error:nil]) state = 101;
        }
        fetch_state = state;
        post(EV_FETCHED);
    }];
    [fetch resume];
}

int32_t clot_fetch_state(void) {
    int s = fetch_state;
    if (s > 0 && s < 101 && fetch.countOfBytesExpectedToReceive > 0) return MAX(1, (int)(99 * fetch.countOfBytesReceived / fetch.countOfBytesExpectedToReceive));
    return s;
}

int64_t clot_home(uint8_t *out, size_t cap) {
    NSURL *u = [NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:nil];
    return give([u.path stringByAppendingPathComponent:@"Clot"], out, cap);
}

// MARK: kept dictations

static dispatch_queue_t keeper;

static NSString *kept_in(void) {
    NSURL *u = [NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:nil];
    return [u.path stringByAppendingPathComponent:@"Clot/dictations"];
}

/// For this account only, and left out of Time Machine, which would hold on to them for longer than 30 days.
static void keep_folder(NSString *dir) {
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    [[NSURL fileURLWithPath:dir] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}

/// Deletes what is older than 30 days, and only files Clot named itself: 13 digits (the time), then .wav or .json.
static void keep_tidy(NSString *dir, double now) {
    NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        NSString *at = f.stringByDeletingPathExtension, *ext = f.pathExtension;
        if (at.length != 13 || [at rangeOfCharacterFromSet:other].length || !([ext isEqual:@"wav"] || [ext isEqual:@"json"])) continue;
        if (now - at.doubleValue > 30 * 86400e3) [NSFileManager.defaultManager removeItemAtPath:[dir stringByAppendingPathComponent:f] error:nil];
    }
}

static void keep_write(NSString *dir, NSString *name, NSData *d) {
    keep_folder(dir);
    NSString *path = [dir stringByAppendingPathComponent:name];
    if ([d writeToFile:path options:NSDataWritingAtomic error:nil])
        [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:path error:nil];
}

int64_t clot_clock(void) { return (int64_t)(NSDate.date.timeIntervalSince1970 * 1000); }

/// Is the cursor in a password field right now? Browsers and most password fields switch secure input on while they
/// have it. Asked at key down and again after the paste, because the cursor can move while someone talks.
bool clot_secret(void) {
    if (IsSecureEventInputEnabled()) return true;
    AXUIElementRef a = AXUIElementCreateApplication(front());
    AXUIElementSetMessagingTimeout(a, 0.1);
    AXUIElementRef f = ax(a, kAXFocusedUIElementAttribute);
    CFRelease(a);
    if (!f) return false;
    AXUIElementSetMessagingTimeout(f, 0.1);
    CFTypeRef kind = ax(f, kAXSubroleAttribute);
    bool yes = kind && CFEqual(kind, kAXSecureTextFieldSubrole);
    if (kind) CFRelease(kind);
    CFRelease(f);
    return yes;
}

/// Old ones go even when keeping is switched off, so this runs from the start and every hour.
void clot_keep_open(void) {
    static dispatch_source_t timer;
    keeper = dispatch_queue_create("clot.keep", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, keeper);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 3600 * NSEC_PER_SEC, 60 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { keep_tidy(kept_in(), clot_clock()); } });
    dispatch_resume(timer);
}

/// Writes one file in the background, so nobody waits for the disk.
void clot_keep(const uint8_t *name, size_t name_n, const uint8_t *p, size_t n) {
    NSString *f = str(name, name_n);
    NSData *d = [NSData dataWithBytes:p length:n];
    dispatch_async(keeper, ^{ @autoreleasepool { keep_write(kept_in(), f, d); } });
}

void clot_keep_show(void) {
    keep_folder(kept_in());
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:kept_in() isDirectory:YES]];
}
