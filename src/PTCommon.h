// PTCommon.h — shared contract for ProTube NativePlayer+EQ dylib.
// Pure ObjC+C, ARC, iOS 16.4+. No Swift, no substrate.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

#ifndef PT_COMMON_H
#define PT_COMMON_H

// ---- Logging (visible in Console.app / crash logs) ----
#define PTLog(fmt, ...) NSLog(@"[ProTubeEQ] " fmt, ##__VA_ARGS__)

// ---- Kill switches (UserDefaults, default ON unless noted) ----
// Flip via defaults write / in-app settings; each feature checks its own flag.
static inline BOOL PTFlag(NSString *key, BOOL def) {
    id v = [[NSUserDefaults standardUserDefaults] objectForKey:key];
    return v ? [v boolValue] : def;
}
#define PT_FLAG_INTERCEPT   PTFlag(@"pt.intercept", YES)    // watch-URL intercept
#define PT_FLAG_SPA         PTFlag(@"pt.spaObserver", YES)  // JS route observer fallback
#define PT_FLAG_EQ          PTFlag(@"pt.eq", YES)           // EQ tap + panel
#define PT_FLAG_PIP         PTFlag(@"pt.pip", YES)
#define PT_FLAG_CAPTIONS    PTFlag(@"pt.captions", YES)
#define PT_FLAG_BACKGROUND  PTFlag(@"pt.background", YES)   // bg audio + lock screen
#define PT_FLAG_STRIP_VP9   PTFlag(@"pt.stripVP9", NO)      // OFF: local rewritten playlist never loaded on device (v1.0.1); remote manifest + peak-bitrate cap instead

// ---- Extractor ----
@interface PTExtractor : NSObject
// metadata keys: title, author, lengthSeconds (NSNumber), thumbnailURL (NSString)
+ (void)fetchHLSForVideoID:(NSString *)videoID
                completion:(void (^)(NSURL * _Nullable hlsURL,
                                     NSDictionary * _Nullable metadata,
                                     NSError * _Nullable error))completion;
@end

// ---- EQ engine (DSP; real-time safe process callback) ----
#define PT_EQ_BANDS 10
@interface PTEQEngine : NSObject
+ (instancetype)shared;
@property (nonatomic) BOOL enabled;
@property (nonatomic) float preampDB;                 // -12..+12
@property (nonatomic) float bassDB;                   // low shelf -12..+12
@property (nonatomic) float trebleDB;                 // high shelf -12..+12
@property (nonatomic) BOOL limiterEnabled;
@property (nonatomic) float limiterThresholdDB;       // -24..0, default -1
@property (nonatomic) float stereoWidth;              // 0..2, default 1
@property (nonatomic) float reverbMix;                // 0..1, default 0
- (void)setBandGain:(float)dB atIndex:(NSInteger)i;   // 31,62,125,250,500,1k,2k,4k,8k,16k Hz
- (float)bandGainAtIndex:(NSInteger)i;
- (void)attachToPlayerItem:(AVPlayerItem *)item;      // installs MTAudioProcessingTap
- (void)detach;
// Analyzer: fills out[0..count-1] with 0..1 magnitudes (log-spaced), thread-safe snapshot.
- (void)copySpectrum:(float *)out count:(NSInteger)count;
// Presets persisted in UserDefaults.
- (NSArray<NSString *> *)presetNames;
- (void)applyPresetNamed:(NSString *)name;
- (void)savePresetNamed:(NSString *)name;
- (void)loadPersistedSettings;
- (void)persistSettings;
@end

// ---- EQ panel (bottom sheet) ----
@interface PTEQPanel : NSObject
+ (void)presentOverViewController:(UIViewController *)vc;
@end

// ---- Native player ----
@interface PTPlayerViewController : UIViewController
- (instancetype)initWithVideoID:(NSString *)videoID;
@end

#endif
