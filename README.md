# ymusic

**English** · [Русский](README.ru.md) · [Changelog](CHANGELOG.md) · [Releases](https://github.com/pqhaz3925/ymusic/releases)

An unofficial Yandex Music client for iPhone and Mac. Both apps use SwiftUI, share a Rust core and draw **My Wave** in Metal. The interface is in Russian.

![Violet and gold folds of paint flowing through the My Wave backdrop](docs/screens/wave.webp)

My Wave takes its colours from the cover art. Bass pushes the paint forward, sharp percussion catches the edges, and sustained notes draw streaks of colour through the folds. When a beat fades, the paint keeps its new shape.

[Watch three passages at 60 fps](https://github.com/pqhaz3925/ymusic/releases/download/2026.12.12/my-wave.mp4) · 15 seconds, silent, rendered with the app’s audio analyser and shader.

## Listening

- **Discover music.** Start My Wave, play a mix or browse your likes, playlists and history. Search puts the best match first.
- **Shape the queue.** Insert a track without ending the radio session. On iPhone, tune My Wave by activity, character, mood and language.
- **Choose the quality.** Stream AAC at 64, 192 or 256 kbit/s, or select lossless FLAC. Adaptive quality can step down on a weak connection and recover when it improves.
- **Listen offline.** The player caches streamed tracks. On iPhone you can also pin downloads, switch to downloaded music only and choose separate quality settings for Wi-Fi, cellular and downloads.
- **Control motion.** Choose full, eco or still mode in settings. The visualiser respects Reduce Motion and stops analysing audio when hidden.

## Mac

**Click the format badge** (for example, `FLAC 24/44.1`) to see bit depth, sample rate, bitrate, processing and the output device. The badge describes the source file. Bluetooth and the system mixer may change the signal. Once the file is cached, the panel shows its spectrogram, dynamics and peaks before processing. A sharp high-frequency cutoff alone cannot prove lossy transcoding.

**Settings → «Обработка звука»** offers R128 loudness matching for tracks with catalogue measurements, five parametric EQ bands, preamp and low-volume bass compensation. Each output gets its own EQ profile. Processing and wired DAC rate matching are off by default. Changing sample rate affects the entire system output and may interrupt audio.

**Gapless playback** requires both tracks to be loaded and no DAC rate change between them. Once an unmetered Wi-Fi or Ethernet connection recovers, the player can upgrade up to three recent tracks cached at reduced quality to FLAC. Both features can be turned off in Settings.

**Press ⌘T** to open My Wave full screen. It works with any track, including music from your own playlists. Press Space to pause or resume and Esc to return to the main window.

![Full-screen My Wave with cover art, track information and playback controls](docs/screens/mac-visualizer.webp)

[Watch the silent Mac recording, 15 seconds](https://github.com/pqhaz3925/ymusic/releases/download/2026.12.14/my-wave-mac.mp4) · [See another cover palette](docs/screens/mac-visualizer-blue.webp)

**Playback controls** stay visible by default. In Settings → «Моя волна» → «Панель визуализатора», choose «При движении мыши» to hide them after three seconds of inactivity. Move the pointer to bring them back. They stay visible while paused.

**Auto-pause** lets you listen to a voice message or start a video in another app. Music pauses after about a second and resumes from the same position when the other audio stops. A manual pause stays in effect.

Enable auto-pause in playback settings and grant macOS system audio access. A private Core Audio tap excludes yMusic and common system notification processes; it checks only sound levels while music is playing or automatically paused. No audio is saved. Brief sounds are filtered by duration; longer in-app alerts may still trigger a pause.

<p align="center">
  <img src="docs/screens/mac.jpg" width="66%" alt="Home and mix shortcuts on Mac">
  <img src="docs/screens/mac-settings.png" width="31%" alt="Settings for auto-pause, animation and visualiser controls">
</p>

## iPhone

<p align="center">
  <img src="docs/screens/player.jpg" width="31%" alt="Player with lossless playback and queue controls">
  <img src="docs/screens/tuning.jpg" width="31%" alt="My Wave activity and mood controls">
  <img src="docs/screens/collection.jpg" width="31%" alt="Collection with likes, history and downloads">
</p>

## Build from source

The apps target **iOS 26+** and **macOS 26+ on Apple silicon**. You need Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen), Rust with rustup and an Apple development team for signing.

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
core/build-xcframework.sh
```

Set `YM_TEAM_ID=YOUR_TEAM_ID` in an untracked `local.env` at the repository root. Run the command for your device.

```sh
scripts/build-mac.sh --run      # Debug build
scripts/install-mac.sh --open   # Release build, replaces /Applications/Музыка.app
scripts/deploy-ios.sh --launch   # Connected iPhone
```

Sign in with Yandex OAuth inside the app. This independent project has no affiliation with Yandex. Full tracks, high quality and downloads depend on your account’s Plus subscription.

The optional [CarPlay Audio build](docs/carplay.md) uses the same iPhone player. Run `scripts/build-carplay.sh` for an unsigned device build and bundle checks. Signing requires an Apple-approved CarPlay Audio profile.

## Development

The [Rust core](core/) ports [MarshalX/yandex-music-api](https://github.com/MarshalX/yandex-music-api) and exposes it through UniFFI. The [iPhone app](ios/) and [Mac app](mac/) share [playback and storage](ios/YaMusic/Core/), the audio analyser and the [Metal shader](ios/YaMusic/Resources/Shaders/WaveBlob.metal). See [architecture notes](CLAUDE.md).

```sh
scripts/test.sh  # Rust, playback, account switching and animation
```

To inspect the animation without signing in, use a local audio file and FFmpeg. The first command exports frame data. The second renders a video with the source audio.

```sh
scripts/wave-stand.sh dump track.m4a --to 15 > wave.csv
scripts/wave-stand.sh clip track.m4a wave.mp4 --to 15 --fps 60
```

## License

[LGPL-3.0](LICENSE), like the upstream library.
