/*
 * SurfaceViewController + Hotbar Zone Debug overlay.
 *
 * debug.show_hotbar_zone (Settings -> Developer): draws the invisible hotbar
 * tap zone (callback_SurfaceViewController_touchHotbarZoneRect, input_bridge_v3.m)
 * on top of the game surface so the user can see exactly where the invisible
 * inventory collision sits right now - base 2 GUI px inset, the offset slider
 * from Settings -> Controls, the derived GUI scale and the live surface sizes
 * are all already baked into the rect.
 *
 * The overlay is a self-contained UIView attached to the game's touch view:
 * a low-rate CADisplayLink re-reads the preference and recomputes the frame
 * every tick, so rotation, video.resolution changes, slider moves and grab
 * transitions track without extra notification plumbing. It ignores touches
 * (userInteractionEnabled = NO) and hides whenever the geometry is unavailable
 * or the cursor is not grabbed (the hit test only runs in grab mode).
 *
 * Installation swizzles -viewDidAppear: (main implementation lives in
 * SurfaceViewController.m) and re-uses an existing instance by tag, so
 * re-appearances after opening settings in-game never stack duplicates.
 */

#import "SurfaceViewController.h"
#import "LauncherPreferences.h"
#import "utils.h"
#import <objc/runtime.h>

static const NSInteger WitchHotbarZoneOverlayTag = 0x485A4442;

@interface WitchHotbarZoneOverlay : UIView
@end

@implementation WitchHotbarZoneOverlay {
    CADisplayLink *_link;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.tag = WitchHotbarZoneOverlayTag;
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor colorWithRed:0.15 green:1.0 blue:0.35 alpha:0.12];
        self.layer.borderColor = [UIColor colorWithRed:0.15 green:1.0 blue:0.35 alpha:0.9].CGColor;
        self.layer.borderWidth = 1.0;
        self.hidden = YES;
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(witch_zoneTick:)];
        if (@available(iOS 15.0, tvOS 15.0, *)) {
            _link.preferredFrameRateRange = CAFrameRateRangeMake(2, 10, 5);
        }
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)witch_zoneTick:(CADisplayLink *)link {
    BOOL enabled = getPrefBool(@"debug.show_hotbar_zone");
    BOOL grabbing = (isGrabbing == JNI_TRUE);
    CGRect zone = (enabled && grabbing) ? callback_SurfaceViewController_touchHotbarZoneRect() : CGRectZero;
    BOOL show = !CGRectIsEmpty(zone) && zone.size.width > 1.0 && zone.size.height > 1.0;
    if (show) {
        CGRect snapped = CGRectMake(roundf(zone.origin.x), roundf(zone.origin.y),
                                    roundf(zone.size.width), roundf(zone.size.height));
        if (!CGRectEqualToRect(self.frame, snapped)) {
            self.frame = snapped;
            [self setNeedsDisplay];
        }
    }
    if (self.hidden == show) {
        self.hidden = !show;
    }
}

/* Nine 20 GUI px slots with a 1 px border: draw the slot separators so the
 * overlay doubles as a per-slot alignment ruler. */
- (void)drawRect:(CGRect)rect {
    CGFloat ptsPerGui = self.bounds.size.width / 182.0;
    if (ptsPerGui <= 0.0) return;
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    [[UIColor colorWithRed:0.15 green:1.0 blue:0.35 alpha:0.9] setStroke];
    CGContextSetLineWidth(ctx, 1.0);
    for (int k = 1; k <= 8; k++) {
        CGFloat x = (1.0 + 20.0 * k) * ptsPerGui;
        if (x >= self.bounds.size.width) break;
        CGContextMoveToPoint(ctx, x, 0.0);
        CGContextAddLineToPoint(ctx, x, self.bounds.size.height);
        CGContextStrokePath(ctx);
    }
}

/* CADisplayLink retains its target; drop the link when the overlay leaves
 * the view hierarchy so a session teardown cannot leak it (and the whole
 * view controller) alive. */
- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (newSuperview == nil && _link != nil) {
        [_link invalidate];
        _link = nil;
    }
}

- (void)dealloc {
    [_link invalidate];
}

@end

@implementation SurfaceViewController (HotbarZoneDebug)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod(self, @selector(viewDidAppear:));
        Method swizzled = class_getInstanceMethod(self, @selector(witch_viewDidAppearHotbarZoneDebug:));
        if (original == nil || swizzled == nil) return;
        method_exchangeImplementations(original, swizzled);
    });
}

- (void)witch_viewDidAppearHotbarZoneDebug:(BOOL)animated {
    [self witch_viewDidAppearHotbarZoneDebug:animated];

    if ([self.touchView viewWithTag:WitchHotbarZoneOverlayTag] != nil) return;
    WitchHotbarZoneOverlay *overlay = [[WitchHotbarZoneOverlay alloc] initWithFrame:CGRectZero];
    [self.touchView addSubview:overlay];
}

@end
