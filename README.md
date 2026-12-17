# ProTubeEQ — native player + EQ dylib for ProTube

A pure Objective-C + C dynamic library (`ProTubeEQ.dylib`, arm64, iOS 16.4+,
ARC, no Swift, no substrate) that is injected into a ProTube IPA you supply.
It intercepts watch URLs and plays them in a native player instead of the
in-app web player, with a Poweramp-style EQ/DSP chain on top.

No IPA is committed to this repository, and none should be. You bring your
own base IPA, build the dylib, inject it locally, and re-sign the result
with your sideloading tool.

## Features

- **Native player** — watch-URL interception opens a native
  `AVPlayer`-based player that mirrors the stock player area, with a JS
  route-observer fallback for in-page (SPA) navigation.
- **10-band EQ** — 31 Hz – 16 kHz bands (±12 dB), preamp, bass/treble
  shelves, limiter (threshold −24…0 dB), stereo width, reverb mix, a
  real-time spectrum analyzer, and named presets persisted in
  `UserDefaults`. Audio is processed through an `MTAudioProcessingTap`.
- **EQ panel** — bottom-sheet UI for the EQ/DSP controls and presets.
- **Picture-in-Picture** playback.
- **Captions** in the native player.
- **Background audio** with lock-screen / Now Playing controls.
- **Quality cap** — HLS is capped at avc1 (H.264) 1080p by stripping VP9
  variants, which the native player cannot decode.
- **Export Diagnostics** — available from the player settings and from the
  EQ sheet. Use it to export a diagnostics bundle when reporting a problem
  (playback failures, EQ glitches, interception misses) instead of
  describing the state from memory.

## Building the dylib

The dylib is built on GitHub Actions (`.github/workflows/build.yml`,
`macos-26` runner) on every push and on manual `workflow_dispatch`:

1. Compile-check each `src/*.m` with `-Wall` (warnings are shown, not
   treated as errors).
2. Link all `src/*.m` into `ProTubeEQ.dylib`:
   `xcrun clang -arch arm64 -miphoneos-version-min=16.4 -dynamiclib
   -fobjc-arc -O2 -install_name @executable_path/Frameworks/ProTubeEQ.dylib`,
   linking Foundation, UIKit, WebKit, AVFoundation, MediaToolbox,
   AudioToolbox, Accelerate, CoreMedia, and MediaPlayer.
3. Ad-hoc codesign the dylib and upload it as the `ProTubeEQ.dylib`
   workflow artifact.

Download the artifact from the workflow run. A local build needs Xcode with
the iPhoneOS SDK and the same flags (plus
`-isysroot $(xcrun --sdk iphoneos --show-sdk-path)`).

## Injecting into an IPA

`tools/inject_ipa.py` is stdlib-only Python 3:

```sh
python3 tools/inject_ipa.py <base.ipa> <ProTubeEQ.dylib> <output.ipa> [--weak]
```

It locates `Payload/*.app`, copies the dylib to
`Frameworks/ProTubeEQ.dylib` inside the bundle, and appends an
`LC_LOAD_DYLIB` command for
`@executable_path/Frameworks/ProTubeEQ.dylib` to the main executable's
Mach-O header (into the zero padding after the existing load commands; it
fails loudly if that padding is too small or not zero). Re-running it on an
already-injected IPA does not stack duplicate load commands. The base IPA
is never modified. After writing, it re-parses the output, lists the load
commands, and prints a summary with the output SHA-256.

`--weak` appends `LC_LOAD_WEAK_DYLIB` instead, so the app still launches
(without these features) if the dylib fails to load.

## Sideloading

The injected IPA is **unsigned** — injection invalidates the original
signature, and the injector does not sign anything. Install it through
iLoader (or your usual sideloading tool) and let it re-sign the app,
including the embedded dylib, with your certificate/profile. Keep the
original base IPA around so you can re-inject from a clean copy after app
or dylib updates.

## Internal feature flags

There is no kill-switch UI. Internally, each feature checks a
`UserDefaults` flag (all default **on**), which is useful for bisecting a
problem during development:

| Key | Feature |
| --- | --- |
| `pt.intercept` | Watch-URL interception into the native player |
| `pt.spaObserver` | JS route-observer fallback for SPA navigation |
| `pt.eq` | EQ tap and panel |
| `pt.pip` | Picture-in-Picture |
| `pt.captions` | Captions |
| `pt.background` | Background audio + lock-screen controls |
| `pt.stripVP9` | Cap HLS at avc1 1080p (strip VP9) |

For user-facing problem reports, use **Export Diagnostics** (player
settings or EQ sheet) rather than toggling flags.

## Risks and limitations

- **Re-signing required.** The output IPA will not install until a
  sideloading tool re-signs it; free-account signing limits (app count,
  7-day expiry) apply as usual.
- **Header padding.** Injection needs enough zero padding after the main
  executable's load commands. If a future ProTube build doesn't have it,
  the injector refuses rather than corrupting the binary.
- **App updates can break it.** Interception and stream extraction depend
  on the host app's current behavior and on the upstream service; either
  can change without notice. Re-inject into the new version and check
  Export Diagnostics output if playback stops working.
- **iOS 16.4+ and arm64 only.** The dylib will not load on older systems
  or non-arm64 builds; with a strong load command that means the app
  won't launch (use `--weak` if you'd rather it degrade silently).
- **Stability.** Injected code runs inside the host app; a bug here can
  crash the app. Keep a clean copy of the base IPA to fall back to.
- **Terms of service.** Modifying an app and sideloading it may violate
  the app's or the streaming service's terms, and could put your account
  at risk. That decision, and the IPA you inject into, are yours.
