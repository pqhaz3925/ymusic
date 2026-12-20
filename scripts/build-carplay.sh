#!/bin/bash
# Build the separate CarPlay Audio variant. The regular iPhone project keeps automatic signing.
set -euo pipefail
cd "$(dirname "$0")/../ios"
if [[ -f ../local.env ]]; then source ../local.env; fi
xcodegen generate --spec carplay.yml
signing=(CODE_SIGNING_ALLOWED=NO)
if [[ -n "${YM_CARPLAY_PROFILE:-}" ]]; then
    signing=("DEVELOPMENT_TEAM=${YM_TEAM_ID:?set YM_TEAM_ID in local.env}"
             "PROVISIONING_PROFILE_SPECIFIER=$YM_CARPLAY_PROFILE" "CODE_SIGN_IDENTITY=Apple Development")
fi
xcodebuild -project YaMusicCarPlay.xcodeproj -scheme YaMusic -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath build/carplay "${signing[@]}" build
app=build/carplay/Build/Products/Release-iphoneos/YaMusic.app
scene=UIApplicationSceneManifest.UISceneConfigurations.CPTemplateApplicationSceneSessionRoleApplication.0
test "$(plutil -extract "$scene.UISceneDelegateClassName" raw "$app/Info.plist")" = YaMusic.CarPlaySceneDelegate
test "$(plutil -extract "$scene.UISceneClassName" raw "$app/Info.plist")" = CPTemplateApplicationScene
cmp CarPlay/MyWave.mp4 "$app/MyWave.mp4"
cmp CarPlay/MyWave.jpg "$app/MyWave.jpg"
if [[ -n "${YM_CARPLAY_PROFILE:-}" ]]; then
    codesign --verify --strict "$app"
    codesign -d --entitlements - "$app" 2>/dev/null | python3 -c 'import sys, plistlib; print(str(plistlib.loads(sys.stdin.buffer.read()).get("com.apple.developer.carplay-audio")).lower())' | grep -qx true
    echo "Signed CarPlay build: $app"
else
    echo "Unsigned compile check: $app"
fi
