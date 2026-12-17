// PTEQEngine.m — 10-band EQ + shelves + width + Schroeder reverb + lookahead
// limiter + FFT analyzer, installed as an MTAudioProcessingTap on an
// AVPlayerItem's audio track. Pure ObjC+C, ARC, iOS 16.4+.
//
// Real-time contract: the process callback only reads plain C struct fields
// (double-buffered params, flipped atomically from the main thread), touches
// preallocated delay lines, and writes the analyzer ring. No allocation, no
// locks, no ObjC messaging, no logging in process. Prepare/unprepare/finalize
// are not render callbacks and may log / message the engine.
#import "PTCommon.h"
#import "PTDiagnostics.h"
#import <MediaToolbox/MediaToolbox.h>
#import <Accelerate/Accelerate.h>
#import <math.h>
#import <string.h>
#import <stdlib.h>

static const float kPTBandFreqs[PT_EQ_BANDS] = {
    31.f, 62.f, 125.f, 250.f, 500.f, 1000.f, 2000.f, 4000.f, 8000.f, 16000.f
};
#define PT_BASS_SHELF_HZ    100.f
#define PT_TREBLE_SHELF_HZ  8000.f
#define PT_PEAKING_Q        1.1f
#define PT_SHELF_SLOPE      1.0f
#define PT_NUM_FILTERS      (PT_EQ_BANDS + 2)   // bass shelf, 10 peaking, treble shelf
#define PT_CEILING_DB       (-0.3f)

// Delay-line capacities sized for 48 kHz (longer rates clamp lengths, which
// only shortens the reverb / lookahead slightly — never overruns).
#define PT_COMB_CAP   2048
#define PT_AP_CAP     1024
#define PT_LIM_RING   512          // power of two; 5 ms @ 48 kHz = 240
#define PT_RING_SIZE  4096         // analyzer ring, power of two
#define PT_FFT_N      1024
#define PT_FFT_LOG2   10
#define PT_MAX_SPECTRUM 256

static NSString *const kPTSettingsKey = @"pt.eq.settings.v1";
static NSString *const kPTUserPresetsKey = @"pt.eq.userPresets.v1";

typedef struct {
    float b0, b1, b2, a1, a2;      // a0 normalized to 1
} PTBiquadCoeffs;

// One immutable parameter snapshot. Main thread writes the inactive copy and
// flips `active`; the render thread copies the active one per block.
typedef struct {
    int   enabled;
    int   limiterEnabled;
    float preampGain;              // linear
    float width;                   // 0..2
    float reverbMix;               // 0..1
    float limiterThresholdLin;
    float ceilingLin;
    float limiterAttackCoeff;      // per-sample envelope coefficients
    float limiterReleaseCoeff;
    unsigned int filterMask;       // bit f set => run filter f (skip flat bands)
    PTBiquadCoeffs coeffs[PT_NUM_FILTERS];
} PTParams;

typedef struct {
    volatile int refCount;         // engine holds 1; each live tap holds 1
    void *engine;                  // unretained; engine is a singleton
    PTParams params[2];
    volatile int activeParams;
    // Format captured in prepare.
    double sampleRate;
    int channels;
    int isFloat32;
    int isInterleaved;
    volatile int prepared;
    // Biquad state [channel][filter].
    float bx1[2][PT_NUM_FILTERS], bx2[2][PT_NUM_FILTERS];
    float by1[2][PT_NUM_FILTERS], by2[2][PT_NUM_FILTERS];
    int wasEnabled;
    // Schroeder reverb: 4 feedback combs (damped) -> 2 series allpasses.
    float combBuf[2][4][PT_COMB_CAP];
    float combLP[2][4];
    int   combIdx[2][4];
    int   combLen[2][4];
    float apBuf[2][2][PT_AP_CAP];
    int   apIdx[2][2];
    int   apLen[2][2];
    int   wasReverbOn;
    // Limiter lookahead ring + gain envelope.
    float limBuf[2][PT_LIM_RING];
    int   limWrite;
    int   limLen;
    float limGain;
    // Analyzer ring (mono, post-processing). Single writer (render thread).
    float ring[PT_RING_SIZE];
    volatile unsigned int ringWrite;   // monotonic sample counter
} PTDSPState;

static float PTClampF(float x, float lo, float hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

// MARK: - RBJ Audio EQ Cookbook coefficients (double precision, stored float)

static PTBiquadCoeffs PTPeakingCoeffs(double freq, double gainDB, double q, double sr) {
    double A = pow(10.0, gainDB / 40.0);
    double w = 2.0 * M_PI * freq / sr;
    double alpha = sin(w) / (2.0 * q);
    double cw = cos(w);
    double b0 = 1.0 + alpha * A, b1 = -2.0 * cw, b2 = 1.0 - alpha * A;
    double a0 = 1.0 + alpha / A, a1 = -2.0 * cw, a2 = 1.0 - alpha / A;
    PTBiquadCoeffs c = { (float)(b0/a0), (float)(b1/a0), (float)(b2/a0),
                         (float)(a1/a0), (float)(a2/a0) };
    return c;
}

static PTBiquadCoeffs PTShelfCoeffs(double freq, double gainDB, double slope,
                                    double sr, BOOL highShelf) {
    double A = pow(10.0, gainDB / 40.0);
    double w = 2.0 * M_PI * freq / sr;
    double cw = cos(w), sw = sin(w);
    double alpha = sw / 2.0 * sqrt((A + 1.0/A) * (1.0/slope - 1.0) + 2.0);
    double t = 2.0 * sqrt(A) * alpha;
    double b0, b1, b2, a0, a1, a2;
    if (!highShelf) {
        b0 =      A * ((A+1) - (A-1)*cw + t);
        b1 =  2 * A * ((A-1) - (A+1)*cw);
        b2 =      A * ((A+1) - (A-1)*cw - t);
        a0 =           (A+1) + (A-1)*cw + t;
        a1 = -2 *     ((A-1) + (A+1)*cw);
        a2 =           (A+1) + (A-1)*cw - t;
    } else {
        b0 =      A * ((A+1) + (A-1)*cw + t);
        b1 = -2 * A * ((A-1) + (A+1)*cw);
        b2 =      A * ((A+1) + (A-1)*cw - t);
        a0 =           (A+1) - (A-1)*cw + t;
        a1 =  2 *     ((A-1) - (A+1)*cw);
        a2 =           (A+1) - (A-1)*cw - t;
    }
    PTBiquadCoeffs c = { (float)(b0/a0), (float)(b1/a0), (float)(b2/a0),
                         (float)(a1/a0), (float)(a2/a0) };
    return c;
}

static inline float PTBiquadRun(PTBiquadCoeffs c, float x,
                                float *x1, float *x2, float *y1, float *y2) {
    float y = c.b0*x + c.b1*(*x1) + c.b2*(*x2) - c.a1*(*y1) - c.a2*(*y2);
    *x2 = *x1; *x1 = x;
    *y2 = *y1; *y1 = y;
    if (fabsf(y) < 1e-18f) *y1 = 0.f;   // flush denormals
    return y;
}

// Freeverb-style tunings (44.1 kHz reference), scaled to the actual rate.
// Right channel gets a small spread offset for stereo decorrelation.
static void PTConfigureDelayLengths(PTDSPState *s, double sr) {
    static const int kCombBase[4] = { 1116, 1188, 1277, 1356 };
    static const int kAPBase[2]   = { 556, 441 };
    double scale = sr / 44100.0;
    int spread = (int)lrint(23.0 * scale);
    for (int ch = 0; ch < 2; ch++) {
        for (int i = 0; i < 4; i++) {
            int len = (int)lrint(kCombBase[i] * scale) + (ch ? spread : 0);
            s->combLen[ch][i] = len < 1 ? 1 : (len > PT_COMB_CAP ? PT_COMB_CAP : len);
            s->combIdx[ch][i] = 0;
        }
        for (int i = 0; i < 2; i++) {
            int len = (int)lrint(kAPBase[i] * scale) + (ch ? spread : 0);
            s->apLen[ch][i] = len < 1 ? 1 : (len > PT_AP_CAP ? PT_AP_CAP : len);
            s->apIdx[ch][i] = 0;
        }
    }
    int look = (int)lrint(sr * 0.005);          // ~5 ms lookahead
    s->limLen = look < 1 ? 1 : (look > PT_LIM_RING - 1 ? PT_LIM_RING - 1 : look);
    s->limWrite = 0;
}

static void PTResetDSPState(PTDSPState *s) {
    memset(s->bx1, 0, sizeof(s->bx1)); memset(s->bx2, 0, sizeof(s->bx2));
    memset(s->by1, 0, sizeof(s->by1)); memset(s->by2, 0, sizeof(s->by2));
    memset(s->combBuf, 0, sizeof(s->combBuf));
    memset(s->combLP, 0, sizeof(s->combLP));
    memset(s->apBuf, 0, sizeof(s->apBuf));
    memset(s->limBuf, 0, sizeof(s->limBuf));
    s->limGain = 1.f;
    s->wasEnabled = 0;
    s->wasReverbOn = 0;
}

static inline float PTReverbSample(PTDSPState *s, int ch, float in) {
    float wet = 0.f;
    for (int i = 0; i < 4; i++) {
        int idx = s->combIdx[ch][i];
        float delayed = s->combBuf[ch][i][idx];
        // One-pole damping in the feedback path (Freeverb: damp 0.2).
        s->combLP[ch][i] = delayed * 0.8f + s->combLP[ch][i] * 0.2f;
        s->combBuf[ch][i][idx] = in + s->combLP[ch][i] * 0.84f;
        s->combIdx[ch][i] = (idx + 1 >= s->combLen[ch][i]) ? 0 : idx + 1;
        wet += delayed;
    }
    wet *= 0.25f;
    for (int i = 0; i < 2; i++) {
        int idx = s->apIdx[ch][i];
        float delayed = s->apBuf[ch][i][idx];
        float y = -wet + delayed;
        s->apBuf[ch][i][idx] = wet + delayed * 0.5f;
        s->apIdx[ch][i] = (idx + 1 >= s->apLen[ch][i]) ? 0 : idx + 1;
        wet = y;
    }
    return wet * 0.35f;   // overall wet trim; mix is applied by the caller
}

@interface PTEQEngine () {
    PTDSPState *_state;
    float _bandDB[PT_EQ_BANDS];
    BOOL _enabled;
    float _preampDB, _bassDB, _trebleDB;
    BOOL _limiterEnabled;
    float _limiterThresholdDB, _stereoWidth, _reverbMix;
    double _sampleRate;                    // last rate seen in prepare (48k default)
    __weak AVPlayerItem *_attachedItem;
    AVAudioMix *_installedMix;
    AVAudioMix *_previousMix;
    unsigned int _attachGeneration;
    unsigned int _persistGeneration;
    // Analyzer scratch (main-thread use only).
    FFTSetup _fftSetup;
    float _window[PT_FFT_N];
    float _fftIn[PT_FFT_N];
    float _fftReal[PT_FFT_N / 2], _fftImag[PT_FFT_N / 2];
    float _fftMag2[PT_FFT_N / 2];
    float _smooth[PT_MAX_SPECTRUM];
    NSInteger _smoothCount;
}
- (void)pt_sampleRateChanged:(double)sr;
- (void)pt_recomputeParamsLocked;
- (void)pt_schedulePersist;
@end

// MARK: - MTAudioProcessingTap callbacks

static void PTTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    (void)tap;
    *tapStorageOut = clientInfo;   // PTDSPState*, refcount held by the tap
}

static void PTTapFinalize(MTAudioProcessingTapRef tap) {
    PTDSPState *s = (PTDSPState *)MTAudioProcessingTapGetStorage(tap);
    if (!s) return;
    // The singleton engine holds its own reference, so this normally never
    // reaches zero; free only if the engine itself is gone.
    if (__atomic_sub_fetch((int *)&s->refCount, 1, __ATOMIC_ACQ_REL) == 0) free(s);
}

static void PTTapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames,
                         const AudioStreamBasicDescription *format) {
    (void)maxFrames;
    PTDSPState *s = (PTDSPState *)MTAudioProcessingTapGetStorage(tap);
    if (!s || !format) return;
    s->sampleRate = format->mSampleRate > 0 ? format->mSampleRate : 48000.0;
    s->channels = (int)format->mChannelsPerFrame;
    s->isFloat32 = (format->mFormatID == kAudioFormatLinearPCM) &&
                   (format->mFormatFlags & kAudioFormatFlagIsFloat) &&
                   format->mBitsPerChannel == 32;
    s->isInterleaved = !(format->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    PTConfigureDelayLengths(s, s->sampleRate);
    PTResetDSPState(s);
    s->prepared = 1;
    PTLog(@"tap prepare sr=%.0f ch=%d float32=%d interleaved=%d bits=%u",
          s->sampleRate, s->channels, s->isFloat32, s->isInterleaved,
          (unsigned)format->mBitsPerChannel);
    [PTDiagnostics log:@"EQ: tap prepare sr=%.0f ch=%d float32=%d interleaved=%d bits=%u",
          s->sampleRate, s->channels, s->isFloat32, s->isInterleaved,
          (unsigned)format->mBitsPerChannel];
    if (!s->isFloat32) {
        PTLog(@"tap bypass: non-float32 format, passing through unprocessed");
        [PTDiagnostics log:@"EQ: tap bypass: non-float32 format (bits=%u flags=0x%x), pass-through",
              (unsigned)format->mBitsPerChannel, (unsigned)format->mFormatFlags];
    }
    // Recompute coefficients for the real sample rate (prepare is not a
    // render callback, so messaging the singleton engine here is safe).
    PTEQEngine *engine = (__bridge PTEQEngine *)s->engine;
    [engine pt_sampleRateChanged:s->sampleRate];
}

static void PTTapUnprepare(MTAudioProcessingTapRef tap) {
    PTDSPState *s = (PTDSPState *)MTAudioProcessingTapGetStorage(tap);
    if (s) s->prepared = 0;
}

// REAL-TIME: no allocation, no locks, no ObjC, no logging.
static void PTTapProcess(MTAudioProcessingTapRef tap, CMItemCount numberFrames,
                         MTAudioProcessingTapFlags flags,
                         AudioBufferList *bufferListInOut,
                         CMItemCount *numberFramesOut,
                         MTAudioProcessingTapFlags *flagsOut) {
    PTDSPState *s = (PTDSPState *)MTAudioProcessingTapGetStorage(tap);
    OSStatus err = MTAudioProcessingTapGetSourceAudio(tap, numberFrames,
                        bufferListInOut, flagsOut, NULL, numberFramesOut);
    if (err != noErr || !s || !numberFramesOut) return;
    CMItemCount frames = *numberFramesOut;
    if (frames <= 0 || !s->isFloat32) return;   // non-float: pass through

    int channels = s->channels < 1 ? 1 : s->channels;
    int procCh = channels > 2 ? 2 : channels;   // extra channels untouched
    float *ptr[2] = { NULL, NULL };
    int stride[2] = { 1, 1 };
    if (s->isInterleaved) {
        if (bufferListInOut->mNumberBuffers < 1) return;
        AudioBuffer *b = &bufferListInOut->mBuffers[0];
        if (!b->mData) return;
        int bufCh = b->mNumberChannels > 0 ? (int)b->mNumberChannels : channels;
        if (procCh > bufCh) procCh = bufCh;
        for (int c = 0; c < procCh; c++) {
            ptr[c] = (float *)b->mData + c;
            stride[c] = bufCh;
        }
    } else {
        if ((int)bufferListInOut->mNumberBuffers < procCh)
            procCh = (int)bufferListInOut->mNumberBuffers;
        if (procCh < 1) return;
        for (int c = 0; c < procCh; c++) {
            ptr[c] = (float *)bufferListInOut->mBuffers[c].mData;
            if (!ptr[c]) return;
        }
    }

    PTParams p = s->params[__atomic_load_n((int *)&s->activeParams, __ATOMIC_ACQUIRE)];

    if (p.enabled && !s->wasEnabled) {          // avoid stale-state click
        memset(s->bx1, 0, sizeof(s->bx1)); memset(s->bx2, 0, sizeof(s->bx2));
        memset(s->by1, 0, sizeof(s->by1)); memset(s->by2, 0, sizeof(s->by2));
    }
    s->wasEnabled = p.enabled;
    int reverbOn = p.enabled && p.reverbMix > 0.001f;
    if (reverbOn && !s->wasReverbOn) {          // drop any stale tail
        memset(s->combBuf, 0, sizeof(s->combBuf));
        memset(s->combLP, 0, sizeof(s->combLP));
        memset(s->apBuf, 0, sizeof(s->apBuf));
    }
    s->wasReverbOn = reverbOn;

    for (CMItemCount i = 0; i < frames; i++) {
        float x[2] = { 0.f, 0.f };
        for (int c = 0; c < procCh; c++) x[c] = ptr[c][i * stride[c]];

        if (p.enabled) {
            for (int c = 0; c < procCh; c++) x[c] *= p.preampGain;
            for (int f = 0; f < PT_NUM_FILTERS; f++) {
                if (!(p.filterMask & (1u << f))) continue;
                for (int c = 0; c < procCh; c++)
                    x[c] = PTBiquadRun(p.coeffs[f], x[c],
                                       &s->bx1[c][f], &s->bx2[c][f],
                                       &s->by1[c][f], &s->by2[c][f]);
            }
            if (procCh == 2 && p.width != 1.f) {   // mid/side width
                float mid = (x[0] + x[1]) * 0.5f;
                float side = (x[0] - x[1]) * 0.5f * p.width;
                x[0] = mid + side;
                x[1] = mid - side;
            }
            if (reverbOn) {
                for (int c = 0; c < procCh; c++) {
                    float wet = PTReverbSample(s, c, x[c]);
                    x[c] = x[c] * (1.f - 0.25f * p.reverbMix) + wet * p.reverbMix;
                }
            }
        }

        // Limiter delay line is always fed so toggling it never replays
        // stale audio; output is only taken from it while it is active.
        float delayed[2] = { 0.f, 0.f };
        int readIdx = s->limWrite - s->limLen;
        if (readIdx < 0) readIdx += PT_LIM_RING;
        for (int c = 0; c < procCh; c++) {
            delayed[c] = s->limBuf[c][readIdx];
            s->limBuf[c][s->limWrite] = x[c];
        }
        s->limWrite = (s->limWrite + 1) & (PT_LIM_RING - 1);

        float y[2] = { 0.f, 0.f };
        if (p.enabled && p.limiterEnabled) {
            float peak = fabsf(x[0]);
            if (procCh > 1) peak = fmaxf(peak, fabsf(x[1]));
            float target = peak > p.limiterThresholdLin
                         ? p.limiterThresholdLin / peak : 1.f;
            float coeff = target < s->limGain ? p.limiterAttackCoeff
                                              : p.limiterReleaseCoeff;
            s->limGain += (target - s->limGain) * coeff;
            for (int c = 0; c < procCh; c++)
                y[c] = PTClampF(delayed[c] * s->limGain,
                                -p.ceilingLin, p.ceilingLin);
        } else {
            s->limGain = 1.f;
            for (int c = 0; c < procCh; c++)
                y[c] = p.enabled ? PTClampF(x[c], -1.f, 1.f) : x[c];
        }

        for (int c = 0; c < procCh; c++) ptr[c][i * stride[c]] = y[c];

        float mono = procCh > 1 ? (y[0] + y[1]) * 0.5f : y[0];
        s->ring[s->ringWrite & (PT_RING_SIZE - 1)] = mono;
        s->ringWrite++;
    }
}

@implementation PTEQEngine

+ (instancetype)shared {
    static PTEQEngine *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[PTEQEngine alloc] init]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _state = (PTDSPState *)calloc(1, sizeof(PTDSPState));
    _state->refCount = 1;
    _state->engine = (__bridge void *)self;
    _state->sampleRate = 48000.0;
    _state->channels = 2;
    _state->isFloat32 = 1;
    _state->isInterleaved = 1;
    _state->limGain = 1.f;
    PTConfigureDelayLengths(_state, 48000.0);
    _sampleRate = 48000.0;
    // Defaults (overwritten by loadPersistedSettings when present).
    _enabled = YES;
    _limiterEnabled = YES;
    _limiterThresholdDB = -1.f;
    _stereoWidth = 1.f;
    _reverbMix = 0.f;
    _fftSetup = vDSP_create_fftsetup(PT_FFT_LOG2, kFFTRadix2);
    vDSP_hann_window(_window, PT_FFT_N, vDSP_HANN_NORM);
    [self loadPersistedSettings];
    @synchronized (self) { [self pt_recomputeParamsLocked]; }
    return self;
}

- (void)dealloc {
    if (_fftSetup) vDSP_destroy_fftsetup(_fftSetup);
    if (_state && __atomic_sub_fetch((int *)&_state->refCount, 1, __ATOMIC_ACQ_REL) == 0)
        free(_state);
}

// MARK: Parameter snapshot (main thread; render thread only reads)

- (void)pt_recomputeParamsLocked {
    double sr = _sampleRate > 0 ? _sampleRate : 48000.0;
    double maxFreq = sr * 0.45;
    PTParams p;
    memset(&p, 0, sizeof(p));
    p.enabled = _enabled ? 1 : 0;
    p.limiterEnabled = _limiterEnabled ? 1 : 0;
    p.preampGain = powf(10.f, _preampDB / 20.f);
    p.width = _stereoWidth;
    p.reverbMix = _reverbMix;
    p.limiterThresholdLin = powf(10.f, _limiterThresholdDB / 20.f);
    p.ceilingLin = powf(10.f, PT_CEILING_DB / 20.f);
    // Attack tau 1.5 ms settles inside the 5 ms lookahead; release 120 ms.
    p.limiterAttackCoeff  = (float)(1.0 - exp(-1.0 / (0.0015 * sr)));
    p.limiterReleaseCoeff = (float)(1.0 - exp(-1.0 / (0.120 * sr)));

    float gains[PT_NUM_FILTERS];
    gains[0] = _bassDB;
    for (int i = 0; i < PT_EQ_BANDS; i++) gains[1 + i] = _bandDB[i];
    gains[PT_NUM_FILTERS - 1] = _trebleDB;
    p.coeffs[0] = PTShelfCoeffs(fmin(PT_BASS_SHELF_HZ, maxFreq), _bassDB,
                                PT_SHELF_SLOPE, sr, NO);
    for (int i = 0; i < PT_EQ_BANDS; i++)
        p.coeffs[1 + i] = PTPeakingCoeffs(fmin(kPTBandFreqs[i], maxFreq),
                                          _bandDB[i], PT_PEAKING_Q, sr);
    p.coeffs[PT_NUM_FILTERS - 1] = PTShelfCoeffs(fmin(PT_TREBLE_SHELF_HZ, maxFreq),
                                                 _trebleDB, PT_SHELF_SLOPE, sr, YES);
    for (int f = 0; f < PT_NUM_FILTERS; f++)
        if (fabsf(gains[f]) > 0.01f) p.filterMask |= (1u << f);

    int inactive = 1 - __atomic_load_n((int *)&_state->activeParams, __ATOMIC_RELAXED);
    _state->params[inactive] = p;
    __atomic_store_n((int *)&_state->activeParams, inactive, __ATOMIC_RELEASE);
}

- (void)pt_sampleRateChanged:(double)sr {
    @synchronized (self) {
        if (fabs(sr - _sampleRate) < 1.0) return;
        _sampleRate = sr;
        [self pt_recomputeParamsLocked];
    }
}

- (void)pt_schedulePersist {
    unsigned int gen = ++_persistGeneration;
    __weak PTEQEngine *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PTEQEngine *strong = weakSelf;
        if (strong && strong->_persistGeneration == gen)
            [strong persistSettings];
    });
}

// MARK: Properties (clamp, recompute, debounced persist)

- (BOOL)enabled { return _enabled; }
- (void)setEnabled:(BOOL)v {
    @synchronized (self) { _enabled = v; [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (float)preampDB { return _preampDB; }
- (void)setPreampDB:(float)v {
    @synchronized (self) { _preampDB = PTClampF(v, -12, 12); [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (float)bassDB { return _bassDB; }
- (void)setBassDB:(float)v {
    @synchronized (self) { _bassDB = PTClampF(v, -12, 12); [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (float)trebleDB { return _trebleDB; }
- (void)setTrebleDB:(float)v {
    @synchronized (self) { _trebleDB = PTClampF(v, -12, 12); [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (BOOL)limiterEnabled { return _limiterEnabled; }
- (void)setLimiterEnabled:(BOOL)v {
    @synchronized (self) { _limiterEnabled = v; [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (float)limiterThresholdDB { return _limiterThresholdDB; }
- (void)setLimiterThresholdDB:(float)v {
    @synchronized (self) { _limiterThresholdDB = PTClampF(v, -24, 0); [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (float)stereoWidth { return _stereoWidth; }
- (void)setStereoWidth:(float)v {
    @synchronized (self) { _stereoWidth = PTClampF(v, 0, 2); [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (float)reverbMix { return _reverbMix; }
- (void)setReverbMix:(float)v {
    @synchronized (self) { _reverbMix = PTClampF(v, 0, 1); [self pt_recomputeParamsLocked]; }
    [self pt_schedulePersist];
}
- (void)setBandGain:(float)dB atIndex:(NSInteger)i {
    if (i < 0 || i >= PT_EQ_BANDS) return;
    @synchronized (self) {
        _bandDB[i] = PTClampF(dB, -12, 12);
        [self pt_recomputeParamsLocked];
    }
    [self pt_schedulePersist];
}
- (float)bandGainAtIndex:(NSInteger)i {
    if (i < 0 || i >= PT_EQ_BANDS) return 0;
    return _bandDB[i];
}

// MARK: Persistence

- (NSDictionary *)pt_settingsDictionaryLocked {
    NSMutableArray *bands = [NSMutableArray arrayWithCapacity:PT_EQ_BANDS];
    for (int i = 0; i < PT_EQ_BANDS; i++) [bands addObject:@(_bandDB[i])];
    return @{ @"bands": bands,
              @"enabled": @(_enabled),
              @"preamp": @(_preampDB),
              @"bass": @(_bassDB),
              @"treble": @(_trebleDB),
              @"limiter": @(_limiterEnabled),
              @"limiterThreshold": @(_limiterThresholdDB),
              @"width": @(_stereoWidth),
              @"reverb": @(_reverbMix) };
}

- (void)pt_applySettingsDictionaryLocked:(NSDictionary *)d full:(BOOL)full {
    NSArray *bands = d[@"bands"];
    if ([bands isKindOfClass:[NSArray class]])
        for (int i = 0; i < PT_EQ_BANDS && i < (int)bands.count; i++)
            if ([bands[i] isKindOfClass:[NSNumber class]])
                _bandDB[i] = PTClampF([bands[i] floatValue], -12, 12);
    if (d[@"preamp"]) _preampDB = PTClampF([d[@"preamp"] floatValue], -12, 12);
    if (d[@"bass"])   _bassDB   = PTClampF([d[@"bass"] floatValue], -12, 12);
    if (d[@"treble"]) _trebleDB = PTClampF([d[@"treble"] floatValue], -12, 12);
    if (full) {   // persisted settings / user presets carry everything
        if (d[@"enabled"]) _enabled = [d[@"enabled"] boolValue];
        if (d[@"limiter"]) _limiterEnabled = [d[@"limiter"] boolValue];
        if (d[@"limiterThreshold"])
            _limiterThresholdDB = PTClampF([d[@"limiterThreshold"] floatValue], -24, 0);
        if (d[@"width"])  _stereoWidth = PTClampF([d[@"width"] floatValue], 0, 2);
        if (d[@"reverb"]) _reverbMix   = PTClampF([d[@"reverb"] floatValue], 0, 1);
    } else {      // built-in presets: honor extras only when specified
        if (d[@"limiter"]) _limiterEnabled = [d[@"limiter"] boolValue];
        if (d[@"width"])   _stereoWidth = PTClampF([d[@"width"] floatValue], 0, 2);
        if (d[@"reverb"])  _reverbMix   = PTClampF([d[@"reverb"] floatValue], 0, 1);
    }
}

- (void)persistSettings {
    NSDictionary *d;
    @synchronized (self) { d = [self pt_settingsDictionaryLocked]; }
    [[NSUserDefaults standardUserDefaults] setObject:d forKey:kPTSettingsKey];
}

- (void)loadPersistedSettings {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults]
                       dictionaryForKey:kPTSettingsKey];
    if (!d) return;
    @synchronized (self) {
        [self pt_applySettingsDictionaryLocked:d full:YES];
        [self pt_recomputeParamsLocked];
    }
}

// MARK: Presets

+ (NSDictionary<NSString *, NSDictionary *> *)pt_builtinPresets {
    static NSDictionary *presets;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        presets = @{
            @"Flat":       @{ @"bands": @[@0,@0,@0,@0,@0,@0,@0,@0,@0,@0],
                              @"preamp": @0, @"bass": @0, @"treble": @0 },
            @"Bass Boost": @{ @"bands": @[@6,@5,@4,@2,@0,@-1,@0,@1,@2,@3],
                              @"preamp": @-3, @"bass": @4, @"treble": @1 },
            @"Vocal":      @{ @"bands": @[@-2,@-1,@0,@2,@4,@4,@3,@2,@1,@0],
                              @"preamp": @-2, @"bass": @-2, @"treble": @2 },
            @"Rock":       @{ @"bands": @[@5,@4,@2,@0,@-1,@0,@2,@3,@4,@5],
                              @"preamp": @-3, @"bass": @3, @"treble": @3 },
            @"Jazz":       @{ @"bands": @[@3,@2,@1,@2,@1,@1,@0,@1,@2,@3],
                              @"preamp": @-2, @"bass": @2, @"treble": @2 },
            @"Electronic": @{ @"bands": @[@6,@5,@2,@0,@-2,@0,@1,@2,@4,@5],
                              @"preamp": @-3, @"bass": @4, @"treble": @3 },
            @"Podcast":    @{ @"bands": @[@-4,@-3,@-1,@1,@3,@4,@3,@2,@0,@-2],
                              @"preamp": @0, @"bass": @-3, @"treble": @1,
                              @"limiter": @YES },
        };
    });
    return presets;
}

+ (NSArray<NSString *> *)pt_builtinPresetOrder {
    return @[@"Flat", @"Bass Boost", @"Vocal", @"Rock", @"Jazz",
             @"Electronic", @"Podcast"];
}

- (NSDictionary *)pt_userPresets {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults]
                       dictionaryForKey:kPTUserPresetsKey];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

- (NSArray<NSString *> *)presetNames {
    NSMutableArray *names = [[PTEQEngine pt_builtinPresetOrder] mutableCopy];
    NSArray *user = [[self pt_userPresets].allKeys
                     sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    for (NSString *name in user)
        if (![names containsObject:name]) [names addObject:name];
    return [names copy];
}

- (void)applyPresetNamed:(NSString *)name {
    if (!name.length) return;
    NSDictionary *user = [self pt_userPresets][name];   // user preset shadows built-in
    NSDictionary *preset = user ?: [PTEQEngine pt_builtinPresets][name];
    if (!preset) {
        PTLog(@"preset not found: %@", name);
        [PTDiagnostics log:@"EQ: preset not found: %@", name];
        return;
    }
    @synchronized (self) {
        [self pt_applySettingsDictionaryLocked:preset full:(user != nil)];
        [self pt_recomputeParamsLocked];
    }
    [self persistSettings];
    PTLog(@"preset applied: %@", name);
    [PTDiagnostics log:@"EQ: preset applied: %@", name];
}

- (void)savePresetNamed:(NSString *)name {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:
                         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!trimmed.length) return;
    NSDictionary *settings;
    @synchronized (self) { settings = [self pt_settingsDictionaryLocked]; }
    NSMutableDictionary *user = [[self pt_userPresets] mutableCopy];
    user[trimmed] = settings;
    [[NSUserDefaults standardUserDefaults] setObject:user forKey:kPTUserPresetsKey];
    PTLog(@"preset saved: %@", trimmed);
    [PTDiagnostics log:@"EQ: preset saved: %@", trimmed];
}

// MARK: Attach / detach

- (void)attachToPlayerItem:(AVPlayerItem *)item {
    if (!item) return;
    if (!PT_FLAG_EQ) {
        PTLog(@"attach skipped: pt.eq kill switch off");
        [PTDiagnostics log:@"EQ: attach skipped: pt.eq kill switch off"];
        return;
    }
    // Already installed and the system hasn't reset our mix: nothing to do.
    // (Player VC re-calls this on readyToPlay; if AVFoundation dropped the
    // mix during load, item.audioMix != _installedMix and we reinstall.)
    if (_attachedItem == item && _installedMix && item.audioMix == _installedMix)
        return;
    [self detach];
    unsigned int gen = ++_attachGeneration;
    __weak PTEQEngine *weakSelf = self;
    __weak AVPlayerItem *weakItem = item;

    // HLS (separate audio rendition): the audio track does not exist until
    // the item has loaded its playlist — asset loadTracks returns empty
    // immediately after extraction (device diagnostics 2026-12-16). Retry
    // with backoff, checking item.tracks first (rendition tracks surface
    // there), then asset tracks, until ~20s have passed.
    __block void (^attempt)(NSInteger);
    attempt = ^(NSInteger n) {
        dispatch_async(dispatch_get_main_queue(), ^{
            PTEQEngine *self = weakSelf;
            AVPlayerItem *item = weakItem;
            if (!self || !item || gen != self->_attachGeneration) return;
            if (self->_installedMix && item.audioMix == self->_installedMix) return;

            NSMutableArray<AVAssetTrack *> *audioTracks = [NSMutableArray array];
            for (AVPlayerItemTrack *t in item.tracks)
                if ([t.assetTrack.mediaType isEqualToString:AVMediaTypeAudio])
                    [audioTracks addObject:t.assetTrack];
            NSString *source = @"item.tracks";
            if (!audioTracks.count) {
                source = @"asset";
                [audioTracks addObjectsFromArray:
                    [item.asset tracksWithMediaType:AVMediaTypeAudio]];
            }
            [PTDiagnostics log:@"EQ: attach attempt %ld status=%ld itemTracks=%lu audioTracks=%lu source=%@ itemError=%@",
             (long)n, (long)item.status, (unsigned long)item.tracks.count,
             (unsigned long)audioTracks.count, source,
             item.error.localizedDescription ?: @"-"];

            if (!audioTracks.count) {
                if (item.status == AVPlayerItemStatusFailed) {
                    [PTDiagnostics log:@"EQ: attach gave up: item failed error=%@",
                     item.error.localizedDescription ?: @"-"];
                    return;
                }
                static const NSTimeInterval delays[] =
                    {0.5, 0.5, 1.0, 1.0, 1.5, 2.0, 2.0, 3.0, 3.0, 4.0};
                if (n < (NSInteger)(sizeof(delays)/sizeof(delays[0]))) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                        (int64_t)(delays[n] * NSEC_PER_SEC)),
                        dispatch_get_main_queue(), ^{ attempt(n + 1); });
                } else {
                    [PTDiagnostics log:@"EQ: attach failed: no audio track after %ld attempts status=%ld itemTracks=%lu",
                     (long)(n + 1), (long)item.status,
                     (unsigned long)item.tracks.count];
                }
                return;
            }

            // Install a tap on every audio track (HLS may expose several
            // renditions; the audible one gets processed either way).
            NSMutableArray *all = [NSMutableArray array];
            NSMutableSet<NSNumber *> *covered = [NSMutableSet set];
            for (AVAssetTrack *track in audioTracks) {
                if ([covered containsObject:@(track.trackID)]) continue;
                [covered addObject:@(track.trackID)];
                __atomic_add_fetch(&self->_state->refCount, 1, __ATOMIC_RELAXED);
                MTAudioProcessingTapCallbacks callbacks = {
                    kMTAudioProcessingTapCallbacksVersion_0,
                    self->_state,
                    PTTapInit, PTTapFinalize, PTTapPrepare, PTTapUnprepare, PTTapProcess
                };
                MTAudioProcessingTapRef tap = NULL;
                OSStatus status = MTAudioProcessingTapCreate(
                    kCFAllocatorDefault, &callbacks,
                    kMTAudioProcessingTapCreationFlag_PostEffects, &tap);
                if (status != noErr || !tap) {
                    __atomic_sub_fetch(&self->_state->refCount, 1, __ATOMIC_ACQ_REL);
                    [PTDiagnostics log:@"EQ: attach failed: tap create OSStatus %d trackID %d",
                     (int)status, (int)track.trackID];
                    continue;
                }
                AVMutableAudioMixInputParameters *params =
                    [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:track];
                [params setAudioTapProcessor:tap];
                CFRelease(tap);   // input parameters retain the tap
                [all addObject:params];
                // Log the track format now; tap prepare logs the real ASBD.
                CMFormatDescriptionRef fmt = (__bridge CMFormatDescriptionRef)
                    track.formatDescriptions.firstObject;
                const AudioStreamBasicDescription *asbd = fmt
                    ? CMAudioFormatDescriptionGetStreamBasicDescription(fmt) : NULL;
                [PTDiagnostics log:@"EQ: tap installed trackID %d sr=%.0f ch=%u bits=%u (ASBD confirmed at prepare)",
                 (int)track.trackID, asbd ? asbd->mSampleRate : 0,
                 asbd ? (unsigned)asbd->mChannelsPerFrame : 0,
                 asbd ? (unsigned)asbd->mBitsPerChannel : 0];
            }
            if (!all.count) {
                [PTDiagnostics log:@"EQ: attach failed: no tap could be created"];
                return;
            }
            // Preserve any pre-existing mix parameters for other tracks.
            for (AVAudioMixInputParameters *existing in item.audioMix.inputParameters)
                if (![covered containsObject:@(existing.trackID)])
                    [all addObject:existing];
            AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
            mix.inputParameters = all;
            self->_previousMix = item.audioMix;
            item.audioMix = mix;
            self->_installedMix = mix;
            self->_attachedItem = item;
            PTLog(@"tap attached attempt %ld tracks %@", (long)n, covered);
            [PTDiagnostics log:@"EQ: attach succeeded attempt %ld trackIDs=%@",
             (long)n, covered];
        });
    };
    attempt(0);
}

- (void)detach {
    _attachGeneration++;   // cancel any in-flight async install
    AVPlayerItem *item = _attachedItem;
    if (item && _installedMix && item.audioMix == _installedMix)
        item.audioMix = _previousMix;
    _attachedItem = nil;
    _installedMix = nil;
    _previousMix = nil;
}

// MARK: Analyzer (call from main thread; reads the render thread's ring)

- (void)copySpectrum:(float *)out count:(NSInteger)count {
    if (!out || count <= 0) return;
    if (count > PT_MAX_SPECTRUM) count = PT_MAX_SPECTRUM;
    if (_smoothCount != count) {
        memset(_smooth, 0, sizeof(_smooth));
        _smoothCount = count;
    }
    unsigned int total = __atomic_load_n((unsigned int *)&_state->ringWrite, __ATOMIC_ACQUIRE);
    for (int i = 0; i < PT_FFT_N; i++) {
        long idx = (long)total - PT_FFT_N + i;
        _fftIn[i] = idx < 0 ? 0.f : _state->ring[(unsigned)idx & (PT_RING_SIZE - 1)];
    }
    if (!_fftSetup) { memset(out, 0, sizeof(float) * count); return; }
    vDSP_vmul(_fftIn, 1, _window, 1, _fftIn, 1, PT_FFT_N);
    DSPSplitComplex split = { _fftReal, _fftImag };
    vDSP_ctoz((const DSPComplex *)_fftIn, 2, &split, 1, PT_FFT_N / 2);
    vDSP_fft_zrip(_fftSetup, &split, 1, PT_FFT_LOG2, kFFTDirection_Forward);
    vDSP_zvmags(&split, 1, _fftMag2, 1, PT_FFT_N / 2);
    // Sine amplitude A gives |bin| ~= A * N/4 with the Hann window, so
    // amplitude = sqrt(mag2) / (N/4). Bins 0 (DC) and packed Nyquist ignored.
    double sr = _state->sampleRate > 0 ? _state->sampleRate : 48000.0;
    double fMin = 40.0, fMax = fmin(16000.0, sr * 0.48);
    for (NSInteger i = 0; i < count; i++) {
        double f0 = exp(log(fMin) + (log(fMax) - log(fMin)) * i / count);
        double f1 = exp(log(fMin) + (log(fMax) - log(fMin)) * (i + 1) / count);
        int k0 = (int)floor(f0 * PT_FFT_N / sr);
        int k1 = (int)ceil(f1 * PT_FFT_N / sr);
        if (k0 < 1) k0 = 1;
        if (k1 < k0) k1 = k0;
        if (k1 > PT_FFT_N / 2 - 1) k1 = PT_FFT_N / 2 - 1;
        float peak = 0.f;
        for (int k = k0; k <= k1; k++)
            if (_fftMag2[k] > peak) peak = _fftMag2[k];
        float amplitude = sqrtf(peak) / (PT_FFT_N / 4.f);
        float dB = 20.f * log10f(amplitude + 1e-9f);
        float norm = PTClampF((dB + 80.f) / 80.f, 0.f, 1.f);  // -80..0 dBFS
        float prev = _smooth[i];
        float coeff = norm > prev ? 0.6f : 0.15f;   // fast attack, slow decay
        _smooth[i] = prev + (norm - prev) * coeff;
        out[i] = _smooth[i];
    }
}

@end
