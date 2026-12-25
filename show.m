// What you see and hear while the key is down: a glass drop that fills with your voice, and a sound at each end.
// Nothing here is waited for. It starts once the microphone is on, and ends once the words are pasted.
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#include <stdbool.h>

enum { W = 96, H = 112, WAVE = 40 };

static NSPanel *panel;
static CALayer *liquid;    // slides up and down inside the drop
static CAShapeLayer *surface;
static SystemSoundID sounds[2][2];  // deep drop, pin drip: key down, words pasted
static double shown;       // the level on screen, 0 to 1

static CGColorRef rgb(double r, double g, double b, double a) { return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a].CGColor; }

/// A drop inside the panel, `in` points smaller all round.
static CGPathRef drop(double in) CF_RETURNS_RETAINED {
    double x = W / 2.0, y = 42, r = 26 - in, top = 100 - in * 2;
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, x, top);
    CGPathAddCurveToPoint(p, NULL, x + r * 0.22, top - 16, x + r, y + r * 0.86, x + r, y);
    CGPathAddArc(p, NULL, x, y, r, 0, -M_PI, true);
    CGPathAddCurveToPoint(p, NULL, x - r, y + r * 0.86, x - r * 0.22, top - 16, x, top);
    CGPathCloseSubpath(p);
    return p;
}

static CAShapeLayer *shape(CGPathRef p, CGColorRef fill, CGColorRef line, double width) {
    CAShapeLayer *s = [CAShapeLayer layer];
    s.path = p; s.fillColor = fill; s.strokeColor = line; s.lineWidth = width;
    CGPathRelease(p);
    return s;
}

/// The whole drop as one layer. Also drawn by the picture check, which has no window.
CALayer *clot_drop_layer(void) {
    CALayer *all = [CALayer layer];
    all.frame = CGRectMake(0, 0, W, H);

    CAShapeLayer *glass = shape(drop(0), rgb(1, 1, 1, 0.30), rgb(0.30, 0, 0.04, 0.45), 1);
    glass.shadowColor = rgb(0, 0, 0, 1); glass.shadowOpacity = 0.30; glass.shadowRadius = 6; glass.shadowOffset = CGSizeMake(0, -2);
    [all addSublayer:glass];

    CALayer *inside = [CALayer layer];
    inside.frame = all.bounds;
    inside.mask = shape(drop(3), rgb(0, 0, 0, 1), NULL, 0);
    CAGradientLayer *red = [CAGradientLayer layer];
    red.frame = CGRectMake(0, -H, W, H);
    // From the bottom up: a glow, deep red, and light on the surface.
    red.colors = @[(__bridge id)rgb(1.00, 0.24, 0.14, 1), (__bridge id)rgb(0.82, 0.01, 0.05, 1),
                   (__bridge id)rgb(0.62, 0, 0.04, 1), (__bridge id)rgb(1.00, 0.32, 0.26, 1)];
    red.locations = @[@0.25, @0.6, @0.9, @0.97];
    CGMutablePathRef wave = CGPathCreateMutable();
    CGPathMoveToPoint(wave, NULL, 0, 0);
    for (int x = 0; x <= W + WAVE * 2; x += 2) CGPathAddLineToPoint(wave, NULL, x, H - 4 + 2.5 * sin(x * 2 * M_PI / WAVE));
    CGPathAddLineToPoint(wave, NULL, W + WAVE * 2, 0);
    CGPathCloseSubpath(wave);
    surface = shape(wave, rgb(0, 0, 0, 1), NULL, 0);
    red.mask = surface;
    [inside addSublayer:red];
    [all addSublayer:inside];
    liquid = red;

    CAShapeLayer *rim = shape(drop(2), NULL, rgb(1, 1, 1, 0.55), 1.5);
    [all addSublayer:rim];
    CGMutablePathRef shine = CGPathCreateMutable();
    CGAffineTransform turn = CGAffineTransformRotate(CGAffineTransformMakeTranslation(W / 2.0 - 13, 53), -0.35);
    CGPathAddEllipseInRect(shine, &turn, CGRectMake(-3.5, -9, 7, 18));
    [all addSublayer:shape(shine, rgb(1, 1, 1, 0.75), NULL, 0)];
    return all;
}

/// 0 is nearly empty, 1 is full to the neck.
void clot_drop_fill(double level) { liquid.position = CGPointMake(W / 2.0, -H / 2.0 + 28 + level * 62); }

/// On a queue of its own: the first sound after a restart can wait for macOS's audio service to wake.
static void play(int sound, int end) {
    static dispatch_queue_t q;
    if (!q) q = dispatch_queue_create("clot.sound", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INTERACTIVE, 0));
    SystemSoundID id = sound == 1 || sound == 2 ? sounds[sound - 1][end] : 0;
    if (id) dispatch_async(q, ^{ AudioServicesPlaySystemSound(id); });
}

void clot_show_open(void) {
    NSString *names[] = {@"deep-drop-start", @"deep-drop-stop", @"pin-drip-start", @"pin-drip-stop"};
    for (int i = 0; i < 4; i++) {
        NSURL *u = [NSBundle.mainBundle URLForResource:names[i] withExtension:@"wav"];
        if (u) AudioServicesCreateSystemSoundID((__bridge CFURLRef)u, &sounds[i / 2][i % 2]);
    }
    panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, W, H) styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                         backing:NSBackingStoreBuffered defer:NO];
    panel.level = NSStatusWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary
        | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    panel.backgroundColor = NSColor.clearColor;
    panel.opaque = NO; panel.hasShadow = NO; panel.ignoresMouseEvents = YES; panel.hidesOnDeactivate = NO; panel.releasedWhenClosed = NO;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.accessibilityElement = NO;
    panel.contentView.wantsLayer = YES;
    [panel.contentView.layer addSublayer:clot_drop_layer()];
}

/// Layers made by hand start out at one pixel per point, soft on a Retina screen.
static void sharpen(CALayer *l, CGFloat scale) {
    l.contentsScale = scale;
    if (l.mask) sharpen(l.mask, scale);
    for (CALayer *s in l.sublayers) sharpen(s, scale);
}

/// `sound`: 0 none, 1 deep drop, 2 pin drip.
void clot_show(bool drop_on, int32_t sound) {
    play(sound, 0);
    if (!drop_on) return;
    NSPoint at = NSEvent.mouseLocation;
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *s in NSScreen.screens) if (NSMouseInRect(at, s.frame, NO)) screen = s;
    NSRect r = screen.visibleFrame;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (panel.contentView.layer.sublayers.firstObject.contentsScale != screen.backingScaleFactor) sharpen(panel.contentView.layer, screen.backingScaleFactor);
    shown = 0;
    clot_drop_fill(0);
    [CATransaction commit];
    if (!NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        CABasicAnimation *roll = [CABasicAnimation animationWithKeyPath:@"position.x"];
        roll.byValue = @(-WAVE); roll.duration = 1.1; roll.repeatCount = HUGE_VALF;
        [surface addAnimation:roll forKey:@"roll"];
    }
    [panel setFrameOrigin:NSMakePoint(NSMidX(r) - W / 2.0, NSMinY(r) + 24)];
    [panel orderFrontRegardless];
}

/// The loudness of the last few milliseconds. Rises at once, sinks slowly.
void clot_level(double rms) {
    if (!panel.visible) return;
    double to = fmin(1, fmax(0, (20 * log10(rms + 1e-6) + 58) / 38));
    shown = to > shown ? shown + (to - shown) * 0.6 : shown + (to - shown) * 0.12;
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.05];
    clot_drop_fill(shown);
    [CATransaction commit];
}

void clot_hide(int32_t sound) {
    play(sound, 1);
    [panel orderOut:nil];
    [surface removeAnimationForKey:@"roll"];
}
