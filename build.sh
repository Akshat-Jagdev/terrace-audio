set -e
cd "$(dirname "$0")"
target=arm64-apple-macosx15.0
mkdir -p 'Terrace Audio.app/Contents/MacOS'
cp Info.plist 'Terrace Audio.app/Contents/Info.plist'
clang -target "$target" -O2 -fobjc-arc -c Tone.m -o Tone.o
swiftc -target "$target" -import-objc-header Tone.h Tone.o Tone.swift -parse-as-library Terrace.swift Calibration.swift Microphone.swift Match.swift Outdoor.swift Probe.swift Volume.swift DeviceLevel.swift SystemVolume.swift -o 'Terrace Audio.app/Contents/MacOS/Terrace'
otool -l 'Terrace Audio.app/Contents/MacOS/Terrace' | grep -Eq '^[[:space:]]*minos 15[.]0$' || {
    echo "Unexpected macOS deployment target" >&2
    exit 1
}
codesign --force --sign - 'Terrace Audio.app'
codesign --verify --strict 'Terrace Audio.app'
'Terrace Audio.app/Contents/MacOS/Terrace' --check
