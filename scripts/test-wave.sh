#!/bin/bash
# Offline macOS regression runner. Compile the actual Player, with file-private test access
# via a same-file extension. No app, MediaPlayer commands, real API or device required.
set -euo pipefail
cd "$(dirname "$0")/.."
core=ios/YaMusic/Core
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat "$core/Player.swift" scripts/tests/WaveRegression.swift >"$tmp/Player.swift"
# The only type MusicService needs from the bindings is the connectivity error.
echo 'public enum FfiError: Error { case Network(msg: String) }' >"$tmp/Bindings.swift"
swiftc -parse-as-library -emit-module -emit-object -module-name YmBindings \
  -emit-module-path "$tmp/YmBindings.swiftmodule" "$tmp/Bindings.swift" -o "$tmp/Bindings.o"
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library -I "$tmp" \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  "$tmp/Bindings.o" "$core"/{Models,MusicService,Settings,Network/QualityController}.swift \
  "$core"/Audio/{Spectrum*,PlayheadClock}.swift "$core"/Storage/*.swift \
  mac/YaMusicMac/Audio/MacAudio*.swift mac/YaMusicMac/Audio/DSP/{MacDSP,DSPProcessor}.swift \
  "$tmp/Player.swift" -o "$tmp/check"
"$tmp/check" "$tmp"

swiftc -O scripts/tests/WaveMotionTests.swift "$core"/Audio/{SpectrumAnalyzer,SpectrumSource,PlayheadClock}.swift \
  ios/YaMusic/UI/Components/WaveDynamics.swift mac/YaMusicMac/Player/WaveTransition.swift -o "$tmp/motion"
"$tmp/motion"

# Compile the production HAL monitor and run its deterministic state machine tests.
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  mac/YaMusicMac/Support/OtherAudio{Gate,Monitor,Tap}.swift \
  scripts/tests/OtherAudioRegression.swift -o "$tmp/other-audio"
"$tmp/other-audio"

# Check the Mac-only cover classifier with the same-file access used above.
cat ios/YaMusic/UI/Components/CoverPalette.swift scripts/tests/WavePaletteTests.swift >"$tmp/Palette.swift"
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
  -enable-upcoming-feature NonisolatedNonsendingByDefault "$tmp/Palette.swift" \
  "$core"/Audio/{SpectrumAnalyzer,SpectrumSource,PlayheadClock}.swift \
  ios/YaMusic/UI/Components/WaveDynamics.swift mac/YaMusicMac/Player/WavePalette.swift -o "$tmp/palette"
"$tmp/palette"
