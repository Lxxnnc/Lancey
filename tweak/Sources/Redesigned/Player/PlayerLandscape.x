// Player redesign: the lyrics turn sideways with the phone onto a landscape screen of their own. The cover
// is on the left with the title, the artist and the controls under it, and the lines are on the right.
// A track without lines keeps the screen: the cover grows to the screen's height with the title and the
// controls beside it, until a track with lines comes on.
// The controls fade after a few seconds without a touch and come back at a tap, as in the player: the
// tap that brings them back lands on a clear shield over the screen, so it never seeks. The button beside
// the title turns the screen back to portrait, as VoiceOver's escape does, for a phone held flat or on its
// side; the screen stays shut then until the phone has stood upright again.
//
// A track with animated artwork (its Canvas, or Apple Music's animated cover: the sources and Low Data Mode
// of the player's own, SGMotionClipFor) has it play in place of the cover, on the left, from the screen's
// top to its bottom, fading into the blurred field on the right, with a shade at the foot for the controls.
// It is found by itself for every track, and a track with none keeps the cover as it was. A long press on it
// moves it: drag to reposition, pinch to zoom, a tap to finish. What was set is kept for that clip (by its
// file's name in the store) and applied each time it comes back, restarts included. Not under Reduce Motion
// or Low Power Mode; paused with the song.
//
// Spotify's iPhone Info.plist allows portrait only, and UIKit asks the app delegate's
// -application:supportedInterfaceOrientationsForWindow: in its place where there is one. So the delegate
// answers landscape for this screen's own window and portrait for every other, and the scene is asked to
// turn while the window is up. Spotify's own windows never turn.
#import <objc/runtime.h>
#import <AVFoundation/AVFoundation.h>
#import "Core/SGCore.h"
#import "Shared/AnimatedArtwork/AnimatedArtwork.h"
#import "Shared/Player/SGLastTrack.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/Lyrics/SGRKaraokeView.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Player/PlayerState.h"
#import "Player.h"

static const CGFloat kSide = 32, kCoverGap = 16, kControlSide = 44, kColumnShare = 0.38;
// The title and the controls beside the cover of a track without lines.
static const CGFloat kBareInfoWidth = 300, kBareControlsWidth = 200;
static const NSTimeInterval kLandscapeRest = 4;
// The clip's most zoom, and the share of the panel's width, at its right, where it fades into the field.
static const CGFloat kMaxZoom = 4, kFadeShare = 0.22;
// Where each clip's zoom and position are kept: its name -> [x, y, zoom], x and y as shares of the panel.
static NSString *const kFramingKey = @"spotifyglass.redesign.landscape.framing";
static const NSUInteger kFramingKept = 200;

static NSArray<NSNumber *> *savedFraming(NSString *name) {
    NSDictionary *all = [NSUserDefaults.standardUserDefaults dictionaryForKey:kFramingKey];
    NSArray *framing = name ? all[name] : nil;
    return [framing isKindOfClass:NSArray.class] && framing.count == 3 ? framing : nil;
}

// nil `framing` forgets the clip's.
static void saveFraming(NSString *name, NSArray<NSNumber *> *framing) {
    if (!name) return;
    NSMutableDictionary *all = [([NSUserDefaults.standardUserDefaults dictionaryForKey:kFramingKey] ?: @{}) mutableCopy];
    if (framing) all[name] = framing;
    else [all removeObjectForKey:name];
    while (all.count > kFramingKept) [all removeObjectForKey:all.allKeys.firstObject];
    [NSUserDefaults.standardUserDefaults setObject:all forKey:kFramingKey];
}

static UIView *pillOf(UIView *content, CGSize padding) {
    UIView *pill = [UIView new];
    pill.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    pill.userInteractionEnabled = NO;
    [pill addSubview:content];
    CGSize size = content.bounds.size;
    pill.bounds = CGRectMake(0, 0, size.width + 2 * padding.width, size.height + 2 * padding.height);
    content.center = CGPointMake(pill.bounds.size.width / 2, pill.bounds.size.height / 2);
    pill.layer.cornerRadius = pill.bounds.size.height / 2;
    return pill;
}

static UIWindow *sg_window;
// Shut from the screen: turning the phone again does not reopen it until it has stood upright.
static BOOL sg_shut;

#pragma mark - the screen

@interface SGRLandscapeLyricsController : UIViewController <SGPlayerStateObserver, UIGestureRecognizerDelegate>
@end

@implementation SGRLandscapeLyricsController {
    SGRArtworkField *_field;
    UIImageView *_cover;
    SGMarqueeLabel *_title, *_artist;
    UIStackView *_controls;
    UIButton *_play, *_close;
    UIView *_stage;   // the lines' own view: the karaoke view dims every sibling it has
    SGRKaraokeView *_lyrics;
    NSTimer *_rest;
    UITapGestureRecognizer *_hide;   // only while the controls are up
    UIView *_shield;                 // only while they are not: the touch that brings them back
    BOOL _bare;                      // the track playing has no lines: the cover takes the screen

    // The animated artwork: the panel it plays in, the picture inside (moved and zoomed), and what adjusts it.
    UIView *_host, *_content, *_outline, *_hint;
    UIButton *_reset;
    CALayer *_still;
    AVPlayerLayer *_clip;
    CAGradientLayer *_hostMask, *_shade;
    AVQueuePlayer *_motion;
    AVPlayerLooper *_looper;
    NSString *_clipTrack, *_clipName;   // the track looked up last; the playing clip's file name, nil for none
    BOOL _clipHadCanvas;
    NSUInteger _lookup;
    CGSize _clipSize;
    CGFloat _zoom, _panX, _panY, _zoomStart, _panStartX, _panStartY;
    BOOL _adjusting;
    UILongPressGestureRecognizer *_press;
    UIPanGestureRecognizer *_drag;
    UIPinchGestureRecognizer *_pinch;
    UITapGestureRecognizer *_finish;
}

// Portrait once the screen is on its way out, or the scene could not turn back while it fades.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return sg_window.rootViewController == self ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait;
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}

// A glyph in a 44pt square, so the touch is as large as the default control whatever the glyph's size.
static UIButton *controlButton(NSString *symbol, CGFloat size, NSString *label, SEL action, id target) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightBold]] forState:UIControlStateNormal];
    button.tintColor = UIColor.whiteColor;
    button.accessibilityLabel = label;
    [button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [button.widthAnchor constraintEqualToConstant:kControlSide].active = YES;
    [button.heightAnchor constraintEqualToConstant:kControlSide].active = YES;
    return button;
}

// The title and the artist at the phone's text size, capped where the column still holds a cover.
- (void)applyFonts {
    _title.font = SGRFont(UIFontTextStyleTitle3, UIFontWeightBold, UIContentSizeCategoryExtraExtraExtraLarge);
    _artist.font = SGRFont(UIFontTextStyleCallout, UIFontWeightRegular, UIContentSizeCategoryExtraExtraExtraLarge);
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    [self applyFonts];
    [self.view setNeedsLayout];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    // The player's own field behind the screen, so the colors carry over from the portrait player.
    _field = [[SGRArtworkField alloc] initWithFrame:self.view.bounds];
    _field.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _field.showsBackdrop = YES;
    _field.fluid = YES;
    NSString *identity = nil;
    UIImage *art = SGRNowPlayingArtwork(NULL, &identity);
    if (art) [_field setArtwork:art identity:identity animated:NO];
    [self.view addSubview:_field];

    [self buildMotionViews];

    _cover = [UIImageView new];
    _cover.contentMode = UIViewContentModeScaleAspectFill;
    _cover.clipsToBounds = YES;
    _cover.layer.cornerRadius = SGRRadiusArtwork;
    _cover.layer.cornerCurve = kCACornerCurveContinuous;
    _cover.image = art;
    [self.view addSubview:_cover];

    // A title or artist too long for the column scrolls, as the player's own do.
    _title = [SGMarqueeLabel new];
    _title.textColor = UIColor.whiteColor;
    _artist = [SGMarqueeLabel new];
    _artist.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    [self applyFonts];
    [self.view addSubview:_title];
    [self.view addSubview:_artist];
    // Where the Music app keeps a song's ⋯: the way back to the player, for a phone that is not turned back.
    _close = controlButton(@"arrow.down.right.and.arrow.up.left", 17, @"Exit full screen", @selector(turnBack), self);
    [self.view addSubview:_close];

    _play = controlButton(@"pause.fill", 30, @"Pause", @selector(togglePlay), self);
    _controls = [[UIStackView alloc] initWithArrangedSubviews:@[
        controlButton(@"backward.fill", 24, @"Previous track", @selector(previous), self), _play,
        controlButton(@"forward.fill", 24, @"Next track", @selector(next), self),
    ]];
    _controls.distribution = UIStackViewDistributionEqualSpacing;
    _controls.alignment = UIStackViewAlignmentCenter;
    [self.view addSubview:_controls];

    _stage = [UIView new];
    [self.view addSubview:_stage];
    _lyrics = [[SGRKaraokeView alloc] initWithFrame:CGRectZero];
    _lyrics.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_stage addSubview:_lyrics];
    __weak SGRLandscapeLyricsController *weakSelf = self;
    _lyrics.browsingBegan = ^{ [weakSelf rest]; };

    _hide = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(rest)];
    [self.view addGestureRecognizer:_hide];
    _shield = [[UIView alloc] initWithFrame:self.view.bounds];
    _shield.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _shield.accessibilityElementsHidden = YES;
    [_shield addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(wake)]];
    [_shield addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(wake)]];
    [self buildAdjustViews];
    [self updateBare:YES];
    SGAddPlayerStateObserver(self);
    [self playerStateDidChange:SGPlayerState()];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(artworkChanged)
                                               name:SGRNowPlayingArtworkDidChangeNotification object:nil];
    // The shield is hidden from VoiceOver, so turning it on brings the controls back and keeps them.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(wake)
                                               name:UIAccessibilityVoiceOverStatusDidChangeNotification object:nil];
}

- (void)dealloc {
    [_motion pause];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_rest invalidate];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect safe = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat column = round(safe.size.width * kColumnShare);
    CGFloat left = CGRectGetMinX(safe) + kSide;
    CGFloat titleHeight = ceil(_title.font.lineHeight), artistHeight = ceil(_artist.font.lineHeight);
    CGFloat textHeight = MAX(titleHeight + artistHeight, kControlSide), controlsHeight = kControlSide;
    CGFloat side = MIN(column - kSide, safe.size.height - 2 * kSide - textHeight - controlsHeight - 2 * kCoverGap);
    CGFloat top = CGRectGetMidY(safe) - (side + kCoverGap + textHeight + kCoverGap + controlsHeight) / 2;
    _cover.frame = CGRectMake(left, top, side, side);
    // The close button at the text's trailing end, its glyph (about 20pt in the 44pt square) at the cover's edge.
    CGFloat textTop = CGRectGetMaxY(_cover.frame) + kCoverGap;
    _close.frame = CGRectMake(left + side - kControlSide + 12, textTop + (textHeight - kControlSide) / 2, kControlSide, kControlSide);
    _title.frame = CGRectMake(left, textTop + (textHeight - titleHeight - artistHeight) / 2, side - kControlSide, titleHeight);
    _artist.frame = CGRectMake(left, CGRectGetMaxY(_title.frame), side - kControlSide, artistHeight);
    _controls.frame = CGRectMake(left + side * 0.1, textTop + textHeight + kCoverGap, side * 0.8, controlsHeight);
    CGFloat linesLeft = left + side + kSide;
    _stage.frame = CGRectMake(linesLeft, CGRectGetMinY(safe), CGRectGetMaxX(safe) - linesLeft, safe.size.height);
    _lyrics.frame = _stage.bounds;
    [self layoutMotionIn:safe];
    if (!_bare) return;

    // The cover at the screen's height and the title and controls beside it, the two centered as one. The
    // lines keep their place above, so they come back from where they will stand.
    side = safe.size.height - 2 * kSide;
    CGFloat info = MIN(kBareInfoWidth, safe.size.width - 3 * kSide - side);
    CGFloat x = CGRectGetMidX(safe) - (side + kSide + info) / 2;
    _cover.frame = CGRectMake(x, CGRectGetMidY(safe) - side / 2, side, side);
    CGFloat infoLeft = x + side + kSide;
    textTop = CGRectGetMidY(safe) - (textHeight + kCoverGap + controlsHeight) / 2;
    _close.frame = CGRectMake(infoLeft + info - kControlSide + 12, textTop + (textHeight - kControlSide) / 2, kControlSide, kControlSide);
    _title.frame = CGRectMake(infoLeft, textTop + (textHeight - titleHeight - artistHeight) / 2, info - kControlSide, titleHeight);
    _artist.frame = CGRectMake(infoLeft, CGRectGetMaxY(_title.frame), info - kControlSide, artistHeight);
    _controls.frame = CGRectMake(infoLeft, textTop + textHeight + kCoverGap, MIN(kBareControlsWidth, info), controlsHeight);
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self restartRest];
}

// The window comes up clear and fades in as the scene turns, so the screen is never seen laid out upright.
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    UIWindow *window = self.view.window;
    if (!window || window != sg_window || size.width <= size.height) return;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        window.alpha = 1;
    } completion:nil];
}

- (void)artworkChanged {
    NSString *identity = nil;
    UIImage *art = SGRNowPlayingArtwork(NULL, &identity);
    [self lookUpClip];
    if (!art) return;
    // On the field's clock, so the cover and the colors behind it change as one.
    UIImageView *cover = _cover;
    [UIView transitionWithView:cover duration:SGRCrossfade options:UIViewAnimationOptionTransitionCrossDissolve
                    animations:^{ cover.image = art; } completion:nil];
    [_field setArtwork:art identity:identity animated:YES];
}

// Lines in: the lines' layout at once. None (the player's own verdict, after its grace): the cover's.
// Otherwise the layout stays, so a track change does not flash between the two. A track change alone never
// takes the lines away: the player may not have heard of it yet, and would still count the last one's grace.
- (void)updateBare:(BOOL)mayGoBare {
    BOOL bare = _bare;
    if (SGRPlayerLyricsAvailable()) bare = NO;
    else if (mayGoBare && SGRPlayerLyricsNone()) bare = YES;
    if (bare == _bare) return;
    _bare = bare;
    SGLog(@"redesign player: landscape %@", bare ? @"without lines, the cover takes the screen" : @"with lines");
    // The lines leave the window while they are away, so their display link stops with them.
    if (!bare) [self.view insertSubview:_stage aboveSubview:_controls];
    UIView *stage = _stage;
    void (^change)(void) = ^{
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        stage.alpha = bare ? 0 : 1;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        if (self->_bare) [stage removeFromSuperview];
    };
    if (self.view.window) SGRAnimateLayout(self.view, change, done);
    else {
        change();
        done(YES);
    }
    // Without lines there is nothing to read past the controls, so they stay.
    if (bare) [self wake];
    else [self restartRest];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!state) return;
    [self updateBare:NO];
    _title.text = state.track.trackTitle;
    _artist.text = state.track.artistName;
    [_play setImage:[UIImage systemImageNamed:state.isPaused ? @"play.fill" : @"pause.fill" withConfiguration:
        [UIImageSymbolConfiguration configurationWithPointSize:30 weight:UIImageSymbolWeightBold]] forState:UIControlStateNormal];
    _play.accessibilityLabel = state.isPaused ? @"Play" : @"Pause";
    _field.motionHeld = state.isPaused;
    if (state.isPaused) [_motion pause];
    else if (_clipName) [_motion play];
    // A Canvas that came after the track gets the clip looked up again.
    if (_clipTrack && !_clipName && !_clipHadCanvas && SGShownTrackNow().canvasURL) _clipTrack = nil;
    [self lookUpClip];
    // A pause brings the controls back and keeps them; playing again, from here or anywhere, starts the
    // clock. The tap on the play button cannot: the state saying so arrives a beat after it.
    if (state.isPaused) [self setControlsShown:YES];
    else if (!_rest && !_shield.superview) [self restartRest];
}

#pragma mark - controls

- (id<SPTPlayer>)player {
    id player = SGKaraokePlayer();
    return [player conformsToProtocol:@protocol(SPTPlayer)] || [player respondsToSelector:@selector(pause:)] ? player : nil;
}

- (void)togglePlay {
    id<SPTPlayer> player = self.player;
    if (SGPlayerState().isPaused) [player resume:nil];
    else [player pause:nil];
    [self restartRest];
}

- (void)previous {
    [self.player skipToPreviousTrackWithOptions:nil];
    [self restartRest];
}

- (void)next {
    [self.player skipToNextTrackWithOptions:nil];
    [self restartRest];
}

- (void)turnBack {
    sg_shut = YES;
    SGRPlayerShowLandscape(NO);
}

// VoiceOver's two-finger scrub.
- (BOOL)accessibilityPerformEscape {
    [self turnBack];
    return YES;
}

// The lines on their own, unless VoiceOver needs the controls to be there.
- (void)rest {
    if (!_adjusting && !_bare && !UIAccessibilityIsVoiceOverRunning()) [self setControlsShown:NO];
}

- (void)wake {
    [self setControlsShown:YES];
}

- (void)setControlsShown:(BOOL)shown {
    [_rest invalidate];
    _rest = nil;
    _hide.enabled = shown;
    if (shown) [_shield removeFromSuperview];
    else if (!_shield.superview) {
        _shield.frame = self.view.bounds;
        [self.view addSubview:_shield];
    }
    // Back at a tap with the Kit's response, from where a fade out is; they go with the slow fade, as the
    // portrait player's do (PlayerLyrics.x).
    SGRAnimate(shown ? SGRMotionRespond : SGRMotionFade, ^{
        for (UIView *view in @[self->_controls, self->_close, self->_title, self->_artist]) view.alpha = shown ? 1 : 0;
        self->_lyrics.extrasHidden = !shown;
    }, nil);
    if (shown) [self restartRest];
}

- (void)restartRest {
    [_rest invalidate];
    _rest = nil;
    if (_adjusting || _bare || !SGEnabled(SGRKeyLyricsAutoHide) || SGPlayerState().isPaused || UIAccessibilityIsVoiceOverRunning()) return;
    __weak SGRLandscapeLyricsController *weakSelf = self;
    _rest = [NSTimer scheduledTimerWithTimeInterval:kLandscapeRest repeats:NO block:^(NSTimer *timer) {
        // A sheet over the lines (a line's meanings) keeps them up, and the clock runs again behind it.
        SGRLandscapeLyricsController *strongSelf = weakSelf;
        if (strongSelf.presentedViewController) [strongSelf restartRest];
        else [strongSelf rest];
    }];
}

#pragma mark - the animated artwork

- (void)buildMotionViews {
    _host = [UIView new];
    _host.alpha = 0;
    _host.userInteractionEnabled = NO;
    _host.accessibilityElementsHidden = YES;
    _hostMask = [CAGradientLayer layer];
    _hostMask.startPoint = CGPointMake(0, 0.5);
    _hostMask.endPoint = CGPointMake(1, 0.5);
    _hostMask.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
    _hostMask.locations = @[@0, @(1 - kFadeShare), @1];
    _host.layer.mask = _hostMask;
    _content = [UIView new];
    [_host addSubview:_content];
    // The poster is the layer the video draws in, so there is a picture from the first frame.
    _still = [CALayer layer];
    _still.contentsGravity = kCAGravityResizeAspectFill;
    _clip = [AVPlayerLayer layer];
    _clip.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [_still addSublayer:_clip];
    [_content.layer addSublayer:_still];
    // The foot is darker under the title and the controls.
    _shade = [CAGradientLayer layer];
    _shade.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:0.6].CGColor];
    _shade.locations = @[@0.45, @1];
    [_host.layer addSublayer:_shade];
    [self.view addSubview:_host];
    _zoom = 1;
}

// The pieces that adjust it, above everything else.
- (void)buildAdjustViews {
    _outline = [UIView new];
    _outline.userInteractionEnabled = NO;
    _outline.alpha = 0;
    _outline.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.85].CGColor;
    _outline.layer.borderWidth = 2;
    _outline.layer.cornerRadius = 24;
    _outline.layer.cornerCurve = kCACornerCurveContinuous;
    [self.view addSubview:_outline];

    UILabel *label = [UILabel new];
    label.text = @"Drag to move \u00B7 Pinch to zoom \u00B7 Tap to finish";
    label.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    label.textColor = UIColor.whiteColor;
    [label sizeToFit];
    _hint = pillOf(label, CGSizeMake(16, 8));
    _hint.alpha = 0;
    [self.view addSubview:_hint];

    UIButtonConfiguration *configuration = [UIButtonConfiguration plainButtonConfiguration];
    configuration.title = @"Reset";
    configuration.baseForegroundColor = UIColor.whiteColor;
    configuration.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    configuration.background.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(8, 16, 8, 16);
    _reset = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    [_reset addTarget:self action:@selector(resetFraming) forControlEvents:UIControlEventTouchUpInside];
    [_reset sizeToFit];
    _reset.alpha = 0;
    _reset.userInteractionEnabled = NO;
    [self.view addSubview:_reset];

    _press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(pressed:)];
    _drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragged:)];
    _pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)];
    _finish = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(finishAdjusting)];
    for (UIGestureRecognizer *gesture in @[_press, _drag, _pinch, _finish]) {
        gesture.delegate = self;
        [self.view addGestureRecognizer:gesture];
    }
}

// The panel from the screen's top to its bottom: out to a little past the lines' left edge, which is
// where it fades out. Without lines it takes more of the screen.
- (void)layoutMotionIn:(CGRect)safe {
    CGRect bounds = self.view.bounds;
    CGFloat width = _bare ? round(bounds.size.width * 0.55) : MIN(bounds.size.width, CGRectGetMinX(_stage.frame) + kSide * 0.75);
    _host.transform = CGAffineTransformIdentity;
    _host.frame = CGRectMake(0, 0, width, bounds.size.height);
    _content.transform = CGAffineTransformIdentity;
    _content.frame = _host.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _hostMask.frame = _host.bounds;
    _shade.frame = _host.bounds;
    // The picture fills the panel and runs over its edges where the clip's shape is not the panel's, so
    // moving it has room.
    CGSize clip = _clipSize.width > 0 && _clipSize.height > 0 ? _clipSize : CGSizeMake(3, 4);
    CGFloat fill = MAX(width / clip.width, bounds.size.height / clip.height);
    CGSize shown = CGSizeMake(clip.width * fill, clip.height * fill);
    _still.frame = CGRectMake((width - shown.width) / 2, (bounds.size.height - shown.height) / 2, shown.width, shown.height);
    _clip.frame = _still.bounds;
    [CATransaction commit];
    [self applyFraming];
    _outline.frame = CGRectInset(_host.frame, 2, 2);
    CGFloat gap = 8, total = _hint.bounds.size.width + gap + _reset.bounds.size.width;
    CGFloat x = CGRectGetMidX(bounds) - total / 2, y = CGRectGetMinY(safe) + 12;
    _hint.frame = CGRectMake(x, y, _hint.bounds.size.width, _hint.bounds.size.height);
    _reset.frame = CGRectMake(CGRectGetMaxX(_hint.frame) + gap, y, _reset.bounds.size.width, _hint.bounds.size.height);
}

// The zoom and the shares of the panel the picture is moved by, kept to what leaves no gap at an edge.
- (void)applyFraming {
    CGSize size = _host.bounds.size;
    if (size.width <= 0 || size.height <= 0) return;
    _zoom = MIN(MAX(_zoom, 1), kMaxZoom);
    CGFloat roomX = MAX(0, (_still.bounds.size.width * _zoom - size.width) / 2);
    CGFloat roomY = MAX(0, (_still.bounds.size.height * _zoom - size.height) / 2);
    CGFloat x = MIN(MAX(_panX * size.width, -roomX), roomX), y = MIN(MAX(_panY * size.height, -roomY), roomY);
    _panX = x / size.width;
    _panY = y / size.height;
    _content.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(_zoom, _zoom), CGAffineTransformMakeTranslation(x, y));
}

- (void)lookUpClip {
    SGShownTrack *shown = SGShownTrackNow();
    NSString *track = shown.uri;
    if (!track || SGRReduceMotion() || NSProcessInfo.processInfo.lowPowerModeEnabled) {
        _clipTrack = nil;
        [self dropClip];
        return;
    }
    if ([track isEqualToString:_clipTrack]) return;
    _clipTrack = track;
    _clipHadCanvas = shown.canvasURL != nil;
    NSUInteger lookup = ++_lookup;
    __weak SGRLandscapeLyricsController *weakSelf = self;
    SGMotionClipFor(track, shown.canvasURL, shown.artist, shown.album, SGMotionTall, SGMotionPixels(), ^(NSURL *file, NSString *source) {
        SGRLandscapeLyricsController *strongSelf = weakSelf;
        if (!strongSelf || lookup != strongSelf->_lookup) return;
        if (!file) {
            [strongSelf dropClip];
            return;
        }
        SGMotionPoster(file, ^(UIImage *poster) {
            if (lookup != strongSelf->_lookup) return;
            if (!poster || poster.size.width <= 0) {
                [strongSelf dropClip];
                return;
            }
            SGLog(@"redesign player: landscape animated artwork from %@, %@", source, file.lastPathComponent);
            [strongSelf playClip:file poster:poster];
        });
    });
}

- (void)playClip:(NSURL *)file poster:(UIImage *)poster {
    if (_adjusting) [self finishAdjusting];
    [_motion pause];
    AVQueuePlayer *player = [AVQueuePlayer new];
    player.muted = YES;
    _looper = [AVPlayerLooper playerLooperWithPlayer:player templateItem:[AVPlayerItem playerItemWithURL:file]];
    _motion = player;
    _clip.player = player;
    _still.contents = (__bridge id)poster.CGImage;
    _clipSize = poster.size;
    _clipName = file.lastPathComponent;
    NSArray<NSNumber *> *framing = savedFraming(_clipName);
    _panX = framing ? framing[0].doubleValue : 0;
    _panY = framing ? framing[1].doubleValue : 0;
    _zoom = framing ? framing[2].doubleValue : 1;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    if (!SGPlayerState().isPaused) [player play];
    UIView *host = _host;
    UIImageView *cover = _cover;
    [UIView animateWithDuration:SGRCrossfade animations:^{
        host.alpha = 1;
        cover.alpha = 0;
    }];
}

- (void)dropClip {
    if (!_clipName && !_motion) return;
    if (_adjusting) [self finishAdjusting];
    _lookup++;
    _clipName = nil;
    [_motion pause];
    UIView *host = _host;
    UIImageView *cover = _cover;
    [UIView animateWithDuration:SGRCrossfade animations:^{
        host.alpha = 0;
        cover.alpha = 1;
    } completion:^(BOOL finished) {
        if (!self->_clipName) {
            self->_clip.player = nil;
            self->_looper = nil;
            self->_motion = nil;
        }
    }];
}

#pragma mark - adjusting it

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture == _press) return _clipName && CGRectContainsPoint(_host.frame, [gesture locationInView:self.view]);
    if (gesture == _drag || gesture == _pinch || gesture == _finish) return _adjusting;
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    BOOL mine = (gesture == _drag || gesture == _pinch) && (other == _drag || other == _pinch);
    return mine || (_adjusting && (gesture == _press || other == _press));
}

- (void)pressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan || _adjusting || !_clipName) return;
    _adjusting = YES;
    [self setControlsShown:YES];
    _hide.enabled = NO;
    [_rest invalidate];
    _rest = nil;
    _reset.userInteractionEnabled = YES;
    [UIImpactFeedbackGenerator.new impactOccurred];
    [UIView animateWithDuration:0.2 animations:^{
        self->_outline.alpha = self->_hint.alpha = self->_reset.alpha = 1;
    }];
}

- (void)finishAdjusting {
    if (!_adjusting) return;
    _adjusting = NO;
    [self saveCurrentFraming];
    _reset.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.2 animations:^{
        self->_outline.alpha = self->_hint.alpha = self->_reset.alpha = 0;
    }];
    [self wake];
}

- (void)saveCurrentFraming {
    if (!_clipName) return;
    BOOL plain = fabs(_panX) < 0.0005 && fabs(_panY) < 0.0005 && fabs(_zoom - 1) < 0.0005;
    saveFraming(_clipName, plain ? nil : @[@(_panX), @(_panY), @(_zoom)]);
}

- (void)dragged:(UIPanGestureRecognizer *)gesture {
    CGSize size = _host.bounds.size;
    if (!_adjusting || size.width <= 0) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _panStartX = _panX;
        _panStartY = _panY;
    }
    CGPoint move = [gesture translationInView:self.view];
    _panX = _panStartX + move.x / size.width;
    _panY = _panStartY + move.y / size.height;
    [self applyFraming];
    if (gesture.state == UIGestureRecognizerStateEnded) [self saveCurrentFraming];
}

- (void)pinched:(UIPinchGestureRecognizer *)gesture {
    if (!_adjusting) return;
    if (gesture.state == UIGestureRecognizerStateBegan) _zoomStart = _zoom;
    _zoom = _zoomStart * gesture.scale;
    [self applyFraming];
    if (gesture.state == UIGestureRecognizerStateEnded) [self saveCurrentFraming];
}

- (void)resetFraming {
    _panX = _panY = 0;
    _zoom = 1;
    saveFraming(_clipName, nil);
    [UIView animateWithDuration:0.25 animations:^{ [self applyFraming]; }];
}

@end

#pragma mark - turning

static UIInterfaceOrientationMask (*sg_origOrientations)(id, SEL, UIApplication *, UIWindow *);

static UIInterfaceOrientationMask orientationsFor(id self, SEL _cmd, UIApplication *application, UIWindow *window) {
    if (window && window == sg_window) return UIInterfaceOrientationMaskLandscape;
    return sg_origOrientations ? sg_origOrientations(self, _cmd, application, window) : UIInterfaceOrientationMaskPortrait;
}

// The delegate's own answer stays for every window but the landscape one; one that has none answers
// portrait, which is what the Info.plist said.
static void answerForOrientations(void) {
    static BOOL done;
    id delegate = UIApplication.sharedApplication.delegate;
    if (done || !delegate) return;
    done = YES;
    SEL selector = @selector(application:supportedInterfaceOrientationsForWindow:);
    Method method = class_getInstanceMethod([delegate class], selector);
    if (method) sg_origOrientations = (void *)method_setImplementation(method, (IMP)orientationsFor);
    else class_addMethod([delegate class], selector, (IMP)orientationsFor, "Q@:@@");
    SGLog(@"redesign player: landscape lyrics answer for %@ (%@)", NSStringFromClass([delegate class]), method ? @"its own answer kept" : @"portrait otherwise");
}

// A landscape window still clear when no turn is coming to fade it in.
static void reveal(UIWindow *window) {
    if (window && window == sg_window && window.alpha < 1) SGRAnimate(SGRMotionFade, ^{ window.alpha = 1; }, nil);
}

static void requestOrientations(UIWindowScene *scene, UIInterfaceOrientationMask mask) {
    __weak UIWindow *window = sg_window;
    if (@available(iOS 16.0, *)) {
        UIWindowSceneGeometryPreferencesIOS *preferences = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
        [scene requestGeometryUpdateWithPreferences:preferences errorHandler:^(NSError *error) {
            SGLog(@"redesign player: the scene did not turn: %@", error.localizedDescription);
            dispatch_async(dispatch_get_main_queue(), ^{ reveal(window); });
        }];
    }
}

void SGRPlayerLandscapeLinesChanged(void) {
    id screen = sg_window.rootViewController;
    if ([screen isKindOfClass:SGRLandscapeLyricsController.class]) [screen updateBare:YES];
}

void SGRPlayerShowLandscape(BOOL show) {
    UIWindowScene *scene = (UIWindowScene *)UIApplication.sharedApplication.connectedScenes.anyObject;
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    if (show && !sg_window) {
        answerForOrientations();
        sg_window = [[UIWindow alloc] initWithWindowScene:scene];
        sg_window.windowLevel = UIWindowLevelNormal + 1;
        // The window is the mod's own, so what it presents (Sing's alerts, a line's meanings) is dark too.
        sg_window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        sg_window.alpha = 0;
        sg_window.rootViewController = [SGRLandscapeLyricsController new];
        [sg_window makeKeyAndVisible];
        requestOrientations(scene, UIInterfaceOrientationMaskLandscape);
        if (UIInterfaceOrientationIsLandscape(scene.interfaceOrientation)) reveal(sg_window);
        SGLog(@"redesign player: the lyrics turn sideways");
    } else if (!show && sg_window) {
        UIWindow *window = sg_window;
        sg_window = nil;
        window.userInteractionEnabled = NO;
        // A sheet up over the lines (a line's meanings) goes with them, or it would be left on a hidden window.
        [window.rootViewController dismissViewControllerAnimated:NO completion:nil];
        if (@available(iOS 16.0, *)) [window.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
        requestOrientations(scene, UIInterfaceOrientationMaskPortrait);
        // Faded out as the scene turns back; the player is key again once it is gone, unless the lines came
        // back meanwhile.
        SGRAnimate(SGRMotionFade, ^{ window.alpha = 0; }, ^(BOOL finished) {
            window.hidden = YES;
            if (sg_window) return;
            for (UIWindow *other in scene.windows) {
                if (other != window && !other.hidden && other.windowLevel == UIWindowLevelNormal) {
                    [other makeKeyWindow];
                    break;
                }
            }
        });
        SGLog(@"redesign player: the lyrics turn back");
    }
}

static void orientationChanged(void) {
    UIDeviceOrientation orientation = UIDevice.currentDevice.orientation;
    if (UIDeviceOrientationIsLandscape(orientation)) {
        if (!sg_shut && SGEnabled(SGRKeyLyricsLandscape) && SGRPlayerLyricsOpen()) SGRPlayerShowLandscape(YES);
    } else if (orientation == UIDeviceOrientationPortrait) {
        sg_shut = NO;
        SGRPlayerShowLandscape(NO);
    }
}

%ctor {
    if (!SGRedesignedUI()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
        [NSNotificationCenter.defaultCenter addObserverForName:UIDeviceOrientationDidChangeNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) { orientationChanged(); }];
    });
}
