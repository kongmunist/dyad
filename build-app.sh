#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
# Select a persistent certificate before building. Ad-hoc signatures pin TCC grants
# to one binary's cdhash, so silently falling back to them breaks every update.
if [[ -z "${SIGNING_IDENTITY:-}" ]]; then
    identities=(${(f)"$(security find-identity -v -p codesigning | sed -nE 's/^[[:space:]]*[0-9]+\) ([0-9A-F]{40}) ".*"$/\1/p')"})
    if (( ${#identities} != 1 )); then
        print -u2 -- "Set SIGNING_IDENTITY to a persistent code-signing certificate (found ${#identities})."
        exit 1
    fi
    SIGNING_IDENTITY="$identities[1]"
fi
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    print -u2 -- "Ad-hoc signing loses macOS permissions after updates; use a persistent certificate."
    exit 1
fi
BUNDLE_ID="${BUNDLE_ID:-com.dyad.app}"
swift build -c release
swift build -c release --product DyadZstd
bundle="$PWD/dist/Dyad.app"
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
cp .build/release/Dyad "$bundle/Contents/MacOS/Dyad"
mkdir -p "$bundle/Contents/Frameworks"
cp .build/release/libDyadZstd.dylib "$bundle/Contents/Frameworks/"
codesign --force --sign "$SIGNING_IDENTITY" "$bundle/Contents/Frameworks/libDyadZstd.dylib"
mkdir -p "$bundle/Contents/Resources/viewer"
cp viewer/server.py viewer/personal_config.py viewer/index.html viewer/app.js viewer/ui.js viewer/input.js viewer/timing.js viewer/focus.js viewer/style.css viewer/vertical.css viewer/shell.css "$bundle/Contents/Resources/viewer/"
cp viewer/typing_activity.py viewer/focus_analysis.py viewer/phone_activity.py viewer/archive_codec.py viewer/archive_storage.py viewer/archive_worker.py "$bundle/Contents/Resources/viewer/"
# The hotkey planner reads the logs through tools/logs.py, which finds ../viewer beside it.
mkdir -p "$bundle/Contents/Resources/tools"
cp tools/logs.py tools/top_actions.py tools/hotkey_plan.py "$bundle/Contents/Resources/tools/"
cp Sources/DyadZstd/LICENSE "$bundle/Contents/Resources/Zstd-LICENSE"
cp scripts/dyad-agent-stop-hook "$bundle/Contents/Resources/dyad-agent-stop-hook"
chmod 0755 "$bundle/Contents/Resources/dyad-agent-stop-hook"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Dyad</string>
<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
<key>CFBundleName</key><string>Dyad</string>
<key>CFBundleDisplayName</key><string>Dyad</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.21.6</string>
<key>CFBundleVersion</key><string>96</string>
<key>NSMicrophoneUsageDescription</key><string>Dyad measures one second of ambient sound level per minute when enabled. It saves only average and peak levels, never audio, and yields to other microphone users.</string>
<key>NSBluetoothAlwaysUsageDescription</key><string>Dyad reads your headphones’ noise-control mode for your local listening history.</string>
<key>NSAppleEventsUsageDescription</key><string>Dyad reads the active browser URL, Finder/Preview document, and Spotify playback for your local activity history.</string>
<key>NSLocationUsageDescription</key><string>Dyad needs this permission to read your Wi-Fi network name. It does not record your geographic location.</string>
<key>NSLocationWhenInUseUsageDescription</key><string>Dyad reads your Wi-Fi network name for your local network history.</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
if [[ -n "${BUILD_NUMBER:-}" ]]; then
    [[ "$BUILD_NUMBER" == <-> ]] || { print -u2 "BUILD_NUMBER must be an integer"; exit 1; }
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$bundle/Contents/Info.plist"
fi
codesign --force --sign "$SIGNING_IDENTITY" "$bundle"
codesign --verify --strict "$bundle"
print -r -- "Built $bundle ($BUNDLE_ID)"
