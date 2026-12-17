// PTDiagnostics.m — see PTDiagnostics.h. Pure ObjC, ARC, iOS 16.4+.
#import "PTDiagnostics.h"
#import "PTCommon.h"
#import <UIKit/UIKit.h>
#import <sys/utsname.h>
#import <stdarg.h>
#import <signal.h>
#import <fcntl.h>
#import <unistd.h>
#import <string.h>

static const unsigned long long kPTLogMaxBytes = 512 * 1024; // ~512 KB, then rotate to .old

static NSLock *PTDiagLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    return lock;
}

static NSDateFormatter *PTDiagFormatter(void) {
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS Z";
    });
    return fmt;
}

// Documents/ProTubeEQ-diagnostics.log inside the host app's container.
// (No bundle ID is hardcoded anywhere; NSSearchPath resolves per-app.)
static NSString *PTDiagLogPath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                             NSUserDomainMask, YES).firstObject;
        path = [docs stringByAppendingPathComponent:@"ProTubeEQ-diagnostics.log"];
    });
    return path;
}

static NSString *PTDiagOldLogPath(void) {
    return [PTDiagLogPath() stringByAppendingString:@".old"];
}

// Caller must hold PTDiagLock. Rotates current -> .old when over the cap.
static void PTDiagRotateIfNeededLocked(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = PTDiagLogPath();
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
    if (size < kPTLogMaxBytes) return;
    NSString *oldPath = PTDiagOldLogPath();
    [fm removeItemAtPath:oldPath error:nil];
    [fm moveItemAtPath:path toPath:oldPath error:nil];
}

// Caller must hold PTDiagLock. Synchronous append; used by both +log: and
// the crash handler (which must not depend on queues still running).
static void PTDiagAppendLocked(NSString *message) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = PTDiagLogPath();
    NSString *dir = [path stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    PTDiagRotateIfNeededLocked();
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                          [PTDiagFormatter() stringFromDate:[NSDate date]], message];
        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        [fh synchronizeFile]; // survive an immediate crash
    } @catch (NSException *e) {
        // Logging must never take the app down; drop the line.
    }
    [fh closeFile];
}

static NSUncaughtExceptionHandler *PTPreviousExceptionHandler = NULL;

static void PTUncaughtExceptionHandler(NSException *exception) {
    // Best-effort synchronous record, then chain. If the lock happens to be
    // held by the crashing thread we would deadlock — use tryLock and skip
    // the file write in that case rather than hang the crash path.
    NSLock *lock = PTDiagLock();
    if ([lock tryLock]) {
        NSString *msg = [NSString stringWithFormat:
            @"CRASH uncaught exception name=%@ reason=%@ stack=%@",
            exception.name ?: @"(nil)",
            exception.reason ?: @"(nil)",
            [exception.callStackSymbols componentsJoinedByString:@" | "] ?: @""];
        PTDiagAppendLocked(msg);
        [lock unlock];
    }
    if (PTPreviousExceptionHandler) {
        PTPreviousExceptionHandler(exception);
    }
}

@implementation PTDiagnostics

+ (void)log:(NSString *)format, ... {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    // Mirror to NSLog (same prefix as PTLog) for Console.app visibility.
    NSLog(@"[ProTubeEQ] %@", message);
    NSLock *lock = PTDiagLock();
    [lock lock];
    PTDiagAppendLocked(message);
    [lock unlock];
}

// Fatal-signal record: precomputed path + async-signal-safe write only,
// then restore default disposition and re-raise so the crash proceeds.
static char PTDiagCrashPath[1024];
static void PTSignalHandler(int sig) {
    int fd = open(PTDiagCrashPath, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd >= 0) {
        char buf[128];
        int len = snprintf(buf, sizeof(buf),
                           "CRASH signal %d (see device crash log)\n", sig);
        if (len > 0) (void)write(fd, buf, (size_t)len);
        fsync(fd);
        close(fd);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

+ (void)installCrashHandler {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        PTPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(&PTUncaughtExceptionHandler);
        const char *path = PTDiagLogPath().fileSystemRepresentation;
        if (path) {
            strlcpy(PTDiagCrashPath, path, sizeof(PTDiagCrashPath));
            struct sigaction sa;
            memset(&sa, 0, sizeof(sa));
            sa.sa_handler = PTSignalHandler;
            sigemptyset(&sa.sa_mask);
            sigaction(SIGSEGV, &sa, NULL);
            sigaction(SIGABRT, &sa, NULL);
            sigaction(SIGBUS, &sa, NULL);
            sigaction(SIGILL, &sa, NULL);
        }
    });
}

+ (NSURL *)exportFileURL {
    struct utsname u;
    uname(&u);
    NSString *machine = [NSString stringWithUTF8String:u.machine] ?: @"unknown";
    UIDevice *device = [UIDevice currentDevice];

    NSMutableString *out = [NSMutableString string];
    [out appendString:@"ProTubeEQ diagnostics export\n"];
    [out appendFormat:@"exported: %@\n", [PTDiagFormatter() stringFromDate:[NSDate date]]];
    [out appendFormat:@"dylib version: %@\n", PT_DYLIB_VERSION];
    [out appendFormat:@"iOS version: %@\n", device.systemVersion ?: @"unknown"];
    [out appendFormat:@"device: %@ (%@)\n", machine, device.model ?: @"unknown"];
    [out appendFormat:@"flags: intercept=%d spaObserver=%d eq=%d pip=%d captions=%d background=%d stripVP9=%d\n",
        PT_FLAG_INTERCEPT, PT_FLAG_SPA, PT_FLAG_EQ, PT_FLAG_PIP,
        PT_FLAG_CAPTIONS, PT_FLAG_BACKGROUND, PT_FLAG_STRIP_VP9];
    [out appendString:@"---- log (oldest first) ----\n"];

    NSLock *lock = PTDiagLock();
    [lock lock];
    // Rotated file first, then current, so the export reads chronologically.
    for (NSString *path in @[PTDiagOldLogPath(), PTDiagLogPath()]) {
        NSString *contents = [NSString stringWithContentsOfFile:path
                                                       encoding:NSUTF8StringEncoding
                                                          error:nil];
        if (contents.length) [out appendString:contents];
    }
    [lock unlock];

    NSString *name = [NSString stringWithFormat:@"ProTubeEQ-diagnostics-%@.txt",
                      [[NSUUID UUID] UUIDString]];
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    NSError *error = nil;
    if (![out writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
        NSLog(@"[ProTubeEQ] diagnostics export failed: %@", error);
        return nil;
    }
    return [NSURL fileURLWithPath:tmpPath];
}

@end
