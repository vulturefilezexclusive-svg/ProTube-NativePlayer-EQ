// PTPlayerViewController.m — YouTube-like native watch screen for ProTube.
// Pure ObjC + C, ARC, iOS 16.4+. No Swift, no substrate, no storyboards.
// Contract: PTCommon.h (PTExtractor / PTEQEngine / PTEQPanel / kill switches).
//
// Layout of this file:
//   1. Lifecycle + view construction (chrome, error view, gestures)
//   2. Extraction -> AVPlayer/AVPlayerLayer setup (+ EQ attach, autoplay)
//   3. Playback controls (play/pause, scrub, seek ripples, chrome auto-hide)
//   4. Settings sheet (speed / quality / captions), fullscreen, PiP
//   5. Background audio + Now Playing + remote commands
//   6. KVO / notifications / teardown
#import "PTCommon.h"
#import "PTDiagnostics.h"        // +log: / +exportFileURL (sibling builder)
// AVKit is not in the workflow's linked frameworks, so declare the PiP
// controller interface locally and resolve the class at runtime.
@interface AVPictureInPictureController : NSObject
+ (BOOL)isPictureInPictureSupported;
- (instancetype)initWithPlayerLayer:(AVPlayerLayer *)playerLayer;
@property (nonatomic, weak) id delegate;
@property (nonatomic) BOOL canStartPictureInPictureAutomaticallyFromInline;
@property (nonatomic, readonly, getter=isPictureInPictureActive) BOOL pictureInPictureActive;
@property (nonatomic, readonly, getter=isPictureInPicturePossible) BOOL pictureInPicturePossible;
- (void)startPictureInPicture;
- (void)stopPictureInPicture;
@end
#import <MediaPlayer/MediaPlayer.h> // MPNowPlayingInfoCenter / MPRemoteCommandCenter
#import <QuartzCore/QuartzCore.h>

static void *PTKVOContextPlayer = &PTKVOContextPlayer;
static void *PTKVOContextItem = &PTKVOContextItem;

static NSString *PTFormatTime(double seconds) {
    if (!isfinite(seconds) || seconds < 0) return @"--:--";
    long total = (long)llround(seconds);
    long h = total / 3600;
    long m = (total % 3600) / 60;
    long s = total % 60;
    if (h > 0) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", h, m, s];
    return [NSString stringWithFormat:@"%ld:%02ld", m, s];
}

@interface PTPlayerViewController () <UIGestureRecognizerDelegate>

// Identity / metadata (metadata keys per PTCommon.h)
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, copy) NSString *videoTitle;
@property (nonatomic, copy) NSString *videoAuthor;
@property (nonatomic, copy) NSString *thumbnailURLString;
@property (nonatomic) double metadataDuration; // seconds, 0 if unknown

// Playback
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerItem *playerItem;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) id timeObserver; // periodic observer token
@property (nonatomic) float desiredRate;       // survives pause/resume, default 1
@property (nonatomic) double preferredPeakBitRate; // 0 = Auto
@property (nonatomic) BOOL captionsEnabled;
@property (nonatomic) BOOL ended;
@property (nonatomic) BOOL scrubbing;
@property (nonatomic) BOOL wasPlayingBeforeScrub;
@property (nonatomic) BOOL fetching;
@property (nonatomic) BOOL tornDown;
@property (nonatomic) NSUInteger fetchGeneration; // drops stale extractor/artwork results

// PiP
@property (nonatomic, strong) AVPictureInPictureController *pipController;

// Now Playing artwork (kept so periodic updates don't drop it)
@property (nonatomic, strong) MPMediaItemArtwork *nowPlayingArtwork;
// Remote-command target tokens, removed in teardown
@property (nonatomic, strong) NSMutableArray *remoteCommandTokens;

// Views
@property (nonatomic, strong) UIView *playerContainer;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIView *chromeView;   // top bar + center + bottom bar
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *centerButton;
@property (nonatomic, strong) UILabel *currentTimeLabel;
@property (nonatomic, strong) UILabel *durationLabel;
@property (nonatomic, strong) UISlider *progressSlider;
@property (nonatomic, strong) UIProgressView *bufferedProgressView;
@property (nonatomic, strong) UIButton *fullscreenButton;
@property (nonatomic, strong) UIButton *settingsButton;
@property (nonatomic, strong) UILabel *rippleLabel;
@property (nonatomic, strong) UIView *errorView;
@property (nonatomic, strong) UILabel *errorLabel;
@property (nonatomic, strong) NSTimer *chromeHideTimer;
@property (nonatomic) BOOL chromeVisible;

- (void)buildInterface;
- (void)fetchAndPlay;
- (void)setupPlayerWithURL:(NSURL *)url metadata:(NSDictionary *)metadata;
- (void)finishSetupWithAsset:(AVURLAsset *)asset;
- (void)showError:(NSError *)error;
- (void)teardown;
- (void)togglePlayPause;
- (void)play;
- (void)pause;
- (void)seekBy:(double)deltaSeconds;
- (void)seekToSeconds:(double)seconds;
- (void)updatePlayPauseIcon;
- (void)updateTimeUI;
- (void)updateSpinner;
- (void)setChromeVisible:(BOOL)visible animated:(BOOL)animated;
- (void)scheduleChromeHide;
- (void)presentSettings;
- (void)toggleFullscreen;
- (void)startPictureInPicture;
- (void)configureAudioSession;
- (void)configureRemoteCommands;
- (void)updateNowPlaying;
- (void)loadArtworkIfNeeded;
- (double)durationSeconds;
- (double)currentSeconds;
- (BOOL)isPlaying;

@end

@implementation PTPlayerViewController

#pragma mark - Init / lifecycle

- (instancetype)initWithVideoID:(NSString *)videoID {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _videoID = [videoID copy];
        _desiredRate = 1.0f;
        _preferredPeakBitRate = 0; // Auto
        _chromeVisible = YES;
        _remoteCommandTokens = [NSMutableArray array];
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    [self buildInterface];
    [self configureAudioSession];
    [self fetchAndPlay];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [PTDiagnostics log:@"player present videoID=%@", self.videoID];
    [self setChromeVisible:YES animated:NO];
    [self scheduleChromeHide];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    // Pause + full teardown only when actually leaving (dismiss/pop),
    // not when a sheet (EQ panel / settings) is presented over us.
    if (self.isBeingDismissed || self.isMovingFromParentViewController) {
        [self teardown];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.playerLayer.frame = self.playerContainer.bounds;
}

- (void)dealloc {
    [self teardown];
}

// Player supports every orientation; fullscreen toggling is done by
// requesting a geometry update on the window scene (see -toggleFullscreen).
// NOTE: the host app's Info.plist / root VC may still restrict rotation;
// that is outside this dylib's control and failures are only logged.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (BOOL)prefersStatusBarHidden {
    return !self.chromeVisible;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

#pragma mark - Interface construction

- (UIButton *)iconButtonWithSymbol:(NSString *)symbolName
                              size:(CGFloat)pointSize
                            action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:pointSize
                                                        weight:UIImageSymbolWeightSemibold];
    [button setImage:[UIImage systemImageNamed:symbolName withConfiguration:config]
            forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

- (void)buildInterface {
    UIView *root = self.view;
    UILayoutGuide *safe = root.safeAreaLayoutGuide;

    // --- Video surface (full-bleed, under everything) ---
    self.playerContainer = [[UIView alloc] init];
    self.playerContainer.backgroundColor = [UIColor blackColor];
    self.playerContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:self.playerContainer];
    [NSLayoutConstraint activateConstraints:@[
        [self.playerContainer.topAnchor constraintEqualToAnchor:root.topAnchor],
        [self.playerContainer.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [self.playerContainer.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [self.playerContainer.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
    ]];

    // --- Spinner ---
    self.spinner = [[UIActivityIndicatorView alloc]
        initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.color = [UIColor whiteColor];
    self.spinner.hidesWhenStopped = YES;
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:self.spinner];
    [NSLayoutConstraint activateConstraints:@[
        [self.spinner.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],
    ]];
    [self.spinner startAnimating];

    // --- Seek ripple label (-10s / +10s), repositioned per double-tap ---
    self.rippleLabel = [[UILabel alloc] init];
    self.rippleLabel.textColor = [UIColor whiteColor];
    self.rippleLabel.font = [UIFont boldSystemFontOfSize:28];
    self.rippleLabel.textAlignment = NSTextAlignmentCenter;
    self.rippleLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    self.rippleLabel.layer.cornerRadius = 36;
    self.rippleLabel.layer.masksToBounds = YES;
    self.rippleLabel.alpha = 0;
    self.rippleLabel.userInteractionEnabled = NO;
    self.rippleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:self.rippleLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.rippleLabel.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],
        [self.rippleLabel.widthAnchor constraintEqualToConstant:120],
        [self.rippleLabel.heightAnchor constraintEqualToConstant:72],
    ]];
    // Horizontal position is set by swapping this constraint on each ripple.
    // (Stored via associated layout: keep a leading constraint we can move.)
    NSLayoutConstraint *rippleX =
        [self.rippleLabel.centerXAnchor constraintEqualToAnchor:root.centerXAnchor];
    rippleX.identifier = @"PTRippleCenterX";
    rippleX.active = YES;

    // --- Chrome (auto-hiding overlay) ---
    self.chromeView = [[UIView alloc] init];
    self.chromeView.backgroundColor = [UIColor clearColor];
    self.chromeView.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:self.chromeView];
    [NSLayoutConstraint activateConstraints:@[
        [self.chromeView.topAnchor constraintEqualToAnchor:root.topAnchor],
        [self.chromeView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
        [self.chromeView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [self.chromeView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
    ]];

    [self buildTopBarWithSafeArea:safe];
    [self buildCenterButton];
    [self buildBottomBarWithSafeArea:safe];
    [self buildErrorView];
    [self installTapGestures];
    [root bringSubviewToFront:self.rippleLabel];
    [root bringSubviewToFront:self.spinner];
    [root bringSubviewToFront:self.errorView];
}

- (void)buildTopBarWithSafeArea:(UILayoutGuide *)safe {
    UIView *topBar = [[UIView alloc] init];
    topBar.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
    topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.chromeView addSubview:topBar];
    [NSLayoutConstraint activateConstraints:@[
        [topBar.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [topBar.bottomAnchor constraintEqualToAnchor:safe.topAnchor constant:52],
    ]];

    UIButton *closeButton = [self iconButtonWithSymbol:@"xmark"
                                                  size:20
                                                action:@selector(closeTapped)];
    closeButton.accessibilityLabel = @"Close";
    [topBar addSubview:closeButton];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    self.titleLabel.numberOfLines = 1;
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    self.titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:self.titleLabel];

    // Right cluster: [EQ] [PiP] [gear] — EQ/PiP only when their flags are on.
    UIStackView *rightStack = [[UIStackView alloc] init];
    rightStack.axis = UILayoutConstraintAxisHorizontal;
    rightStack.spacing = 14;
    rightStack.alignment = UIStackViewAlignmentCenter;
    rightStack.translatesAutoresizingMaskIntoConstraints = NO;
    [topBar addSubview:rightStack];

    if (PT_FLAG_EQ) {
        UIButton *eqButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [eqButton setTitle:@"EQ" forState:UIControlStateNormal];
        [eqButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        eqButton.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        eqButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18];
        eqButton.layer.cornerRadius = 8;
        eqButton.layer.masksToBounds = YES;
        eqButton.translatesAutoresizingMaskIntoConstraints = NO;
        [eqButton.widthAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [eqButton.heightAnchor constraintEqualToConstant:30].active = YES;
        eqButton.accessibilityLabel = @"Equalizer";
        [eqButton addTarget:self action:@selector(eqTapped)
           forControlEvents:UIControlEventTouchUpInside];
        eqButton.translatesAutoresizingMaskIntoConstraints = NO;
        [rightStack addArrangedSubview:eqButton];
    }
    if (PT_FLAG_PIP) {
        UIButton *pipButton = [self iconButtonWithSymbol:@"pip.enter"
                                                    size:20
                                                  action:@selector(pipTapped)];
        pipButton.accessibilityLabel = @"Picture in Picture";
        [rightStack addArrangedSubview:pipButton];
    }
    self.settingsButton = [self iconButtonWithSymbol:@"gearshape.fill"
                                                size:20
                                              action:@selector(settingsTapped)];
    self.settingsButton.accessibilityLabel = @"Settings";
    [rightStack addArrangedSubview:self.settingsButton];

    [NSLayoutConstraint activateConstraints:@[
        [closeButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [closeButton.centerYAnchor constraintEqualToAnchor:safe.topAnchor constant:26],
        [closeButton.widthAnchor constraintEqualToConstant:36],
        [closeButton.heightAnchor constraintEqualToConstant:36],

        [rightStack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [rightStack.centerYAnchor constraintEqualToAnchor:safe.topAnchor constant:26],

        [self.titleLabel.leadingAnchor constraintEqualToAnchor:closeButton.trailingAnchor constant:12],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:rightStack.leadingAnchor constant:-12],
        [self.titleLabel.centerYAnchor constraintEqualToAnchor:safe.topAnchor constant:26],
    ]];
}

- (void)buildCenterButton {
    self.centerButton = [self iconButtonWithSymbol:@"play.fill"
                                              size:34
                                            action:@selector(centerButtonTapped)];
    self.centerButton.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    self.centerButton.layer.cornerRadius = 36;
    self.centerButton.layer.masksToBounds = YES;
    self.centerButton.accessibilityLabel = @"Play or pause";
    [self.chromeView addSubview:self.centerButton];
    [NSLayoutConstraint activateConstraints:@[
        [self.centerButton.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.centerButton.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.centerButton.widthAnchor constraintEqualToConstant:72],
        [self.centerButton.heightAnchor constraintEqualToConstant:72],
    ]];
}

- (void)buildBottomBarWithSafeArea:(UILayoutGuide *)safe {
    UIView *bottomBar = [[UIView alloc] init];
    bottomBar.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
    bottomBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.chromeView addSubview:bottomBar];
    [NSLayoutConstraint activateConstraints:@[
        [bottomBar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [bottomBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [bottomBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [bottomBar.topAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-56],
    ]];

    self.currentTimeLabel = [[UILabel alloc] init];
    self.currentTimeLabel.text = @"0:00";
    self.currentTimeLabel.textColor = [UIColor whiteColor];
    self.currentTimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:13
                                                                 weight:UIFontWeightRegular];
    self.currentTimeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [bottomBar addSubview:self.currentTimeLabel];

    self.durationLabel = [[UILabel alloc] init];
    self.durationLabel.text = @"--:--";
    self.durationLabel.textColor = [UIColor whiteColor];
    self.durationLabel.font = [UIFont monospacedDigitSystemFontOfSize:13
                                                              weight:UIFontWeightRegular];
    self.durationLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [bottomBar addSubview:self.durationLabel];

    // Slider container so the buffered bar can sit behind the slider track.
    UIView *sliderContainer = [[UIView alloc] init];
    sliderContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [bottomBar addSubview:sliderContainer];

    self.bufferedProgressView = [[UIProgressView alloc]
        initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.bufferedProgressView.progressTintColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    self.bufferedProgressView.trackTintColor =
        [[UIColor whiteColor] colorWithAlphaComponent:0.25];
    self.bufferedProgressView.progress = 0;
    self.bufferedProgressView.translatesAutoresizingMaskIntoConstraints = NO;
    [sliderContainer addSubview:self.bufferedProgressView];

    self.progressSlider = [[UISlider alloc] init];
    self.progressSlider.minimumValue = 0;
    self.progressSlider.maximumValue = 1; // normalized; duration may be unknown/live
    self.progressSlider.value = 0;
    self.progressSlider.minimumTrackTintColor = [UIColor systemRedColor];
    self.progressSlider.maximumTrackTintColor = [UIColor clearColor]; // buffered bar shows through
    self.progressSlider.thumbTintColor = [UIColor systemRedColor];
    self.progressSlider.continuous = YES;
    self.progressSlider.accessibilityLabel = @"Seek";
    [self.progressSlider addTarget:self action:@selector(sliderTouchDown)
                  forControlEvents:UIControlEventTouchDown];
    [self.progressSlider addTarget:self action:@selector(sliderValueChanged)
                  forControlEvents:UIControlEventValueChanged];
    [self.progressSlider addTarget:self action:@selector(sliderTouchUp)
                  forControlEvents:(UIControlEventTouchUpInside |
                                    UIControlEventTouchUpOutside |
                                    UIControlEventTouchCancel)];
    self.progressSlider.translatesAutoresizingMaskIntoConstraints = NO;
    [sliderContainer addSubview:self.progressSlider];

    self.fullscreenButton =
        [self iconButtonWithSymbol:@"arrow.up.left.and.arrow.down.right"
                              size:18
                            action:@selector(fullscreenTapped)];
    self.fullscreenButton.accessibilityLabel = @"Fullscreen";
    [bottomBar addSubview:self.fullscreenButton];

    [NSLayoutConstraint activateConstraints:@[
        [self.currentTimeLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [self.currentTimeLabel.centerYAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-28],

        [sliderContainer.leadingAnchor constraintEqualToAnchor:self.currentTimeLabel.trailingAnchor constant:10],
        [sliderContainer.centerYAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-28],
        [sliderContainer.heightAnchor constraintEqualToConstant:32],

        [self.progressSlider.leadingAnchor constraintEqualToAnchor:sliderContainer.leadingAnchor],
        [self.progressSlider.trailingAnchor constraintEqualToAnchor:sliderContainer.trailingAnchor],
        [self.progressSlider.centerYAnchor constraintEqualToAnchor:sliderContainer.centerYAnchor],

        [self.bufferedProgressView.leadingAnchor constraintEqualToAnchor:sliderContainer.leadingAnchor constant:2],
        [self.bufferedProgressView.trailingAnchor constraintEqualToAnchor:sliderContainer.trailingAnchor constant:-2],
        [self.bufferedProgressView.centerYAnchor constraintEqualToAnchor:sliderContainer.centerYAnchor],

        [self.durationLabel.leadingAnchor constraintEqualToAnchor:sliderContainer.trailingAnchor constant:10],
        [self.durationLabel.centerYAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-28],

        [self.fullscreenButton.leadingAnchor constraintEqualToAnchor:self.durationLabel.trailingAnchor constant:12],
        [self.fullscreenButton.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [self.fullscreenButton.centerYAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-28],
        [self.fullscreenButton.widthAnchor constraintEqualToConstant:36],
        [self.fullscreenButton.heightAnchor constraintEqualToConstant:36],
    ]];
    // Slider takes all leftover width.
    [sliderContainer setContentHuggingPriority:UILayoutPriorityDefaultLow
                                       forAxis:UILayoutConstraintAxisHorizontal];
    [self.currentTimeLabel setContentHuggingPriority:UILayoutPriorityRequired
                                             forAxis:UILayoutConstraintAxisHorizontal];
    [self.durationLabel setContentHuggingPriority:UILayoutPriorityRequired
                                          forAxis:UILayoutConstraintAxisHorizontal];
}

- (void)buildErrorView {
    self.errorView = [[UIView alloc] init];
    self.errorView.hidden = YES;
    self.errorView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.errorView];

    self.errorLabel = [[UILabel alloc] init];
    self.errorLabel.textColor = [UIColor whiteColor];
    self.errorLabel.font = [UIFont systemFontOfSize:16];
    self.errorLabel.numberOfLines = 0;
    self.errorLabel.textAlignment = NSTextAlignmentCenter;
    self.errorLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.errorView addSubview:self.errorLabel];

    UIButton *retryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [retryButton setTitle:@"Retry" forState:UIControlStateNormal];
    [retryButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    retryButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
    retryButton.backgroundColor = [UIColor systemRedColor];
    retryButton.layer.cornerRadius = 10;
    retryButton.layer.masksToBounds = YES;
    retryButton.translatesAutoresizingMaskIntoConstraints = NO;
    [retryButton.widthAnchor constraintGreaterThanOrEqualToConstant:96].active = YES;
    [retryButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [retryButton addTarget:self action:@selector(retryTapped)
          forControlEvents:UIControlEventTouchUpInside];
    retryButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.errorView addSubview:retryButton];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [closeButton setTitle:@"Close" forState:UIControlStateNormal];
    [closeButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    closeButton.titleLabel.font = [UIFont systemFontOfSize:16];
    [closeButton.widthAnchor constraintGreaterThanOrEqualToConstant:96].active = YES;
    [closeButton.heightAnchor constraintEqualToConstant:44].active = YES;
    [closeButton addTarget:self action:@selector(closeTapped)
          forControlEvents:UIControlEventTouchUpInside];
    closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.errorView addSubview:closeButton];

    UIStackView *buttonRow = [[UIStackView alloc]
        initWithArrangedSubviews:@[retryButton, closeButton]];
    buttonRow.axis = UILayoutConstraintAxisHorizontal;
    buttonRow.spacing = 16;
    buttonRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.errorView addSubview:buttonRow];

    [NSLayoutConstraint activateConstraints:@[
        [self.errorView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.errorView.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.errorView.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:32],
        [self.errorView.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-32],

        [self.errorLabel.topAnchor constraintEqualToAnchor:self.errorView.topAnchor],
        [self.errorLabel.leadingAnchor constraintEqualToAnchor:self.errorView.leadingAnchor],
        [self.errorLabel.trailingAnchor constraintEqualToAnchor:self.errorView.trailingAnchor],

        [buttonRow.topAnchor constraintEqualToAnchor:self.errorLabel.bottomAnchor constant:20],
        [buttonRow.centerXAnchor constraintEqualToAnchor:self.errorView.centerXAnchor],
        [buttonRow.bottomAnchor constraintEqualToAnchor:self.errorView.bottomAnchor],
    ]];
}

- (void)installTapGestures {
    UITapGestureRecognizer *doubleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.cancelsTouchesInView = NO;
    doubleTap.delegate = self;
    [self.view addGestureRecognizer:doubleTap];

    UITapGestureRecognizer *singleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(handleSingleTap:)];
    singleTap.numberOfTapsRequired = 1;
    singleTap.cancelsTouchesInView = NO;
    singleTap.delegate = self;
    // Single tap waits to make sure it isn't the first half of a double tap.
    [singleTap requireGestureRecognizerToFail:doubleTap];
    [self.view addGestureRecognizer:singleTap];
}

// Buttons/slider keep their touches; taps elsewhere toggle chrome / seek.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    while (view && view != self.view) {
        if ([view isKindOfClass:[UIControl class]]) return NO;
        view = view.superview;
    }
    return YES;
}

#pragma mark - Extraction / player setup

- (void)fetchAndPlay {
    if (self.fetching || self.tornDown) return;
    self.fetching = YES;
    NSUInteger generation = ++self.fetchGeneration;
    self.errorView.hidden = YES;
    [self.spinner startAnimating];
    PTLog(@"extracting videoID=%@", self.videoID);
    [PTDiagnostics log:@"extraction start videoID=%@", self.videoID];

    __weak __typeof(self) weakSelf = self;
    [PTExtractor fetchHLSForVideoID:self.videoID
                         completion:^(NSURL *hlsURL, NSDictionary *metadata, NSError *error) {
        // Extractor completion queue is unspecified; UI/player work on main.
        dispatch_async(dispatch_get_main_queue(), ^{
            __typeof(self) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.tornDown ||
                generation != strongSelf.fetchGeneration) {
                return; // dismissed or superseded by a retry
            }
            strongSelf.fetching = NO;
            if (error || !hlsURL) {
                NSError *shown = error ?: [NSError errorWithDomain:@"PTPlayer"
                                                               code:-1
                                                           userInfo:@{NSLocalizedDescriptionKey:
                                                                      @"No playable stream was returned."}];
                PTLog(@"extraction failed: %@", shown);
                [PTDiagnostics log:@"extraction error videoID=%@ error=%@",
                                   strongSelf.videoID, shown];
                [strongSelf showError:shown];
                return;
            }
            PTLog(@"extraction ok videoID=%@", strongSelf.videoID); // never log signed URLs
            [PTDiagnostics log:@"extraction ok videoID=%@ title=%@",
                               strongSelf.videoID, metadata[@"title"] ?: @"(none)"];
            [strongSelf setupPlayerWithURL:hlsURL metadata:metadata];
        });
    }];
}

- (void)setupPlayerWithURL:(NSURL *)url metadata:(NSDictionary *)metadata {
    // Retry-after-failure path: drop any previous player cleanly first.
    if (self.player) [self detachPlayer];

    id title = metadata[@"title"];
    id author = metadata[@"author"];
    id length = metadata[@"lengthSeconds"];
    id thumb = metadata[@"thumbnailURL"];
    self.videoTitle = [title isKindOfClass:[NSString class]] ? title : @"";
    self.videoAuthor = [author isKindOfClass:[NSString class]] ? author : @"";
    self.metadataDuration =
        [length respondsToSelector:@selector(doubleValue)] ? [length doubleValue] : 0;
    self.thumbnailURLString = [thumb isKindOfClass:[NSString class]] ? thumb : nil;
    self.titleLabel.text = self.videoTitle;
    self.ended = NO;
    self.errorView.hidden = YES;

    // v1.0.2: hand AVPlayer the ORIGINAL remote manifest (local rewritten
    // playlist never loaded on device: status Unknown, zero tracks).
    // Load asset values async first so failures surface in diagnostics
    // instead of a silent black player.
    NSUInteger generation = self.fetchGeneration;
    [PTDiagnostics log:@"player setup urlScheme=%@ host=%@ fileURL=%d",
     url.scheme ?: @"(none)", url.host ?: @"(none)", url.isFileURL];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    __weak __typeof(self) weakSelfForAsset = self;
    [asset loadValuesAsynchronouslyForKeys:@[@"tracks", @"playable", @"duration"]
                         completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            __typeof(self) strongSelf = weakSelfForAsset;
            if (!strongSelf || strongSelf.tornDown ||
                generation != strongSelf.fetchGeneration) return;
            NSError *tracksError = nil, *playableError = nil;
            AVKeyValueStatus tracksStatus =
                [asset statusOfValueForKey:@"tracks" error:&tracksError];
            AVKeyValueStatus playableStatus =
                [asset statusOfValueForKey:@"playable" error:&playableError];
            [PTDiagnostics log:@"asset load tracksStatus=%ld tracks=%lu playableStatus=%ld playable=%d tracksError=%@ playableError=%@",
             (long)tracksStatus, (unsigned long)asset.tracks.count,
             (long)playableStatus, asset.playable,
             tracksError.localizedDescription ?: @"-",
             playableError.localizedDescription ?: @"-"];
            [strongSelf finishSetupWithAsset:asset];
        });
    }];
}

- (void)finishSetupWithAsset:(AVURLAsset *)asset {
    AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
    // Cap variant selection (~1080p avc1) instead of playlist rewriting.
    item.preferredPeakBitRate =
        self.preferredPeakBitRate > 0 ? self.preferredPeakBitRate : 10000000;
    self.playerItem = item;

    AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
    player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    self.player = player;

    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:player];
    layer.videoGravity = AVLayerVideoGravityResizeAspect; // aspect-fit, letterboxed
    layer.frame = self.playerContainer.bounds;
    [self.playerContainer.layer addSublayer:layer];
    self.playerLayer = layer;

    // KVO: item status / buffering, player time-control status.
    [item addObserver:self forKeyPath:@"status"
              options:NSKeyValueObservingOptionNew context:PTKVOContextItem];
    [item addObserver:self forKeyPath:@"playbackLikelyToKeepUp"
              options:NSKeyValueObservingOptionNew context:PTKVOContextItem];
    [item addObserver:self forKeyPath:@"loadedTimeRanges"
              options:NSKeyValueObservingOptionNew context:PTKVOContextItem];
    [player addObserver:self forKeyPath:@"timeControlStatus"
                options:NSKeyValueObservingOptionNew context:PTKVOContextPlayer];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(itemDidPlayToEnd:)
               name:AVPlayerItemDidPlayToEndTimeNotification object:item];
    [nc addObserver:self selector:@selector(itemPlaybackStalled:)
               name:AVPlayerItemPlaybackStalledNotification object:item];
    [nc addObserver:self selector:@selector(itemFailedToPlayToEnd:)
               name:AVPlayerItemFailedToPlayToEndTimeNotification object:item];

    // 0.5s tick: time labels, slider, buffered bar, Now Playing.
    __weak __typeof(self) weakSelf = self;
    self.timeObserver =
        [player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.5, NSEC_PER_SEC)
                                             queue:dispatch_get_main_queue()
                                        usingBlock:^(CMTime time) {
            __typeof(self) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.tornDown) return;
            [strongSelf updateTimeUI];
            [strongSelf updateNowPlaying];
        }];

    if (PT_FLAG_EQ) {
        [[PTEQEngine shared] attachToPlayerItem:item];
        PTLog(@"EQ attached");
    }
    if (PT_FLAG_PIP) [self setupPictureInPicture];
    if (PT_FLAG_BACKGROUND) {
        [self configureRemoteCommands];
        [self loadArtworkIfNeeded];
        [self updateNowPlaying];
    }

    [self updateTimeUI];
    [self updateSpinner];
    [self play]; // autoplay
    [self scheduleChromeHide];
}

- (void)showError:(NSError *)error {
    [self.spinner stopAnimating];
    NSString *message = error.localizedDescription;
    if (message.length == 0) message = @"Something went wrong playing this video.";
    self.errorLabel.text = message;
    self.errorView.hidden = NO;
    [self.view bringSubviewToFront:self.errorView];
    [self setChromeVisible:YES animated:YES];
    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
    [self updatePlayPauseIcon];
}

#pragma mark - Button actions

- (void)closeTapped {
    [PTDiagnostics log:@"player dismiss videoID=%@", self.videoID];
    [self teardown];
    if (self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else if (self.navigationController) {
        [self.navigationController popViewControllerAnimated:YES];
    }
}

- (void)retryTapped {
    self.errorView.hidden = YES;
    [self fetchAndPlay];
}

- (void)eqTapped {
    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
    [PTEQPanel presentOverViewController:self];
}

- (void)pipTapped {
    [self startPictureInPicture];
}

- (void)settingsTapped {
    [self presentSettings];
}

- (void)fullscreenTapped {
    [self toggleFullscreen];
}

- (void)centerButtonTapped {
    [self togglePlayPause];
    [self scheduleChromeHide];
}

#pragma mark - Playback control

- (BOOL)isPlaying {
    return self.player && self.player.timeControlStatus != AVPlayerTimeControlStatusPaused;
}

- (double)currentSeconds {
    if (!self.player) return 0;
    double s = CMTimeGetSeconds(self.player.currentTime);
    return isfinite(s) && s > 0 ? s : 0;
}

- (double)durationSeconds {
    if (self.playerItem) {
        double d = CMTimeGetSeconds(self.playerItem.duration);
        if (isfinite(d) && d > 0) return d;
    }
    return self.metadataDuration > 0 ? self.metadataDuration : 0;
}

- (void)play {
    if (!self.player) return;
    if (self.ended) {
        self.ended = NO;
        // Seek back first; setting rate at the very end can re-trigger
        // end-of-item before the seek lands.
        __weak __typeof(self) weakSelf = self;
        [self.player seekToTime:kCMTimeZero
                toleranceBefore:kCMTimeZero
                 toleranceAfter:kCMTimeZero
              completionHandler:^(BOOL finished) {
                  __typeof(self) strongSelf = weakSelf;
                  if (!strongSelf || strongSelf.tornDown || !finished) return;
                  strongSelf.player.rate = strongSelf.desiredRate;
                  [strongSelf updatePlayPauseIcon];
                  [strongSelf updateNowPlaying];
              }];
        [self updatePlayPauseIcon];
        [self updateSpinner];
        return;
    }
    // Setting rate (vs -play) preserves a non-1x speed choice.
    self.player.rate = self.desiredRate;
    [self updatePlayPauseIcon];
    [self updateSpinner];
    [self updateNowPlaying];
}

- (void)pause {
    [self.player pause];
    [self updatePlayPauseIcon];
    [self updateSpinner];
    [self updateNowPlaying];
}

- (void)togglePlayPause {
    if (!self.player) return;
    if ([self isPlaying] && !self.ended) {
        [self pause];
        [self setChromeVisible:YES animated:YES];
        [self.chromeHideTimer invalidate]; // stay visible while paused
        self.chromeHideTimer = nil;
    } else {
        [self play];
    }
}

- (void)seekToSeconds:(double)seconds {
    if (!self.player) return;
    double duration = [self durationSeconds];
    double target = MAX(0, seconds);
    if (duration > 0) target = MIN(target, MAX(0, duration - 0.25));
    if (target < duration) self.ended = NO;
    CMTime time = CMTimeMakeWithSeconds(target, NSEC_PER_SEC);
    CMTime tolerance = CMTimeMakeWithSeconds(1.0, NSEC_PER_SEC);
    __weak __typeof(self) weakSelf = self;
    [self.player seekToTime:time
            toleranceBefore:tolerance
             toleranceAfter:tolerance
          completionHandler:^(BOOL finished) {
              __typeof(self) strongSelf = weakSelf;
              if (!strongSelf || !finished) return;
              [strongSelf updateTimeUI];
              [strongSelf updateNowPlaying];
          }];
    [self updateTimeUI];
}

- (void)seekBy:(double)deltaSeconds {
    [self seekToSeconds:[self currentSeconds] + deltaSeconds];
}

- (void)updatePlayPauseIcon {
    NSString *symbol;
    if (self.ended) {
        symbol = @"arrow.counterclockwise";
    } else if ([self isPlaying]) {
        symbol = @"pause.fill";
    } else {
        symbol = @"play.fill";
    }
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:34
                                                        weight:UIImageSymbolWeightSemibold];
    [self.centerButton setImage:[UIImage systemImageNamed:symbol withConfiguration:config]
                       forState:UIControlStateNormal];
}

- (void)updateSpinner {
    BOOL buffering = NO;
    if (self.fetching) {
        buffering = YES;
    } else if (self.player && !self.ended && self.errorView.hidden) {
        if (self.player.timeControlStatus == AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate) {
            buffering = YES;
        } else if ([self isPlaying] && self.playerItem &&
                   !self.playerItem.playbackLikelyToKeepUp) {
            buffering = YES;
        }
    }
    if (buffering) {
        [self.spinner startAnimating];
    } else {
        [self.spinner stopAnimating];
    }
}

- (void)updateTimeUI {
    double current = [self currentSeconds];
    double duration = [self durationSeconds];
    self.currentTimeLabel.text = PTFormatTime(current);
    self.durationLabel.text = duration > 0 ? PTFormatTime(duration) : @"--:--";

    if (!self.scrubbing) {
        self.progressSlider.value =
            duration > 0 ? (float)MIN(1.0, MAX(0.0, current / duration)) : 0;
    }
    // Buffered indicator: end of the loaded range containing "now"
    // (falling back to the first range), as a fraction of duration.
    float buffered = 0;
    if (duration > 0 && self.playerItem) {
        CMTime now = self.player.currentTime;
        for (NSValue *value in self.playerItem.loadedTimeRanges) {
            CMTimeRange range = [value CMTimeRangeValue];
            double start = CMTimeGetSeconds(range.start);
            double end = start + CMTimeGetSeconds(range.duration);
            if (CMTimeRangeContainsTime(range, now) || buffered == 0) {
                buffered = (float)MIN(1.0, MAX(0.0, end / duration));
                if (CMTimeRangeContainsTime(range, now)) break;
            }
        }
    }
    self.bufferedProgressView.progress = buffered;
}

#pragma mark - Chrome visibility / gestures

- (void)setChromeVisible:(BOOL)visible animated:(BOOL)animated {
    self.chromeVisible = visible;
    [self setNeedsStatusBarAppearanceUpdate];
    void (^apply)(void) = ^{
        self.chromeView.alpha = visible ? 1.0 : 0.0;
    };
    if (animated) {
        [UIView animateWithDuration:0.25 animations:apply];
    } else {
        apply();
    }
    // Hidden chrome must not swallow touches meant for tap gestures.
    self.chromeView.userInteractionEnabled = visible;
}

- (void)scheduleChromeHide {
    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
    if (![self isPlaying] || !self.errorView.hidden || self.ended) return;
    __weak __typeof(self) weakSelf = self;
    self.chromeHideTimer =
        [NSTimer scheduledTimerWithTimeInterval:3.0
                                        repeats:NO
                                          block:^(NSTimer *timer) {
            __typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            if ([strongSelf isPlaying] && !strongSelf.scrubbing &&
                strongSelf.errorView.hidden && !strongSelf.ended) {
                [strongSelf setChromeVisible:NO animated:YES];
            }
        }];
}

- (void)handleSingleTap:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateRecognized) return;
    [self setChromeVisible:!self.chromeVisible animated:YES];
    if (self.chromeVisible) [self scheduleChromeHide];
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateRecognized) return;
    if (!self.player) return;
    CGFloat x = [recognizer locationInView:self.view].x;
    CGFloat width = self.view.bounds.size.width;
    if (width <= 0) return;
    if (x < width / 3.0) {
        [self seekBy:-10];
        [self showRippleWithText:@"-10s" centerXFraction:1.0 / 6.0];
    } else if (x > width * 2.0 / 3.0) {
        [self seekBy:10];
        [self showRippleWithText:@"+10s" centerXFraction:5.0 / 6.0];
    }
    // Middle third: intentionally no-op (YouTube-like).
    [self scheduleChromeHide];
}

- (void)showRippleWithText:(NSString *)text centerXFraction:(CGFloat)fraction {
    self.rippleLabel.text = text;
    for (NSLayoutConstraint *constraint in self.view.constraints) {
        if ([constraint.identifier isEqualToString:@"PTRippleCenterX"]) {
            constraint.active = NO;
            break;
        }
    }
    NSLayoutConstraint *rippleX =
        [self.rippleLabel.centerXAnchor constraintEqualToAnchor:self.view.leadingAnchor
                                                        constant:self.view.bounds.size.width * fraction];
    rippleX.identifier = @"PTRippleCenterX";
    rippleX.active = YES;
    [self.view bringSubviewToFront:self.rippleLabel];
    self.rippleLabel.alpha = 1.0;
    [UIView animateWithDuration:0.6
                          delay:0.25
                        options:UIViewAnimationOptionCurveEaseOut |
                                UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self.rippleLabel.alpha = 0; }
                     completion:nil];
}

#pragma mark - Scrubbing

- (void)sliderTouchDown {
    self.scrubbing = YES;
    self.wasPlayingBeforeScrub = [self isPlaying];
    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
}

- (void)sliderValueChanged {
    double duration = [self durationSeconds];
    if (duration <= 0) return;
    // Preview the target time in the label; the actual seek happens on release
    // so we don't flood AVPlayer with seeks while dragging.
    self.currentTimeLabel.text =
        PTFormatTime(self.progressSlider.value * duration);
}

- (void)sliderTouchUp {
    if (!self.scrubbing) return;
    self.scrubbing = NO;
    double duration = [self durationSeconds];
    if (duration > 0) {
        [self seekToSeconds:self.progressSlider.value * duration];
    }
    if (self.wasPlayingBeforeScrub && ![self isPlaying] && !self.ended) {
        [self play];
    }
    [self scheduleChromeHide];
}

#pragma mark - Settings (speed / quality / captions / diagnostics)

- (void)presentSheet:(UIAlertController *)sheet {
    // Present after the previous sheet finishes dismissing.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.tornDown || self.presentedViewController) return;
        UIPopoverPresentationController *popover = sheet.popoverPresentationController;
        if (popover) { // iPad action sheets need an anchor
            popover.sourceView = self.settingsButton;
            popover.sourceRect = self.settingsButton.bounds;
        }
        [self presentViewController:sheet animated:YES completion:nil];
    });
}

- (UIAlertController *)sheetWithTitle:(NSString *)title {
    return [UIAlertController alertControllerWithTitle:title
                                               message:nil
                                        preferredStyle:UIAlertControllerStyleActionSheet];
}

- (void)addCancelToSheet:(UIAlertController *)sheet {
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
}

- (void)presentSettings {
    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
    UIAlertController *sheet = [self sheetWithTitle:@"Settings"];
    __weak __typeof(self) weakSelf = self;

    [sheet addAction:[UIAlertAction actionWithTitle:@"Playback speed"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf presentSpeedSheet];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Quality"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf presentQualitySheet];
    }]];
    if (PT_FLAG_CAPTIONS) {
        NSString *title = self.captionsEnabled ? @"Captions: On" : @"Captions: Off";
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [weakSelf presentCaptionsSheet];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"Export Diagnostics"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf exportDiagnostics];
    }]];
    [self addCancelToSheet:sheet];
    [self presentSheet:sheet];
}

- (void)exportDiagnostics {
    NSURL *fileURL = [PTDiagnostics exportFileURL];
    [PTDiagnostics log:@"diagnostics export requested file=%@",
                       fileURL.lastPathComponent ?: @"(nil)"];
    if (!fileURL) {
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:@"Export Diagnostics"
                                                message:@"No diagnostics file is available yet."
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                                  style:UIAlertActionStyleDefault
                                                handler:nil]];
        [self presentSheet:alert];
        return;
    }
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[fileURL]
                                          applicationActivities:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.tornDown || self.presentedViewController) return;
        UIPopoverPresentationController *popover = activity.popoverPresentationController;
        if (popover) {
            popover.sourceView = self.settingsButton;
            popover.sourceRect = self.settingsButton.bounds;
        }
        [self presentViewController:activity animated:YES completion:nil];
    });
}

- (void)presentSpeedSheet {
    UIAlertController *sheet = [self sheetWithTitle:@"Playback speed"];
    NSArray<NSNumber *> *speeds = @[@0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0];
    __weak __typeof(self) weakSelf = self;
    for (NSNumber *speed in speeds) {
        float value = [speed floatValue];
        NSString *label = (value == 1.0f)
            ? @"Normal (1x)"
            : [NSString stringWithFormat:@"%gx", value];
        if (fabsf(value - self.desiredRate) < 0.001f) {
            label = [label stringByAppendingString:@"  ✓"];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.desiredRate = value;
            if ([strongSelf isPlaying]) strongSelf.player.rate = value;
            [PTDiagnostics log:@"speed change rate=%g", value];
            [strongSelf updateNowPlaying];
            [strongSelf scheduleChromeHide];
        }]];
    }
    [self addCancelToSheet:sheet];
    [self presentSheet:sheet];
}

- (void)presentQualitySheet {
    UIAlertController *sheet = [self sheetWithTitle:@"Quality"];
    // preferredPeakBitRate approximations (bits/sec); 0 = Auto/unlimited.
    NSArray<NSDictionary *> *options = @[
        @{@"label": @"Auto",  @"bitRate": @0},
        @{@"label": @"1080p", @"bitRate": @8000000},
        @{@"label": @"720p",  @"bitRate": @4000000},
        @{@"label": @"480p",  @"bitRate": @1500000},
        @{@"label": @"360p",  @"bitRate": @700000},
    ];
    __weak __typeof(self) weakSelf = self;
    for (NSDictionary *option in options) {
        NSString *label = option[@"label"];
        double bitRate = [option[@"bitRate"] doubleValue];
        if (fabs(bitRate - self.preferredPeakBitRate) < 1.0) {
            label = [label stringByAppendingString:@"  ✓"];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:label
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            __typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            strongSelf.preferredPeakBitRate = bitRate;
            strongSelf.playerItem.preferredPeakBitRate = bitRate;
            [PTDiagnostics log:@"quality change label=%@ peakBitRate=%.0f",
                               option[@"label"], bitRate];
            [strongSelf scheduleChromeHide];
        }]];
    }
    [self addCancelToSheet:sheet];
    [self presentSheet:sheet];
}

- (void)presentCaptionsSheet {
    UIAlertController *sheet = [self sheetWithTitle:@"Captions"];
    __weak __typeof(self) weakSelf = self;
    NSString *onTitle = self.captionsEnabled ? @"On  ✓" : @"On";
    NSString *offTitle = self.captionsEnabled ? @"Off" : @"Off  ✓";
    [sheet addAction:[UIAlertAction actionWithTitle:onTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf applyCaptionsEnabled:YES];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:offTitle
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        [weakSelf applyCaptionsEnabled:NO];
    }]];
    [self addCancelToSheet:sheet];
    [self presentSheet:sheet];
}

- (void)applyCaptionsEnabled:(BOOL)enabled {
    self.captionsEnabled = enabled;
    [PTDiagnostics log:@"captions change enabled=%@", enabled ? @"YES" : @"NO"];
    if (!self.playerItem) return;
    AVMediaSelectionGroup *group =
        [self.playerItem.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    if (!group || group.options.count == 0) {
        PTLog(@"captions: no legible media selection group on this stream");
        [PTDiagnostics log:@"captions: no legible group available"];
        return;
    }
    if (enabled) {
        AVMediaSelectionOption *option = group.defaultOption ?: group.options.firstObject;
        [self.playerItem selectMediaOption:option inMediaSelectionGroup:group];
    } else {
        [self.playerItem selectMediaOption:nil inMediaSelectionGroup:group];
    }
    [self scheduleChromeHide];
}

#pragma mark - Fullscreen / rotation

- (void)toggleFullscreen {
    UIWindowScene *scene = self.view.window.windowScene;
    if (!scene) {
        PTLog(@"fullscreen: no window scene");
        [PTDiagnostics log:@"fullscreen failed: no window scene"];
        return;
    }
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(scene.interfaceOrientation);
    UIInterfaceOrientationMask targetMask = isLandscape
        ? UIInterfaceOrientationMaskPortrait
        : UIInterfaceOrientationMaskLandscape;
    // iOS 16+ geometry request. The host app may still restrict rotation
    // (Info.plist / root VC); failures are logged, never fatal.
    UIWindowSceneGeometryPreferencesIOS *preferences =
        [[UIWindowSceneGeometryPreferencesIOS alloc]
            initWithInterfaceOrientations:targetMask];
    [scene requestGeometryUpdateWithPreferences:preferences
                                   errorHandler:^(NSError *error) {
        PTLog(@"fullscreen geometry update failed: %@", error);
        [PTDiagnostics log:@"fullscreen geometry update failed error=%@", error];
    }];
    [self setNeedsUpdateOfSupportedInterfaceOrientations];
    [self scheduleChromeHide];
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    BOOL landscape = size.width > size.height;
    NSString *symbol = landscape ? @"arrow.down.right.and.arrow.up.left"
                                 : @"arrow.up.left.and.arrow.down.right";
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:18
                                                        weight:UIImageSymbolWeightSemibold];
    [self.fullscreenButton setImage:[UIImage systemImageNamed:symbol
                                             withConfiguration:config]
                           forState:UIControlStateNormal];
}

#pragma mark - Picture in Picture

- (void)setupPictureInPicture {
    Class pipClass = NSClassFromString(@"AVPictureInPictureController");
    if (!pipClass || ![pipClass isPictureInPictureSupported]) {
        PTLog(@"PiP not supported on this device");
        [PTDiagnostics log:@"PiP not supported"];
        return;
    }
    if (!self.playerLayer) return;
    AVPictureInPictureController *pip =
        [[pipClass alloc] initWithPlayerLayer:self.playerLayer];
    pip.delegate = self;
    // Lets playback continue in PiP when the user backgrounds the app.
    pip.canStartPictureInPictureAutomaticallyFromInline = YES;
    self.pipController = pip;
}

- (void)startPictureInPicture {
    if (!PT_FLAG_PIP) return;
    if (!self.pipController) [self setupPictureInPicture];
    if (!self.pipController) return;
    if (self.pipController.isPictureInPictureActive) {
        [self.pipController stopPictureInPicture];
        return;
    }
    if (!self.pipController.isPictureInPicturePossible) {
        PTLog(@"PiP not possible yet (item may not be ready)");
        [PTDiagnostics log:@"PiP start skipped: not possible yet"];
        return;
    }
    [self.pipController startPictureInPicture];
}

- (void)pictureInPictureControllerWillStartPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    [PTDiagnostics log:@"PiP will start"];
}

- (void)pictureInPictureControllerDidStartPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    [PTDiagnostics log:@"PiP did start"];
}

- (void)pictureInPictureControllerWillStopPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    [PTDiagnostics log:@"PiP will stop"];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:
    (AVPictureInPictureController *)pictureInPictureController {
    [PTDiagnostics log:@"PiP did stop"];
    [self updatePlayPauseIcon];
    [self updateNowPlaying];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController
    failedToStartPictureInPictureWithError:(NSError *)error {
    PTLog(@"PiP failed to start: %@", error);
    [PTDiagnostics log:@"PiP failed to start error=%@", error];
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:
        (void (^)(BOOL restored))completionHandler {
    // We keep this VC alive under PiP, so restoring is just confirming the
    // existing interface is still in the hierarchy.
    BOOL canRestore = (self.presentingViewController != nil ||
                       self.navigationController != nil ||
                       self.view.window != nil);
    [PTDiagnostics log:@"PiP restore UI requested canRestore=%@",
                       canRestore ? @"YES" : @"NO"];
    if (canRestore) {
        [self setChromeVisible:YES animated:YES];
        [self scheduleChromeHide];
    }
    completionHandler(canRestore);
}

#pragma mark - Background audio / Now Playing / remote commands

- (void)configureAudioSession {
    if (!PT_FLAG_BACKGROUND) return;
    // Coordinate with the host: set the Playback category and activate,
    // nothing else (no deactivation on close, no mode/option changes).
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayback error:&error]) {
        PTLog(@"audio session category failed: %@", error);
        [PTDiagnostics log:@"audio session category failed error=%@", error];
    }
    error = nil;
    if (![session setActive:YES error:&error]) {
        PTLog(@"audio session activation failed: %@", error);
        [PTDiagnostics log:@"audio session activation failed error=%@", error];
    }
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appDidEnterBackground:)
               name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(appWillEnterForeground:)
               name:UIApplicationWillEnterForegroundNotification object:nil];
}

- (void)appDidEnterBackground:(NSNotification *)notification {
    [PTDiagnostics log:@"app background playing=%@ rate=%g",
                       [self isPlaying] ? @"YES" : @"NO", self.player.rate];
    // Keep playing: host has the audio background mode, session is Playback,
    // and PiP (if enabled) auto-starts from inline. Just refresh lock screen.
    [self updateNowPlaying];
}

- (void)appWillEnterForeground:(NSNotification *)notification {
    [PTDiagnostics log:@"app foreground playing=%@",
                       [self isPlaying] ? @"YES" : @"NO"];
    [self updateTimeUI];
    [self updatePlayPauseIcon];
    [self updateSpinner];
    [self updateNowPlaying];
}

- (void)updateNowPlaying {
    if (!PT_FLAG_BACKGROUND || self.tornDown) return;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (self.videoTitle.length > 0) info[MPMediaItemPropertyTitle] = self.videoTitle;
    if (self.videoAuthor.length > 0) info[MPMediaItemPropertyArtist] = self.videoAuthor;
    double duration = [self durationSeconds];
    if (duration > 0) info[MPMediaItemPropertyPlaybackDuration] = @(duration);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @([self currentSeconds]);
    info[MPNowPlayingInfoPropertyPlaybackRate] =
        @([self isPlaying] && !self.ended ? self.desiredRate : 0.0f);
    if (self.nowPlayingArtwork) info[MPMediaItemPropertyArtwork] = self.nowPlayingArtwork;
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = info;
}

- (void)loadArtworkIfNeeded {
    if (!PT_FLAG_BACKGROUND || self.nowPlayingArtwork) return;
    NSURL *url = self.thumbnailURLString.length > 0
        ? [NSURL URLWithString:self.thumbnailURLString] : nil;
    if (!url) return;
    NSUInteger generation = self.fetchGeneration;
    __weak __typeof(self) weakSelf = self;
    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession] dataTaskWithURL:url
                                    completionHandler:^(NSData *data,
                                                        NSURLResponse *response,
                                                        NSError *error) {
            if (error || data.length == 0) {
                [PTDiagnostics log:@"artwork load failed error=%@", error];
                return;
            }
            UIImage *image = [UIImage imageWithData:data];
            if (!image) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                __typeof(self) strongSelf = weakSelf;
                if (!strongSelf || strongSelf.tornDown ||
                    generation != strongSelf.fetchGeneration) {
                    return;
                }
                strongSelf.nowPlayingArtwork =
                    [[MPMediaItemArtwork alloc]
                        initWithBoundsSize:CGSizeMake(512, 512)
                            requestHandler:^UIImage * _Nullable(CGSize size) {
                                return image;
                            }];
                [strongSelf updateNowPlaying];
            });
        }];
    [task resume];
}

- (void)configureRemoteCommands {
    if (!PT_FLAG_BACKGROUND) return;
    if (self.remoteCommandTokens.count > 0) return; // already wired (retry path)
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    __weak __typeof(self) weakSelf = self;

    void (^addCommand)(MPRemoteCommand *,
                       MPRemoteCommandHandlerStatus (^)(MPRemoteCommandEvent *)) =
        ^(MPRemoteCommand *command,
          MPRemoteCommandHandlerStatus (^handler)(MPRemoteCommandEvent *)) {
            command.enabled = YES;
            id token = [command addTargetWithHandler:handler];
            [self.remoteCommandTokens addObject:@{@"command": command,
                                                  @"token": token}];
        };

    addCommand(center.playCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf play]; });
        return MPRemoteCommandHandlerStatusSuccess;
    });
    addCommand(center.pauseCommand, ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf pause]; });
        return MPRemoteCommandHandlerStatusSuccess;
    });
    addCommand(center.togglePlayPauseCommand,
               ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf togglePlayPause]; });
        return MPRemoteCommandHandlerStatusSuccess;
    });
    center.skipForwardCommand.preferredIntervals = @[@10];
    addCommand(center.skipForwardCommand,
               ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf seekBy:10]; });
        return MPRemoteCommandHandlerStatusSuccess;
    });
    center.skipBackwardCommand.preferredIntervals = @[@10];
    addCommand(center.skipBackwardCommand,
               ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf seekBy:-10]; });
        return MPRemoteCommandHandlerStatusSuccess;
    });
    addCommand(center.changePlaybackPositionCommand,
               ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        MPChangePlaybackPositionCommandEvent *positionEvent =
            (MPChangePlaybackPositionCommandEvent *)event;
        NSTimeInterval target = positionEvent.positionTime;
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf seekToSeconds:target]; });
        return MPRemoteCommandHandlerStatusSuccess;
    });
}

#pragma mark - KVO / item notifications

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context == PTKVOContextItem) {
        if ([keyPath isEqualToString:@"status"]) {
            AVPlayerItemStatus status = self.playerItem.status;
            [PTDiagnostics log:@"playerItem status=%ld error=%@",
                               (long)status, self.playerItem.error];
            if (status == AVPlayerItemStatusReadyToPlay) {
                // Audio track exists by now; (re)install EQ tap if the
                // early attach found no track or the mix was reset.
                if (PT_FLAG_EQ)
                    [[PTEQEngine shared] attachToPlayerItem:self.playerItem];
                // Honor the captions toggle (default Off) once the asset
                // actually exposes its legible selection group.
                if (PT_FLAG_CAPTIONS && !self.captionsEnabled) {
                    AVMediaSelectionGroup *group =
                        [self.playerItem.asset
                            mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
                    if (group) {
                        [self.playerItem selectMediaOption:nil
                                     inMediaSelectionGroup:group];
                    }
                }
                [self updateTimeUI];
                [self updateNowPlaying];
            } else if (status == AVPlayerItemStatusFailed) {
                NSError *error = self.playerItem.error ?:
                    [NSError errorWithDomain:@"PTPlayer" code:-2
                                    userInfo:@{NSLocalizedDescriptionKey:
                                               @"This video could not be played."}];
                PTLog(@"player item failed: %@", error);
                [self showError:error];
            }
            [self updateSpinner];
        } else if ([keyPath isEqualToString:@"playbackLikelyToKeepUp"]) {
            [self updateSpinner];
        } else if ([keyPath isEqualToString:@"loadedTimeRanges"]) {
            [self updateTimeUI];
        }
    } else if (context == PTKVOContextPlayer) {
        if ([keyPath isEqualToString:@"timeControlStatus"]) {
            [self updatePlayPauseIcon];
            [self updateSpinner];
            [self updateNowPlaying];
            if ([self isPlaying]) [self scheduleChromeHide];
        }
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object
                               change:change context:context];
    }
}

- (void)itemDidPlayToEnd:(NSNotification *)notification {
    self.ended = YES;
    [PTDiagnostics log:@"playback ended videoID=%@", self.videoID];
    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
    [self setChromeVisible:YES animated:YES];
    [self updatePlayPauseIcon]; // replay icon
    [self updateSpinner];
    [self updateTimeUI];
    [self updateNowPlaying];
}

- (void)itemPlaybackStalled:(NSNotification *)notification {
    PTLog(@"playback stalled");
    [PTDiagnostics log:@"playback stall videoID=%@ at=%.1fs",
                       self.videoID, [self currentSeconds]];
    [self updateSpinner];
}

- (void)itemFailedToPlayToEnd:(NSNotification *)notification {
    NSError *error =
        notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
    PTLog(@"failed to play to end: %@", error);
    [PTDiagnostics log:@"failed to play to end videoID=%@ error=%@",
                       self.videoID, error];
    [self showError:error ?: [NSError errorWithDomain:@"PTPlayer" code:-3
                                             userInfo:@{NSLocalizedDescriptionKey:
                                                        @"Playback stopped unexpectedly."}]];
}

#pragma mark - Teardown

// Removes everything tied to the current AVPlayer/AVPlayerItem. Safe to call
// repeatedly; used both by full teardown and by the retry path.
- (void)detachPlayer {
    if (!self.player && !self.playerItem && !self.playerLayer) return;

    [self.player pause];

    if (self.timeObserver && self.player) {
        [self.player removeTimeObserver:self.timeObserver];
    }
    self.timeObserver = nil;

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (self.playerItem) {
        [nc removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification
                    object:self.playerItem];
        [nc removeObserver:self name:AVPlayerItemPlaybackStalledNotification
                    object:self.playerItem];
        [nc removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification
                    object:self.playerItem];
        [self.playerItem removeObserver:self forKeyPath:@"status"
                                context:PTKVOContextItem];
        [self.playerItem removeObserver:self forKeyPath:@"playbackLikelyToKeepUp"
                                context:PTKVOContextItem];
        [self.playerItem removeObserver:self forKeyPath:@"loadedTimeRanges"
                                context:PTKVOContextItem];
    }
    if (self.player) {
        [self.player removeObserver:self forKeyPath:@"timeControlStatus"
                            context:PTKVOContextPlayer];
    }

    if (PT_FLAG_EQ) [[PTEQEngine shared] detach];

    if (self.pipController) {
        self.pipController.delegate = nil;
        if (self.pipController.isPictureInPictureActive) {
            [self.pipController stopPictureInPicture];
        }
        self.pipController = nil;
    }

    [self.playerLayer removeFromSuperlayer];
    self.playerLayer = nil;
    [self.player replaceCurrentItemWithPlayerItem:nil];
    self.playerItem = nil;
    self.player = nil;
}

- (void)teardown {
    if (self.tornDown) return;
    self.tornDown = YES;
    self.fetchGeneration++; // drop any in-flight extractor/artwork callbacks
    [PTDiagnostics log:@"player teardown videoID=%@", self.videoID];

    [self.chromeHideTimer invalidate];
    self.chromeHideTimer = nil;
    [self.spinner stopAnimating];

    [self detachPlayer];

    // Remote commands + lock screen.
    for (NSDictionary *entry in self.remoteCommandTokens) {
        MPRemoteCommand *command = entry[@"command"];
        [command removeTarget:entry[@"token"]];
        command.enabled = NO;
    }
    [self.remoteCommandTokens removeAllObjects];
    if (PT_FLAG_BACKGROUND) {
        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
    }
    self.nowPlayingArtwork = nil;

    // Background/foreground observers (item observers already removed above).
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    // Audio session deliberately left active/Playback for the host app.
}

@end
