#!/bin/bash
# Real reader and FFT, generated stereo PCM only. No account or audio output.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -O -swift-version 6 -default-isolation MainActor -parse-as-library \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    mac/YaMusicMac/Audio/Inspection/MasteringAnalysis.swift scripts/tests/AudioInspectionTests.swift \
    -o "$tmp/check"
"$tmp/check" "$tmp"
