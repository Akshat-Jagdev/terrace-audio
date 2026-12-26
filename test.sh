#!/bin/bash
# Offline checks: no sound is played and the microphone is not opened.
set -e
cd "$(dirname "$0")"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
for t in ToneCheck DelayCheck OutdoorCheck LiveMixerCheck; do
    clang -target arm64-apple-macosx15.0 -O2 -fobjc-arc "$t.m" -framework Foundation -framework CoreAudio -o "$out/$t"
    "$out/$t"
done
