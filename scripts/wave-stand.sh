#!/bin/bash
# Test stand for the wave backdrop: the app's real analyser, smoother and shader over a track
# file, without the app. Prints what the analyser hears or renders a clip with the track's audio.
#   scripts/wave-stand.sh dump <audio file> [--fps 60] [--from 0] [--to 20]            (CSV on stdout)
#   scripts/wave-stand.sh clip <audio file> <out.mp4> [--from 0] [--to 20] [--fps 60] [--size 1100x440]
set -euo pipefail
if [ "$#" -lt 2 ] || { [ "$1" = clip ] && [ "$#" -lt 3 ]; }; then
  echo "usage: $0 dump <audio> [options] | clip <audio> <out.mp4> [options]" >&2
  exit 2
fi
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/mac/build/wave-stand"
BIN="$OUT/wave-stand"
SRC=("$ROOT/scripts/wave-stand/main.swift" "$ROOT/ios/YaMusic/Core/Audio/SpectrumAnalyzer.swift"
     "$ROOT/ios/YaMusic/Core/Audio/SpectrumSource.swift" "$ROOT/ios/YaMusic/Core/Audio/PlayheadClock.swift"
     "$ROOT/ios/YaMusic/UI/Components/WaveDynamics.swift")
mkdir -p "$OUT"
stale=0
for f in "${SRC[@]}"; do [ "$f" -nt "$BIN" ] && stale=1; done
if [ ! -x "$BIN" ] || [ $stale = 1 ]; then
  swiftc -O -swift-version 5 -o "$BIN" "${SRC[@]}" >&2
fi
MODE="$1"; AUDIO="$2"; shift 2
RATE="$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of csv=p=0 "$AUDIO")"
PCM="$(mktemp)"
trap 'rm -f "$PCM"' EXIT
ffmpeg -v error -y -i "$AUDIO" -map 0:a:0 -ac 2 -f f32le "$PCM"
case "$MODE" in
  dump|uniforms) "$BIN" "$MODE" --pcm "$PCM" --rate "$RATE" "$@" ;;
  clip)
    MP4="$1"; shift
    FROM=0; TO=20; FPS=60; SIZE=1100x440
    ARGS=("$@")
    for ((i = 0; i < $#; i++)); do
      case "${ARGS[i]}" in
        --from) FROM="${ARGS[i+1]}" ;; --to) TO="${ARGS[i+1]}" ;;
        --fps) FPS="${ARGS[i+1]}" ;; --size) SIZE="${ARGS[i+1]}" ;;
      esac
    done
    "$BIN" render --pcm "$PCM" --rate "$RATE" --shader "$ROOT/ios/YaMusic/Resources/Shaders/WaveBlob.metal" \
        --from "$FROM" --to "$TO" --fps "$FPS" --size "$SIZE" "$@" \
      | ffmpeg -v error -y -f rawvideo -pixel_format bgra -video_size "$SIZE" -framerate "$FPS" -i - \
          -ss "$FROM" -to "$TO" -i "$AUDIO" -map 0:v -map 1:a -c:v libx264 -crf 16 -pix_fmt yuv420p -c:a aac -b:a 192k -shortest "$MP4"
    echo "$MP4" ;;
  *) echo "usage: $0 dump|clip <audio file> ..."; exit 2 ;;
esac
