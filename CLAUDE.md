# ymusic

Personal Yandex Music client: a Rust core (port of MarshalX/yandex-music-api, exposed through
UniFFI) with a SwiftUI iPhone app (iOS 26, Liquid Glass) and a native Mac app on the same core.
UI language is Russian; code comments are English.

## Layout

- `core/` — Rust. `src/ffi.rs` is the facade the apps call (`YmClient`); `src/client/*`, `src/models/*`
  mirror the Python library. `examples/` are dev tools that hit the real API (need `YM_TOKEN`):
  `devauth` (device-flow login → token file), `ffi_smoke` (every FFI call the apps use),
  `probe` (what streams the API hands out), `dbg_*`.
- `ios/` — XcodeGen project (`project.yml`). `YaMusic/Core` is shared with the Mac app and must
  stay cross-platform (`#if os(iOS)` / `canImport(UIKit)`); `YaMusic/UI` is iPhone-only except
  `UI/Components/{WaveBackground,WaveRenderer,WaveDynamics,CoverImage,CoverPalette,Theme}.swift` and `Resources/Shaders`.
- `mac/` — XcodeGen project for the Mac app (`YaMusicMac/` = Mac-only UI; sources of `ios/YaMusic/Core` by path).
- `scripts/` — build / deploy / measure helpers.

## Build and run

- Core → XCFramework (iOS device, iOS sim, macOS arm64) + regenerated Swift bindings:
  `core/build-xcframework.sh`. Run it after any change to `ffi.rs`.
- Signing team is not in the repo: put `YM_TEAM_ID=<Apple team id>` into `local.env` at the root
  (git-ignored); the scripts pass it to xcodebuild. It must match the app already on the phone.
- iPhone: `scripts/deploy-ios.sh [--launch] [-- <launch args>]` (signed Debug build → connected iPhone).
- Compile check without a device:
  `xcodebuild -project ios/YaMusic.xcodeproj -scheme YaMusic -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`
- Mac: `scripts/build-mac.sh [--run] [-- <launch args>]` (Debug); `scripts/install-mac.sh [--open]`
  builds Release and installs into /Applications. Apple silicon only (the core has no x86_64 slice).
- Icons: `swift scripts/make-icon.swift` regenerates both asset catalogs.
- Never boot the iOS Simulator (owner's rule): verify on the device or by compiling.

## Architecture (the parts that are easy to get wrong)

- **Actor isolation.** App targets default to `MainActor`. The UniFFI output lives in its own
  `YmBindings` module (nonisolated) so FFI calls stay off the main thread. Models are `nonisolated`.
- **Audio** (`Core/Player.swift`, `Core/Storage/*`). One `AVPlayer`. Every byte comes from
  `TrackStore`: a cache-through loader (`AVAssetResourceLoaderDelegate`, scheme `ymstream`) that
  streams into a sparse file, resumes with `Range`, re-resolves expired signed URLs and retries
  forever on network errors; finished files replay with no network; explicit downloads are the same
  files pinned in Application Support. Failing a loader request does not fail the `AVPlayerItem`,
  hence `TrackStore.onStreamFailure` and the player's stall watchdog.
- **Quality** (`Core/Network/QualityController.swift`). `lq` 64 kbit/s HE-AAC, `nq` 192, `hq` 256 AAC,
  `lossless` FLAC ~940 — all fast-start MP4 (measured). The controller lowers the *requested*
  quality on stalls / low measured throughput and raises it again when the link measures healthy
  twice; each new track simply asks for `quality.effective`.
- **Animation.** Keep per-frame work out of SwiftUI. `WaveRenderer.swift` drives a
  `CAMetalLayer` at up to one pixel per point, capped at 512 pixels wide on iPhone
  and 1600 on Mac. Visibility and motion settings gate the display link and FFT.
  `SpectrumAnalyzer` timestamps the bands, onsets and sustained notes in `SpectrumSource`.
  `WaveDynamics.swift` integrates velocities into forward travel. Keep the pigment
  behind the edge during acceleration and let it catch up when the hit fades.
  Change velocity on a beat instead of scaling a displacement by the decaying
  hit envelope, which would pull the shape back. Keep the Swift and Metal layouts
  of `WaveUniforms` in sync. Avoid `TimelineView`, timers and repeating animations
  in SwiftUI views. The player publishes elapsed time twice a second in the foreground.
- **Verification.** Run `scripts/test.sh` for the whole suite, including Rust, or
  `scripts/test-wave.sh` for player regressions and motion at
  15, 30, 60 and 120 fps. Run `scripts/tests/app-model.sh` for queued reports and
  account switching. Both use temporary local fixtures.
- **My Wave tuning** (`WaveTuning` in `Core/Models.swift`): activity / character / mood / language
  travel inside the station id as extra seeds (`user:onyourwave,settingMoodEnergy:calm`); the core
  splits on commas when it opens the rotor session.
- **Offline data** (`Core/Library.swift`): library responses are cached on disk; views show
  `cached(key)` first and then `load(key)`.

## Measuring (DEBUG builds)

Launch arguments (see `AppModel.init`): `-perfProbe YES` prints `PERF cpu=…% thermal=… playing=… q=… want=…`
every 2 s; `-ymPlay wave|liked|downloads`, `-ymOffline YES|NO`, `-ymQuality lq|nq|hq|lossless`,
`-ymThrottleKbps N [-ymThrottleSeconds S]` (weak-link simulator for audio fetches), `-ymSkipEvery S`,
`-ymToken <token>` (sign in without the OAuth sheet). `-ymOffline` / `-ymQuality` persist: reset them.

- `scripts/wave-stand.sh dump|clip <audio file> …` — the wave backdrop without the app: the real
  analyser, smoother and shader over a track file. `dump` prints what they produce per display
  frame (hits, levels, flow speed), `clip` renders an mp4 with the track's audio. Check a change
  on several genres. Keep source audio and private captures outside the published docs.
- `scripts/perf-ios.sh <seconds> [args]` — run on the phone with the probe and print its lines.
- `scripts/sys-trace-ios.sh <name> <seconds>` — system-wide trace (watch `backboardd`); xctrace
  intermittently says "Waiting for device to boot", just rerun.
