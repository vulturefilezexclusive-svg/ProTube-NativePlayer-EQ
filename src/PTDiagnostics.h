// PTDiagnostics.h — persistent rotating diagnostics log for ProTube NativePlayer+EQ.
// Pure ObjC, ARC, iOS 16.4+. No UI; internal only.
//
// Log lives in the app container: Documents/ProTubeEQ-diagnostics.log
// (rotates to ProTubeEQ-diagnostics.log.old at ~512 KB). Thread-safe.
// NEVER log signed stream URLs, tokens, or cookies through here — callers
// log host/path/videoID/playability/error codes only.
#import <Foundation/Foundation.h>

#ifndef PT_DIAGNOSTICS_H
#define PT_DIAGNOSTICS_H

#define PT_DYLIB_VERSION @"1.0.0"

@interface PTDiagnostics : NSObject

// Append a timestamped line to the rotating log (and mirror to NSLog so it
// also shows in Console.app). Safe to call from any thread/queue.
+ (void)log:(NSString *)format, ... NS_FORMAT_FUNCTION(1, 2);

// Install an NSUncaughtExceptionHandler that records the exception
// (name/reason/stack) to the log, then chains to the previously installed
// handler (if any). Idempotent; safe to call early (e.g. from a constructor).
// NOTE: covers ObjC exceptions only, not signals (SIGSEGV etc.) — signal
// handlers are deliberately not installed (async-signal-safety / crash
// reporter interference).
+ (void)installCrashHandler;

// Build a shareable .txt in the temp directory: header (date, iOS version,
// device model, dylib version, feature-flag states) followed by the rotated
// (.old) log then the current log, oldest first. Returns nil on failure.
+ (NSURL * _Nullable)exportFileURL;

@end

#endif
