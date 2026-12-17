// PTExtractor.m — Innertube player extraction for ProTube NativePlayer+EQ.
// Pure ObjC, ARC, iOS 16.4+.
//
// Route (verified 2026-12-16, see protube-inspect/extraction-test.md):
// unauthenticated POST /youtubei/v1/player with a VISIONOS client context
// returns streamingData.hlsManifestUrl directly — no signatureCipher, no
// n-parameter, no PO token, no JS deciphering. Fallback ladder:
//   1. VISIONOS (client id 101) HLS
//   2. IOS      (client id 5)   HLS  (PO-token enforcement has been
//      inconsistent; HLS fetched fine in testing, may 403 later in playback)
//   3. error carrying the best playability reason we saw
// Stream URLs are IP-bound and expire in ~6h: extract at play time, never
// cache/share them, and never log them (host only in diagnostics).
#import "PTCommon.h"
#import "PTDiagnostics.h"

static NSString *const kPTExtractorErrorDomain = @"ProTubeEQExtractor";
static const NSTimeInterval kPTRequestTimeout = 15.0;

typedef void (^PTPlayerResult)(NSURL * _Nullable hlsURL,
                               NSDictionary * _Nullable metadata,
                               NSString * _Nullable playability,
                               NSString * _Nullable reason,
                               NSError * _Nullable error);

// Client contexts copied EXACTLY from protube-inspect/innertube_probe.py
// (sourced from yt-dlp 2026.12.12). These strings rotate over time; if
// extraction starts failing, refresh them from a current yt-dlp release.
static NSDictionary *PTVisionOSClient(void) {
    return @{
        @"clientName": @"VISIONOS",
        @"clientVersion": @"1.02",
        @"deviceMake": @"Apple",
        @"deviceModel": @"RealityDevice17,1",
        @"userAgent": @"Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
        @"osName": @"visionOS",
        @"osVersion": @"26.5.23O471",
        @"hl": @"en",
        @"gl": @"US",
    };
}

static NSDictionary *PTIOSClient(void) {
    return @{
        @"clientName": @"IOS",
        @"clientVersion": @"21.26.4",
        @"deviceMake": @"Apple",
        @"deviceModel": @"iPhone16,2",
        @"userAgent": @"com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
        @"osName": @"iPhone",
        @"osVersion": @"18.3.2.22D82",
        @"hl": @"en",
        @"gl": @"US",
    };
}

// ---- Defensive JSON accessors (server shape is not a contract) ----
static NSDictionary *PTDict(id obj) {
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}
static NSArray *PTArray(id obj) {
    return [obj isKindOfClass:[NSArray class]] ? obj : nil;
}
static NSString *PTString(id obj) {
    return [obj isKindOfClass:[NSString class]] && [(NSString *)obj length] ? obj : nil;
}

static NSError *PTMakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:kPTExtractorErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Extraction failed"}];
}

static NSDictionary *PTMetadataFromPlayerResponse(NSDictionary *root) {
    NSDictionary *details = PTDict(root[@"videoDetails"]);
    if (!details) return nil;
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    NSString *title = PTString(details[@"title"]);
    if (title) meta[@"title"] = title;
    NSString *author = PTString(details[@"author"]);
    if (author) meta[@"author"] = author;
    id length = details[@"lengthSeconds"]; // string in practice, tolerate number
    if ([length isKindOfClass:[NSNumber class]]) {
        meta[@"lengthSeconds"] = length;
    } else if ([length isKindOfClass:[NSString class]]) {
        meta[@"lengthSeconds"] = @([(NSString *)length longLongValue]);
    }
    NSDictionary *thumb = PTDict(details[@"thumbnail"]);
    NSArray *thumbs = PTArray(thumb[@"thumbnails"]);
    NSString *thumbURL = PTString(PTDict(thumbs.lastObject)[@"url"]); // last = largest
    if (thumbURL) meta[@"thumbnailURL"] = thumbURL;
    return meta.count ? [meta copy] : nil;
}

// One Innertube /player call. Completion runs on NSURLSession's queue;
// callers are responsible for hopping to main before touching UI.
static void PTRequestPlayer(NSString *videoID, NSString *clientLabel,
                            NSInteger clientID, NSDictionary *client,
                            PTPlayerResult completion) {
    NSURL *endpoint = [NSURL URLWithString:
        @"https://www.youtube.com/youtubei/v1/player?prettyPrint=false"];
    NSDictionary *body = @{
        @"context": @{@"client": client},
        @"videoId": videoID,
        @"playbackContext": @{@"contentPlaybackContext":
                                  @{@"html5Preference": @"HTML5_PREF_WANTS"}},
        @"racyCheckOk": @YES,
        @"contentCheckOk": @YES,
    };
    NSError *jsonError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonError];
    if (!bodyData) {
        completion(nil, nil, nil, nil,
                   PTMakeError(1, [NSString stringWithFormat:@"Request encode failed: %@", jsonError]));
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:endpoint];
    request.HTTPMethod = @"POST";
    request.HTTPBody = bodyData;
    request.timeoutInterval = kPTRequestTimeout;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:client[@"userAgent"] forHTTPHeaderField:@"User-Agent"];
    [request setValue:[NSString stringWithFormat:@"%ld", (long)clientID]
        forHTTPHeaderField:@"X-YouTube-Client-Name"];
    [request setValue:client[@"clientVersion"] forHTTPHeaderField:@"X-YouTube-Client-Version"];
    [request setValue:@"https://www.youtube.com" forHTTPHeaderField:@"Origin"];

    NSURLSessionDataTask *task =
    [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            [PTDiagnostics log:@"extract %@ network error code=%ld %@",
             clientLabel, (long)error.code, error.localizedDescription];
            completion(nil, nil, nil, nil, error);
            return;
        }
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        if (status != 200 || !data.length) {
            [PTDiagnostics log:@"extract %@ HTTP %ld bytes=%lu",
             clientLabel, (long)status, (unsigned long)data.length];
            completion(nil, nil, nil, nil,
                       PTMakeError(2, [NSString stringWithFormat:
                           @"%@ player request failed (HTTP %ld)", clientLabel, (long)status]));
            return;
        }
        NSError *parseError = nil;
        NSDictionary *root = PTDict([NSJSONSerialization JSONObjectWithData:data
                                                                    options:0
                                                                      error:&parseError]);
        if (!root) {
            [PTDiagnostics log:@"extract %@ JSON parse error %@", clientLabel, parseError];
            completion(nil, nil, nil, nil,
                       PTMakeError(3, @"Player response was not valid JSON"));
            return;
        }
        NSDictionary *playability = PTDict(root[@"playabilityStatus"]);
        NSString *playStatus = PTString(playability[@"status"]);
        NSString *reason = PTString(playability[@"reason"]);
        if (!reason) { // some failures only populate messages[]
            reason = PTString(PTArray(playability[@"messages"]).firstObject);
        }
        NSDictionary *streaming = PTDict(root[@"streamingData"]);
        NSString *hls = PTString(streaming[@"hlsManifestUrl"]);
        NSDictionary *metadata = PTMetadataFromPlayerResponse(root);
        // Log playability + manifest HOST only — never the signed URL.
        [PTDiagnostics log:@"extract %@ playability=%@ hlsHost=%@ reason=%@",
         clientLabel, playStatus ?: @"(none)",
         hls ? ([NSURL URLWithString:hls].host ?: @"(unparseable)") : @"(none)",
         reason ?: @"-"];
        NSURL *hlsURL = hls ? [NSURL URLWithString:hls] : nil;
        completion(hlsURL, metadata, playStatus, reason, nil);
    }];
    [task resume];
}

// ---- Master-playlist VP9/AV1 stripping (PT_FLAG_STRIP_VP9) ----
// Variants above 1080p are VP9; AVFoundation VP9-in-HLS support is
// device/OS-dependent, so drop vp09/vp9/av01 variants and cap at avc1 1080p.
//
// ASSUMPTION (verified against the 2026-12-16 probe manifest): variant and
// rendition URIs in YouTube's master playlist are ABSOLUTE googlevideo.com
// URLs, so a filtered copy served from a local file still resolves. If a URI
// is ever relative, we resolve it against the manifest URL before writing —
// a local .m3u8 cannot resolve relatives against the original host itself.

// Value of ATTR="..." (or ATTR=token) in a playlist tag line, or nil.
static NSString *PTPlaylistAttribute(NSString *line, NSString *attr) {
    NSString *needle = [attr stringByAppendingString:@"="];
    NSRange r = [line rangeOfString:needle];
    if (r.location == NSNotFound) return nil;
    NSString *rest = [line substringFromIndex:NSMaxRange(r)];
    if ([rest hasPrefix:@"\""]) {
        NSRange end = [rest rangeOfString:@"\"" options:0
                                    range:NSMakeRange(1, rest.length - 1)];
        if (end.location == NSNotFound) return nil;
        return [rest substringWithRange:NSMakeRange(1, end.location - 1)];
    }
    NSRange comma = [rest rangeOfString:@","];
    return comma.location == NSNotFound ? rest : [rest substringToIndex:comma.location];
}

static BOOL PTCodecsAreUnsupported(NSString *line) {
    NSString *codecs = [PTPlaylistAttribute(line, @"CODECS") lowercaseString];
    if (!codecs) return NO; // no CODECS declared: keep the variant
    return [codecs containsString:@"vp09"] || [codecs containsString:@"vp9"] ||
           [codecs containsString:@"av01"];
}

// Rewrite a relative URI="..." attribute to absolute against base; absolute
// URIs (the expected googlevideo case) pass through untouched.
static NSString *PTAbsolutizeURIAttribute(NSString *line, NSURL *base) {
    NSString *uri = PTPlaylistAttribute(line, @"URI");
    if (!uri.length || [uri hasPrefix:@"http://"] || [uri hasPrefix:@"https://"]) return line;
    NSURL *resolved = [NSURL URLWithString:uri relativeToURL:base];
    if (!resolved) return line;
    NSString *quoted = [NSString stringWithFormat:@"URI=\"%@\"", uri];
    NSString *replacement = [NSString stringWithFormat:@"URI=\"%@\"", resolved.absoluteString];
    return [line stringByReplacingOccurrencesOfString:quoted withString:replacement];
}

// Returns filtered playlist text, or nil if filtering is not viable
// (nothing dropped, or everything would be dropped) — caller then keeps
// the original manifest URL.
static NSString *PTFilteredPlaylist(NSString *text, NSURL *manifestURL,
                                    NSInteger *outKept, NSInteger *outDropped) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSMutableArray<NSString *> *kept = [NSMutableArray arrayWithCapacity:lines.count];
    NSInteger keptVariants = 0, droppedVariants = 0;
    BOOL skipNextURILine = NO;
    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (skipNextURILine) {
            if (!line.length) continue;              // blank padding: keep skipping
            if (![line hasPrefix:@"#"]) {            // the dropped variant's URI
                skipNextURILine = NO;
                continue;
            }
            skipNextURILine = NO; // tag instead of URI (malformed): fall through
        }
        if ([line hasPrefix:@"#EXT-X-STREAM-INF"]) {
            if (PTCodecsAreUnsupported(line)) {
                droppedVariants++;
                skipNextURILine = YES; // also drop the URI line that follows
                continue;
            }
            keptVariants++;
            [kept addObject:line];
        } else if ([line hasPrefix:@"#EXT-X-I-FRAME-STREAM-INF"]) {
            if (PTCodecsAreUnsupported(line)) { droppedVariants++; continue; }
            [kept addObject:PTAbsolutizeURIAttribute(line, manifestURL)];
        } else if ([line hasPrefix:@"#EXT-X-MEDIA"]) {
            // Audio/subtitle renditions: always keep, absolutize URI if needed.
            [kept addObject:PTAbsolutizeURIAttribute(line, manifestURL)];
        } else if (line.length && ![line hasPrefix:@"#"]) {
            // Variant URI line. Expected absolute; resolve if relative.
            if ([line hasPrefix:@"http://"] || [line hasPrefix:@"https://"]) {
                [kept addObject:line];
            } else {
                NSURL *resolved = [NSURL URLWithString:line relativeToURL:manifestURL];
                [kept addObject:resolved ? resolved.absoluteString : line];
            }
        } else {
            [kept addObject:line];
        }
    }
    if (outKept) *outKept = keptVariants;
    if (outDropped) *outDropped = droppedVariants;
    if (droppedVariants == 0 || keptVariants == 0) return nil;
    return [kept componentsJoinedByString:@"\n"];
}

// Fetch + filter the master playlist; on ANY failure, hand back the original
// manifest URL (a VP9-capable device still plays, nothing is worse than the
// unfiltered path). Completion on NSURLSession's queue.
static void PTMaybeStripVP9(NSURL *manifestURL, NSString *videoID, NSString *userAgent,
                            void (^completion)(NSURL *url)) {
    if (!PT_FLAG_STRIP_VP9) { completion(manifestURL); return; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:manifestURL];
    request.timeoutInterval = kPTRequestTimeout;
    if (userAgent) [request setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task =
    [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [(NSHTTPURLResponse *)response statusCode];
        NSString *text = (!error && status == 200 && data.length)
            ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        if (!text) {
            [PTDiagnostics log:@"stripVP9 manifest fetch failed status=%ld error=%@; using original",
             (long)status, error.localizedDescription ?: @"-"];
            completion(manifestURL);
            return;
        }
        NSInteger kept = 0, dropped = 0;
        NSString *filtered = PTFilteredPlaylist(text, manifestURL, &kept, &dropped);
        if (!filtered) {
            [PTDiagnostics log:@"stripVP9 no filtering applied kept=%ld dropped=%ld; using original",
             (long)kept, (long)dropped];
            completion(manifestURL);
            return;
        }
        NSString *name = [NSString stringWithFormat:@"protube-%@-%@.m3u8",
                          videoID, [[NSUUID UUID] UUIDString]];
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
        NSError *writeError = nil;
        if (![filtered writeToFile:path atomically:YES
                          encoding:NSUTF8StringEncoding error:&writeError]) {
            [PTDiagnostics log:@"stripVP9 write failed %@; using original", writeError];
            completion(manifestURL);
            return;
        }
        [PTDiagnostics log:@"stripVP9 filtered kept=%ld dropped=%ld -> local playlist",
         (long)kept, (long)dropped];
        completion([NSURL fileURLWithPath:path]);
    }];
    [task resume];
}

@implementation PTExtractor

+ (void)fetchHLSForVideoID:(NSString *)videoID
                completion:(void (^)(NSURL * _Nullable, NSDictionary * _Nullable,
                                     NSError * _Nullable))completion {
    if (!completion) return;
    // Single funnel: guarantee main-queue delivery exactly once per path.
    void (^finish)(NSURL *, NSDictionary *, NSError *) =
    ^(NSURL *url, NSDictionary *meta, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(url, meta, error); });
    };
    if (!videoID.length) {
        finish(nil, nil, PTMakeError(4, @"Empty video ID"));
        return;
    }
    [PTDiagnostics log:@"extract start videoID=%@ stripVP9=%d", videoID, PT_FLAG_STRIP_VP9];

    // Success path shared by both clients: strip VP9 (or not), then finish.
    void (^succeed)(NSURL *, NSDictionary *, NSString *, NSString *) =
    ^(NSURL *hlsURL, NSDictionary *meta, NSString *clientLabel, NSString *userAgent) {
        PTMaybeStripVP9(hlsURL, videoID, userAgent, ^(NSURL *finalURL) {
            [PTDiagnostics log:@"extract success videoID=%@ client=%@ localPlaylist=%d",
             videoID, clientLabel, finalURL.isFileURL];
            finish(finalURL, meta, nil);
        });
    };

    // Ladder: VISIONOS -> IOS. A client that answers playability=OK but
    // returns no HLS manifest is retried once automatically (observed on
    // device 2026-12-16: IOS OK/no-HLS, manual retry succeeded) before
    // moving down the ladder / failing.
    NSArray<NSDictionary *> *clients = @[
        @{@"label": @"VISIONOS", @"id": @101, @"ctx": PTVisionOSClient()},
        @{@"label": @"IOS",      @"id": @5,   @"ctx": PTIOSClient()},
    ];
    __block NSString *fallbackReason = nil;
    __block NSDictionary *fallbackMeta = nil;
    __block NSString *fallbackPlayability = nil;
    __block void (^tryClient)(NSUInteger, BOOL);
    tryClient = ^(NSUInteger idx, BOOL isRetry) {
        if (idx >= clients.count) {
            NSString *message = fallbackReason
                ? [NSString stringWithFormat:@"Video unavailable: %@", fallbackReason]
                : [NSString stringWithFormat:
                      @"No playable stream (last playability %@)",
                      fallbackPlayability ?: @"error"];
            [PTDiagnostics log:@"extract failed videoID=%@ lastPlayability=%@ reason=%@",
             videoID, fallbackPlayability ?: @"(none)", fallbackReason ?: @"-"];
            finish(nil, fallbackMeta, PTMakeError(5, message));
            return;
        }
        NSDictionary *client = clients[idx];
        NSString *label = client[@"label"];
        PTRequestPlayer(videoID, label, [client[@"id"] integerValue], client[@"ctx"],
        ^(NSURL *hlsURL, NSDictionary *meta, NSString *playability,
          NSString *reason, NSError *error) {
            if (hlsURL && [playability isEqualToString:@"OK"]) {
                succeed(hlsURL, meta ?: fallbackMeta, label,
                        client[@"ctx"][@"userAgent"]);
                return;
            }
            if (!fallbackReason && reason) fallbackReason = reason;
            if (!fallbackMeta && meta) fallbackMeta = meta;
            fallbackPlayability = playability;
            BOOL okNoHLS = [playability isEqualToString:@"OK"] && !hlsURL;
            if (okNoHLS && !isRetry) {
                [PTDiagnostics log:@"extract %@ OK but no HLS; auto-retrying once", label];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.6 * NSEC_PER_SEC)),
                    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                    ^{ tryClient(idx, YES); });
                return;
            }
            [PTDiagnostics log:@"extract %@ unusable (playability=%@ hls=%d retry=%d error=%@)%@",
             label, playability ?: @"(none)", hlsURL != nil, isRetry,
             error.localizedDescription ?: @"-",
             idx + 1 < clients.count ? @"; trying next client" : @""];
            tryClient(idx + 1, NO);
        });
    };
    tryClient(0, NO);

}

@end
