#!/bin/bash
# Render synthetic stereo fixtures offline with the production PCM chain and AVFoundation tap.
set -euo pipefail
cd "$(dirname "$0")/../.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
swiftc -swift-version 6 -default-isolation MainActor -parse-as-library -O \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    ios/YaMusic/Core/Models.swift ios/YaMusic/Core/Audio/{Spectrum*,PlayheadClock}.swift \
    mac/YaMusicMac/Audio/DSP/*.swift scripts/tests/DSPTests.swift -o "$d/dsp"
"$d/dsp" "$d/fixture.caf"
