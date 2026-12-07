// The status label under the player's timeline: "Mixing" while AutoMix is blending the playing song into the next
// (Shared/AutoMix/SmartMix.m says when), or "Sing" while Karaoke is on and nothing is mixing. Mixing wins when
// both are true at once, since it is the shorter-lived, more specific thing to be telling the person about. Either
// way the text glows, fading low and back on a loop, rather than sitting flat. It belongs to the duration unit's
// view, centred under the slider, and fades in and out as what it is showing comes and goes; it takes no touches.
//
// Two layers so the two animations never fight over the same property: the outer view's alpha is the in/out fade
// (refresh, below), always settling at 0 or 1; the inner label's is the glow, looping between dim and full while
// shown. Driving both off one alpha would mean two animations racing on the same layer property.
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AutoMix/AutoMix.h"
#import "Shared/Sing/Sing.h"
#import "Player.h"

static const CGFloat kLabelGap = 6;

@interface SGRPlayerStatusLabel : UIView
@property (nonatomic, copy) NSString *text;
- (void)setGlowing:(BOOL)glowing;
@end

@implementation SGRPlayerStatusLabel {
    UILabel *_label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.alpha = 0;
    self.isAccessibilityElement = YES;
    _label = [UILabel new];
    _label.textAlignment = NSTextAlignmentCenter;
    _label.font = SGRFont(UIFontTextStyleCaption1, UIFontWeightSemibold, UIContentSizeCategoryAccessibilityMedium);
    _label.textColor = SGRPrimary();
    [self addSubview:_label];
    return self;
}

- (NSString *)text { return _label.text; }
- (void)setText:(NSString *)text { _label.text = text; }

- (CGSize)sizeThatFits:(CGSize)size { return [_label sizeThatFits:size]; }
- (void)layoutSubviews { [super layoutSubviews]; _label.frame = self.bounds; }

// Back and forth between dim and full, on its own loop; still while reduce motion asks for it. On the inner
// label alone, so it never competes with this view's own alpha, which only ever fades the whole thing in or out.
- (void)setGlowing:(BOOL)glowing {
    [_label.layer removeAnimationForKey:@"sgrGlow"];
    _label.alpha = 1;
    if (!glowing || SGRReduceMotion()) return;
    CABasicAnimation *glow = [CABasicAnimation animationWithKeyPath:@"opacity"];
    glow.fromValue = @1;
    glow.toValue = @0.4;
    glow.duration = 1.1;
    glow.autoreverses = YES;
    glow.repeatCount = HUGE_VALF;
    glow.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [_label.layer addAnimation:glow forKey:@"sgrGlow"];
}

@end

static char kLabelKey;
static __weak SGRPlayerStatusLabel *sg_label;   // the player has one duration unit on screen at a time

// Mixing first, since it is the shorter, more specific thing happening; Sing otherwise, while Karaoke is on; nil
// when neither applies, or Mixing's own switch is off.
static NSString *statusText(void) {
    if (SGFlag(SGKeyAutoMix, NO) && SGFlag(SGKeyAutoMixPill, YES) && SGAutoMixMixing()) return @"Mixing";
    if (SGSingOn()) return @"Sing";
    return nil;
}

static void refresh(void) {
    SGRPlayerStatusLabel *label = sg_label;
    if (!label) return;
    NSString *text = statusText();
    BOOL shown = text.length > 0;
    if (![label.text isEqualToString:text ?: @""]) {
        label.text = text;
        [label.superview setNeedsLayout];
    }
    label.accessibilityLabel = [text isEqualToString:@"Mixing"] ? @"Mixing into the next song" : text;
    [label setGlowing:shown];
    if (SGRReduceMotion()) { label.alpha = shown ? 1 : 0; return; }
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ label.alpha = shown ? 1 : 0; } completion:nil];
}

// Called with every pass of the duration unit's layout: puts the label under the slider, centred on it.
void SGRPlayerStatusPlace(UIView *host, UISlider *slider) {
    SGRPlayerStatusLabel *label = objc_getAssociatedObject(host, &kLabelKey);
    if (!label) {
        label = [SGRPlayerStatusLabel new];
        objc_setAssociatedObject(host, &kLabelKey, label, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        sg_label = label;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            // Posted on the main thread; the label in use is the latest made.
            void (^onMain)(NSNotification *) = ^(NSNotification *n) { dispatch_async(dispatch_get_main_queue(), ^{ refresh(); }); };
            [NSNotificationCenter.defaultCenter addObserverForName:SGAutoMixMixingDidChangeNotification object:nil queue:nil usingBlock:onMain];
            [NSNotificationCenter.defaultCenter addObserverForName:SGSingChangedNotification object:nil queue:nil usingBlock:onMain];
        });
        refresh();
    }
    if (label.superview != host) [host addSubview:label];
    else if (host.subviews.lastObject != label) [host bringSubviewToFront:label];
    NSString *text = label.text;
    CGSize size = text.length ? [label sizeThatFits:CGSizeMake(host.bounds.size.width, CGFLOAT_MAX)] : CGSizeZero;
    CGRect bar = slider ? [host convertRect:slider.bounds fromView:slider] : host.bounds;
    CGFloat y = MIN(CGRectGetMaxY(bar) + kLabelGap, MAX(0, host.bounds.size.height - size.height));
    CGFloat x = (CGRectGetMinX(bar) + CGRectGetMaxX(bar)) / 2 - size.width / 2;
    label.frame = CGRectMake(x, y, size.width, size.height);
}
