// PTEQPanel.m — bottom-sheet EQ UI bound live to PTEQEngine.
// Pure ObjC, ARC, iOS 16.4+. Dark sheet (#111), red accents, Auto Layout,
// scrollable content, CADisplayLink spectrum at 30 fps.
#import "PTCommon.h"
#import "PTDiagnostics.h"
// QuartzCore is not in the workflow's linked frameworks; declare
// CADisplayLink locally and resolve the class at runtime.
typedef struct { float minimum; float maximum; float preferred; } CAFrameRateRange;
static inline CAFrameRateRange CAFrameRateRangeMake(float mn, float mx, float pf) {
    CAFrameRateRange r; r.minimum = mn; r.maximum = mx; r.preferred = pf; return r;
}
@interface CADisplayLink : NSObject
+ (CADisplayLink *)displayLinkWithTarget:(id)target selector:(SEL)sel;
@property (nonatomic) CAFrameRateRange preferredFrameRateRange;
@property (nonatomic) NSInteger preferredFramesPerSecond;
- (void)addToRunLoop:(NSRunLoop *)runLoop forMode:(NSRunLoopMode)mode;
- (void)invalidate;
@end
#import <math.h>

static UIColor *PTPanelBG(void)     { return [UIColor colorWithRed:0x11/255.0 green:0x11/255.0 blue:0x11/255.0 alpha:1]; }
static UIColor *PTPanelCard(void)   { return [UIColor colorWithRed:0x1C/255.0 green:0x1C/255.0 blue:0x1C/255.0 alpha:1]; }
static UIColor *PTPanelRed(void)    { return [UIColor colorWithRed:1.0 green:0.16 blue:0.16 alpha:1]; }
static UIColor *PTPanelGray(void)   { return [UIColor colorWithWhite:0.62 alpha:1]; }
static float PTRoundTo(float v, float step) { return roundf(v / step) * step; }

// MARK: - Spectrum analyzer view

@interface PTEQSpectrumView : UIView {
    float _values[64];
}
@property (nonatomic) NSInteger valueCount;
- (float *)valuesBuffer;   // writable, capacity 64
@end

@implementation PTEQSpectrumView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = PTPanelCard();
        self.layer.cornerRadius = 12;
        self.layer.masksToBounds = YES;
        self.opaque = YES;
        _valueCount = 48;
    }
    return self;
}
- (float *)valuesBuffer { return _values; }
- (void)drawRect:(CGRect)rect {
    NSInteger n = _valueCount;
    if (n <= 0) return;
    CGFloat slot = rect.size.width / n;
    CGFloat barW = MAX(2.0, slot * 0.62);
    [PTPanelRed() setFill];
    for (NSInteger i = 0; i < n; i++) {
        float v = _values[i];
        if (v < 0) v = 0; if (v > 1) v = 1;
        CGFloat h = MAX(2.0, v * (rect.size.height - 8));
        CGRect bar = CGRectMake(i * slot + (slot - barW) / 2,
                                rect.size.height - h - 4, barW, h);
        [[UIBezierPath bezierPathWithRoundedRect:bar cornerRadius:barW / 2] fill];
    }
}
@end

// MARK: - Vertical band slider (rotated UISlider + dB/freq labels)

@interface PTEQBandColumn : UIView
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic) NSInteger bandIndex;
- (instancetype)initWithFreqLabel:(NSString *)freq index:(NSInteger)index;
- (void)setValueLabelDB:(float)dB;
@end

@implementation PTEQBandColumn
- (instancetype)initWithFreqLabel:(NSString *)freq index:(NSInteger)index {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _bandIndex = index;
    _valueLabel = [[UILabel alloc] init];
    _valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightMedium];
    _valueLabel.textColor = [UIColor whiteColor];
    _valueLabel.textAlignment = NSTextAlignmentCenter;
    _valueLabel.text = @"+0";
    [self addSubview:_valueLabel];

    UILabel *freqLabel = [[UILabel alloc] init];
    freqLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
    freqLabel.textColor = PTPanelGray();
    freqLabel.textAlignment = NSTextAlignmentCenter;
    freqLabel.text = freq;
    freqLabel.tag = 99;
    [self addSubview:freqLabel];

    _slider = [[UISlider alloc] init];
    _slider.minimumValue = -12;
    _slider.maximumValue = 12;
    _slider.value = 0;
    _slider.continuous = YES;
    _slider.minimumTrackTintColor = PTPanelRed();
    _slider.maximumTrackTintColor = [UIColor colorWithWhite:0.28 alpha:1];
    _slider.thumbTintColor = [UIColor whiteColor];
    _slider.accessibilityLabel = [NSString stringWithFormat:@"%@ hertz band", freq];
    [self addSubview:_slider];
    return self;
}
- (void)setValueLabelDB:(float)dB {
    _valueLabel.text = [NSString stringWithFormat:@"%+.0f", dB];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    _valueLabel.frame = CGRectMake(0, 0, w, 16);
    UILabel *freqLabel = [self viewWithTag:99];
    freqLabel.frame = CGRectMake(0, h - 16, w, 16);
    CGFloat trackLen = MAX(40.0, h - 40);
    _slider.transform = CGAffineTransformIdentity;
    _slider.bounds = CGRectMake(0, 0, trackLen, 31);
    _slider.center = CGPointMake(w / 2, h / 2);
    // -90 degrees: slider minimum at the bottom, maximum at the top.
    _slider.transform = CGAffineTransformMakeRotation(-M_PI_2);
}
@end

// MARK: - Rotary knob (vertical pan drag)

@interface PTEQKnob : UIControl
@property (nonatomic) float value;        // -12..+12 dB
@property (nonatomic, copy) NSString *title;
@end

@implementation PTEQKnob {
    float _dragStartValue;
}
- (instancetype)initWithTitle:(NSString *)title {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    _title = [title copy];
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pt_pan:)];
    [self addGestureRecognizer:pan];
    self.accessibilityLabel = title;
    self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    return self;
}
- (CGSize)intrinsicContentSize { return CGSizeMake(76, 76); }
- (void)setValue:(float)value {
    float clamped = value < -12 ? -12 : (value > 12 ? 12 : value);
    if (clamped == _value) return;
    _value = clamped;
    self.accessibilityValue = [NSString stringWithFormat:@"%+.1f dB", _value];
    [self setNeedsDisplay];
}
- (void)pt_pan:(UIPanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateBegan) _dragStartValue = _value;
    // Full 24 dB range over ~150 pt of upward drag.
    float delta = (float)-[pan translationInView:self].y * (24.f / 150.f);
    self.value = PTRoundTo(_dragStartValue + delta, 0.5f);
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
- (void)accessibilityIncrement { self.value = _value + 1; [self sendActionsForControlEvents:UIControlEventValueChanged]; }
- (void)accessibilityDecrement { self.value = _value - 1; [self sendActionsForControlEvents:UIControlEventValueChanged]; }
- (void)drawRect:(CGRect)rect {
    CGPoint center = CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
    CGFloat radius = MIN(rect.size.width, rect.size.height) / 2 - 6;
    float fraction = (_value + 12.f) / 24.f;
    CGFloat start = M_PI * 0.75;                    // 7:30 position (min)
    CGFloat sweep = M_PI * 1.5;                     // through top to 4:30 (max)
    // Track arc.
    UIBezierPath *track = [UIBezierPath bezierPathWithArcCenter:center radius:radius
        startAngle:start endAngle:start + sweep clockwise:YES];
    track.lineWidth = 4;
    track.lineCapStyle = kCGLineCapRound;
    [[UIColor colorWithWhite:0.28 alpha:1] setStroke];
    [track stroke];
    // Value arc.
    if (fraction > 0.001f) {
        UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:center radius:radius
            startAngle:start endAngle:start + sweep * fraction clockwise:YES];
        arc.lineWidth = 4;
        arc.lineCapStyle = kCGLineCapRound;
        [PTPanelRed() setStroke];
        [arc stroke];
    }
    // Body.
    UIBezierPath *body = [UIBezierPath bezierPathWithArcCenter:center radius:radius - 9
        startAngle:0 endAngle:M_PI * 2 clockwise:YES];
    [PTPanelCard() setFill];
    [body fill];
    [[UIColor colorWithWhite:0.35 alpha:1] setStroke];
    body.lineWidth = 1;
    [body stroke];
    // Pointer.
    CGFloat angle = start + sweep * fraction;
    CGPoint p1 = CGPointMake(center.x + cos(angle) * (radius - 20),
                             center.y + sin(angle) * (radius - 20));
    CGPoint p2 = CGPointMake(center.x + cos(angle) * (radius - 11),
                             center.y + sin(angle) * (radius - 11));
    UIBezierPath *pointer = [UIBezierPath bezierPath];
    [pointer moveToPoint:p1];
    [pointer addLineToPoint:p2];
    pointer.lineWidth = 3;
    pointer.lineCapStyle = kCGLineCapRound;
    [[UIColor whiteColor] setStroke];
    [pointer stroke];
}
@end

// MARK: - Panel view controller

@interface PTEQPanelViewController : UIViewController
@end

@implementation PTEQPanelViewController {
    UISwitch *_powerSwitch;
    PTEQSpectrumView *_spectrum;
    CADisplayLink *_displayLink;
    UIStackView *_chipStack;
    NSMutableArray<PTEQBandColumn *> *_bandColumns;
    PTEQKnob *_bassKnob, *_trebleKnob;
    UILabel *_bassValue, *_trebleValue;
    UISlider *_preampSlider, *_thresholdSlider, *_widthSlider, *_reverbSlider;
    UILabel *_preampValue, *_thresholdValue, *_widthValue, *_reverbValue;
    UISwitch *_limiterSwitch;
    UIView *_controlsContainer;
    NSString *_selectedPreset;
    unsigned int _persistGeneration;
}

- (PTEQEngine *)engine { return [PTEQEngine shared]; }

- (UILabel *)pt_label:(NSString *)text size:(CGFloat)size
               weight:(UIFontWeight)weight color:(UIColor *)color {
    UILabel *label = [[UILabel alloc] init];
    label.text = text;
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = color;
    return label;
}

// Horizontal slider row: [title 86] [slider] [value 58]
- (UIStackView *)pt_sliderRow:(NSString *)title min:(float)min max:(float)max
                       action:(SEL)action slider:(UISlider **)outSlider
                   valueLabel:(UILabel **)outValue {
    UILabel *titleLabel = [self pt_label:title size:13 weight:UIFontWeightMedium
                                   color:[UIColor whiteColor]];
    [titleLabel.widthAnchor constraintEqualToConstant:86].active = YES;
    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.continuous = YES;
    slider.minimumTrackTintColor = PTPanelRed();
    slider.maximumTrackTintColor = [UIColor colorWithWhite:0.28 alpha:1];
    slider.thumbTintColor = [UIColor whiteColor];
    slider.accessibilityLabel = title;
    [slider addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    UILabel *value = [self pt_label:@"" size:12 weight:UIFontWeightMedium
                              color:PTPanelGray()];
    value.textAlignment = NSTextAlignmentRight;
    value.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    [value.widthAnchor constraintEqualToConstant:58].active = YES;
    UIStackView *row = [[UIStackView alloc]
        initWithArrangedSubviews:@[titleLabel, slider, value]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.spacing = 10;
    row.alignment = UIStackViewAlignmentCenter;
    if (outSlider) *outSlider = slider;
    if (outValue) *outValue = value;
    return row;
}

- (UIStackView *)pt_knobColumn:(PTEQKnob *)knob title:(NSString *)title
                    valueLabel:(UILabel **)outValue {
    UILabel *titleLabel = [self pt_label:title size:13 weight:UIFontWeightSemibold
                                   color:[UIColor whiteColor]];
    UILabel *value = [self pt_label:@"+0.0 dB" size:11 weight:UIFontWeightMedium
                              color:PTPanelGray()];
    value.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium];
    UIStackView *col = [[UIStackView alloc]
        initWithArrangedSubviews:@[knob, titleLabel, value]];
    col.axis = UILayoutConstraintAxisVertical;
    col.spacing = 2;
    col.alignment = UIStackViewAlignmentCenter;
    if (outValue) *outValue = value;
    return col;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = PTPanelBG();

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 18;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:18],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-18],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-36],
    ]];

    // Header: title, power, close.
    UILabel *title = [self pt_label:@"Equalizer" size:21 weight:UIFontWeightBold
                              color:[UIColor whiteColor]];
    _powerSwitch = [[UISwitch alloc] init];
    _powerSwitch.onTintColor = PTPanelRed();
    _powerSwitch.accessibilityLabel = @"Equalizer power";
    [_powerSwitch addTarget:self action:@selector(pt_powerChanged)
           forControlEvents:UIControlEventValueChanged];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"]
           forState:UIControlStateNormal];
    close.tintColor = PTPanelGray();
    close.accessibilityLabel = @"Close";
    [close addTarget:self action:@selector(pt_close)
    forControlEvents:UIControlEventTouchUpInside];
    UIStackView *header = [[UIStackView alloc]
        initWithArrangedSubviews:@[title, _powerSwitch, close]];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 14;
    header.alignment = UIStackViewAlignmentCenter;
    [stack addArrangedSubview:header];

    _spectrum = [[PTEQSpectrumView alloc] initWithFrame:CGRectZero];
    [_spectrum.heightAnchor constraintEqualToConstant:92].active = YES;
    [stack addArrangedSubview:_spectrum];

    // Everything below the spectrum dims when power is off.
    _controlsContainer = [[UIView alloc] init];
    UIStackView *controls = [[UIStackView alloc] init];
    controls.axis = UILayoutConstraintAxisVertical;
    controls.spacing = 18;
    controls.translatesAutoresizingMaskIntoConstraints = NO;
    [_controlsContainer addSubview:controls];
    [NSLayoutConstraint activateConstraints:@[
        [controls.topAnchor constraintEqualToAnchor:_controlsContainer.topAnchor],
        [controls.leadingAnchor constraintEqualToAnchor:_controlsContainer.leadingAnchor],
        [controls.trailingAnchor constraintEqualToAnchor:_controlsContainer.trailingAnchor],
        [controls.bottomAnchor constraintEqualToAnchor:_controlsContainer.bottomAnchor],
    ]];
    [stack addArrangedSubview:_controlsContainer];

    // Preset chips (horizontal scroll).
    UIScrollView *chipScroll = [[UIScrollView alloc] init];
    chipScroll.showsHorizontalScrollIndicator = NO;
    [chipScroll.heightAnchor constraintEqualToConstant:36].active = YES;
    _chipStack = [[UIStackView alloc] init];
    _chipStack.axis = UILayoutConstraintAxisHorizontal;
    _chipStack.spacing = 8;
    _chipStack.alignment = UIStackViewAlignmentCenter;
    _chipStack.translatesAutoresizingMaskIntoConstraints = NO;
    [chipScroll addSubview:_chipStack];
    [NSLayoutConstraint activateConstraints:@[
        [_chipStack.topAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.topAnchor],
        [_chipStack.leadingAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.leadingAnchor],
        [_chipStack.trailingAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.trailingAnchor],
        [_chipStack.bottomAnchor constraintEqualToAnchor:chipScroll.contentLayoutGuide.bottomAnchor],
        [_chipStack.heightAnchor constraintEqualToAnchor:chipScroll.frameLayoutGuide.heightAnchor],
    ]];
    [controls addArrangedSubview:chipScroll];
    [self pt_rebuildChips];

    // 10 vertical band sliders.
    NSArray<NSString *> *freqs = @[@"31", @"62", @"125", @"250", @"500",
                                   @"1k", @"2k", @"4k", @"8k", @"16k"];
    _bandColumns = [NSMutableArray array];
    NSMutableArray *columns = [NSMutableArray array];
    for (NSInteger i = 0; i < PT_EQ_BANDS; i++) {
        PTEQBandColumn *col = [[PTEQBandColumn alloc] initWithFreqLabel:freqs[i] index:i];
        col.slider.tag = i;
        [col.slider addTarget:self action:@selector(pt_bandChanged:)
             forControlEvents:UIControlEventValueChanged];
        [_bandColumns addObject:col];
        [columns addObject:col];
    }
    UIStackView *bands = [[UIStackView alloc] initWithArrangedSubviews:columns];
    bands.axis = UILayoutConstraintAxisHorizontal;
    bands.distribution = UIStackViewDistributionFillEqually;
    bands.spacing = 2;
    [bands.heightAnchor constraintEqualToConstant:212].active = YES;
    [controls addArrangedSubview:bands];

    // Bass / treble knobs + preamp.
    _bassKnob = [[PTEQKnob alloc] initWithTitle:@"Bass"];
    [_bassKnob addTarget:self action:@selector(pt_bassChanged)
        forControlEvents:UIControlEventValueChanged];
    _trebleKnob = [[PTEQKnob alloc] initWithTitle:@"Treble"];
    [_trebleKnob addTarget:self action:@selector(pt_trebleChanged)
          forControlEvents:UIControlEventValueChanged];
    UIStackView *preampRow = [self pt_sliderRow:@"Preamp" min:-12 max:12
        action:@selector(pt_preampChanged:) slider:&_preampSlider
        valueLabel:&_preampValue];
    UIStackView *knobRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self pt_knobColumn:_bassKnob title:@"Bass" valueLabel:&_bassValue],
        [self pt_knobColumn:_trebleKnob title:@"Treble" valueLabel:&_trebleValue],
    ]];
    knobRow.axis = UILayoutConstraintAxisHorizontal;
    knobRow.distribution = UIStackViewDistributionFillEqually;
    [controls addArrangedSubview:knobRow];
    [controls addArrangedSubview:preampRow];

    // Limiter.
    UILabel *limiterTitle = [self pt_label:@"Limiter" size:13
                                    weight:UIFontWeightMedium color:[UIColor whiteColor]];
    _limiterSwitch = [[UISwitch alloc] init];
    _limiterSwitch.onTintColor = PTPanelRed();
    _limiterSwitch.accessibilityLabel = @"Limiter";
    [_limiterSwitch addTarget:self action:@selector(pt_limiterChanged)
             forControlEvents:UIControlEventValueChanged];
    UIView *spacer = [[UIView alloc] init];
    UIStackView *limiterRow = [[UIStackView alloc]
        initWithArrangedSubviews:@[limiterTitle, spacer, _limiterSwitch]];
    limiterRow.axis = UILayoutConstraintAxisHorizontal;
    limiterRow.alignment = UIStackViewAlignmentCenter;
    [controls addArrangedSubview:limiterRow];
    [controls addArrangedSubview:[self pt_sliderRow:@"Threshold" min:-24 max:0
        action:@selector(pt_thresholdChanged:) slider:&_thresholdSlider
        valueLabel:&_thresholdValue]];

    // Width + reverb.
    [controls addArrangedSubview:[self pt_sliderRow:@"Width" min:0 max:2
        action:@selector(pt_widthChanged:) slider:&_widthSlider
        valueLabel:&_widthValue]];
    [controls addArrangedSubview:[self pt_sliderRow:@"Reverb" min:0 max:1
        action:@selector(pt_reverbChanged:) slider:&_reverbSlider
        valueLabel:&_reverbValue]];

    // Footer: export diagnostics.
    UIButton *diagnostics = [UIButton buttonWithType:UIButtonTypeSystem];
    [diagnostics setTitle:@"Export Diagnostics" forState:UIControlStateNormal];
    [diagnostics setImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
                 forState:UIControlStateNormal];
    diagnostics.tintColor = PTPanelGray();
    diagnostics.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    diagnostics.contentEdgeInsets = UIEdgeInsetsMake(6, 10, 6, 10);
    [diagnostics addTarget:self action:@selector(pt_exportDiagnostics:)
          forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:diagnostics];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self pt_refreshFromEngine];
    _displayLink = [NSClassFromString(@"CADisplayLink") displayLinkWithTarget:self
                                               selector:@selector(pt_spectrumTick)];
    if (@available(iOS 15.0, *))
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(30, 30, 30);
    else
        _displayLink.preferredFramesPerSecond = 30;
    [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_displayLink invalidate];   // also breaks the display-link retain cycle
    _displayLink = nil;
    [[self engine] persistSettings];
}

- (void)pt_spectrumTick {
    [[self engine] copySpectrum:[_spectrum valuesBuffer] count:_spectrum.valueCount];
    [_spectrum setNeedsDisplay];
}

- (void)pt_close { [self dismissViewControllerAnimated:YES completion:nil]; }

// MARK: Preset chips

- (UIButton *)pt_chip:(NSString *)title action:(SEL)action {
    UIButton *chip = [UIButton buttonWithType:UIButtonTypeSystem];
    [chip setTitle:title forState:UIControlStateNormal];
    chip.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    chip.contentEdgeInsets = UIEdgeInsetsMake(7, 14, 7, 14);
    chip.layer.cornerRadius = 16;
    chip.layer.masksToBounds = YES;
    [chip addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return chip;
}

- (void)pt_rebuildChips {
    for (UIView *view in [_chipStack.arrangedSubviews copy]) {
        [_chipStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    for (NSString *name in [[self engine] presetNames]) {
        UIButton *chip = [self pt_chip:name action:@selector(pt_presetTapped:)];
        chip.accessibilityLabel = [NSString stringWithFormat:@"Preset %@", name];
        [_chipStack addArrangedSubview:chip];
    }
    UIButton *save = [self pt_chip:@"+ Save" action:@selector(pt_savePresetTapped)];
    save.accessibilityLabel = @"Save preset";
    [_chipStack addArrangedSubview:save];
    [self pt_refreshChipColors];
}

- (void)pt_refreshChipColors {
    for (UIView *view in _chipStack.arrangedSubviews) {
        if (![view isKindOfClass:[UIButton class]]) continue;
        UIButton *chip = (UIButton *)view;
        BOOL selected = _selectedPreset &&
            [chip.currentTitle isEqualToString:_selectedPreset];
        chip.backgroundColor = selected ? PTPanelRed() : PTPanelCard();
        [chip setTitleColor:selected ? [UIColor whiteColor] : PTPanelGray()
                   forState:UIControlStateNormal];
    }
}

- (void)pt_presetTapped:(UIButton *)sender {
    NSString *name = sender.currentTitle;
    [[self engine] applyPresetNamed:name];
    _selectedPreset = name;
    [self pt_refreshFromEngine];
    [self pt_refreshChipColors];
}

- (void)pt_savePresetTapped {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Save Preset" message:nil
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"Preset name";
        field.autocapitalizationType = UITextAutocapitalizationTypeWords;
        field.returnKeyType = UIReturnKeyDone;
    }];
    __weak PTEQPanelViewController *weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Save"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            PTEQPanelViewController *self = weakSelf;
            NSString *name = [alert.textFields.firstObject.text
                stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!self || !name.length) return;
            [[self engine] savePresetNamed:name];
            self->_selectedPreset = name;
            [self pt_rebuildChips];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// MARK: Control actions (live bind + debounced persist)

- (void)pt_changed {
    if (_selectedPreset) {   // manual tweak: no preset is "active" anymore
        _selectedPreset = nil;
        [self pt_refreshChipColors];
    }
    unsigned int gen = ++_persistGeneration;
    __weak PTEQPanelViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PTEQPanelViewController *strong = weakSelf;
        if (strong && strong->_persistGeneration == gen)
            [[PTEQEngine shared] persistSettings];
    });
}

- (void)pt_powerChanged {
    [self engine].enabled = _powerSwitch.isOn;
    [self pt_refreshPowerState];
    [self pt_changed];
}
- (void)pt_refreshPowerState {
    BOOL on = [self engine].enabled;
    _controlsContainer.alpha = on ? 1.0 : 0.35;
    _controlsContainer.userInteractionEnabled = on;
}
- (void)pt_bandChanged:(UISlider *)sender {
    float dB = PTRoundTo(sender.value, 0.5f);
    sender.value = dB;
    [[self engine] setBandGain:dB atIndex:sender.tag];
    [_bandColumns[sender.tag] setValueLabelDB:dB];
    [self pt_changed];
}
- (void)pt_bassChanged {
    [self engine].bassDB = _bassKnob.value;
    _bassValue.text = [NSString stringWithFormat:@"%+.1f dB", _bassKnob.value];
    [self pt_changed];
}
- (void)pt_trebleChanged {
    [self engine].trebleDB = _trebleKnob.value;
    _trebleValue.text = [NSString stringWithFormat:@"%+.1f dB", _trebleKnob.value];
    [self pt_changed];
}
- (void)pt_preampChanged:(UISlider *)sender {
    float dB = PTRoundTo(sender.value, 0.5f);
    sender.value = dB;
    [self engine].preampDB = dB;
    _preampValue.text = [NSString stringWithFormat:@"%+.1f dB", dB];
    [self pt_changed];
}
- (void)pt_limiterChanged {
    [self engine].limiterEnabled = _limiterSwitch.isOn;
    _thresholdSlider.enabled = _limiterSwitch.isOn;
    [self pt_changed];
}
- (void)pt_thresholdChanged:(UISlider *)sender {
    float dB = PTRoundTo(sender.value, 0.5f);
    sender.value = dB;
    [self engine].limiterThresholdDB = dB;
    _thresholdValue.text = [NSString stringWithFormat:@"%.1f dB", dB];
    [self pt_changed];
}
- (void)pt_widthChanged:(UISlider *)sender {
    float v = PTRoundTo(sender.value, 0.05f);
    sender.value = v;
    [self engine].stereoWidth = v;
    _widthValue.text = [NSString stringWithFormat:@"%.0f%%", v * 100];
    [self pt_changed];
}
- (void)pt_reverbChanged:(UISlider *)sender {
    float v = PTRoundTo(sender.value, 0.01f);
    sender.value = v;
    [self engine].reverbMix = v;
    _reverbValue.text = [NSString stringWithFormat:@"%.0f%%", v * 100];
    [self pt_changed];
}

- (void)pt_refreshFromEngine {
    PTEQEngine *e = [self engine];
    _powerSwitch.on = e.enabled;
    for (NSInteger i = 0; i < PT_EQ_BANDS; i++) {
        float dB = [e bandGainAtIndex:i];
        _bandColumns[i].slider.value = dB;
        [_bandColumns[i] setValueLabelDB:dB];
    }
    _bassKnob.value = e.bassDB;
    _bassValue.text = [NSString stringWithFormat:@"%+.1f dB", e.bassDB];
    _trebleKnob.value = e.trebleDB;
    _trebleValue.text = [NSString stringWithFormat:@"%+.1f dB", e.trebleDB];
    _preampSlider.value = e.preampDB;
    _preampValue.text = [NSString stringWithFormat:@"%+.1f dB", e.preampDB];
    _limiterSwitch.on = e.limiterEnabled;
    _thresholdSlider.value = e.limiterThresholdDB;
    _thresholdSlider.enabled = e.limiterEnabled;
    _thresholdValue.text = [NSString stringWithFormat:@"%.1f dB", e.limiterThresholdDB];
    _widthSlider.value = e.stereoWidth;
    _widthValue.text = [NSString stringWithFormat:@"%.0f%%", e.stereoWidth * 100];
    _reverbSlider.value = e.reverbMix;
    _reverbValue.text = [NSString stringWithFormat:@"%.0f%%", e.reverbMix * 100];
    [self pt_refreshPowerState];
}

// MARK: Diagnostics export

- (void)pt_exportDiagnostics:(UIButton *)sender {
    NSURL *url = [PTDiagnostics exportFileURL];
    if (!url) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"No Diagnostics Yet"
            message:@"Nothing has been logged yet. Play something, then try again."
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK"
            style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = sender;   // iPad anchor
    share.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:share animated:YES completion:nil];
}

@end

// MARK: - Presentation

@implementation PTEQPanel

+ (void)presentOverViewController:(UIViewController *)vc {
    if (!vc) return;
    if (!PT_FLAG_EQ) {
        PTLog(@"panel not presented: pt.eq kill switch off");
        [PTDiagnostics log:@"EQ: panel not presented: pt.eq kill switch off"];
        return;
    }
    UIViewController *top = vc;
    while (top.presentedViewController) top = top.presentedViewController;
    if ([top isKindOfClass:[PTEQPanelViewController class]]) return;
    PTEQPanelViewController *panel = [[PTEQPanelViewController alloc] init];
    panel.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = panel.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent,
                          UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
        sheet.preferredCornerRadius = 20;
    }
    [top presentViewController:panel animated:YES completion:nil];
}

@end
