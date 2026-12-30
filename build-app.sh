#!/bin/zsh
set -eu
cd "${0:A:h}"
./build.sh
receiver_app="${OST_APP_DIR:-$PWD/dist}/OmniStage spatial receiver.app"
mkdir -p "$receiver_app/Contents/MacOS" "$receiver_app/Contents/Resources"
[[ -f App/Assets/AppIcon.icns ]] || { xcrun swift Scripts/make-icon.swift App/Assets; iconutil -c icns App/Assets/AppIcon.iconset -o App/Assets/AppIcon.icns; }
cp App/Assets/AppIcon.icns "$receiver_app/Contents/Resources/AppIcon.icns"
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 Sources/AudioScheduling.swift Sources/OutputBuffer.swift -parse-as-library -O App/ReceiverApp.swift App/PairingDiscovery.swift App/LogStore.swift Sources/L2Interfaces.swift -I Sources/CAuthorization -o "$receiver_app/Contents/MacOS/SpatialAudioReceiver" -framework SwiftUI -framework AppKit -framework CoreAudio -framework Security
cp .build/ost-l2-capture "$receiver_app/Contents/MacOS/ost-l2-capture"
cp .build/ost-receiver "$receiver_app/Contents/MacOS/ost-receiver"
cat > "$receiver_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SpatialAudioReceiver</string>
<key>CFBundleIdentifier</key><string>local.spatial-audio.receiver</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleName</key><string>OmniStage spatial receiver</string>
<key>CFBundleDisplayName</key><string>OmniStage spatial receiver</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.5.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSBonjourServices</key><array><string>_omnistage._tcp</string></array>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>连接 Windows 发送端以接收空间音频对象。</string>
</dict></plist>
PLIST
codesign --force --sign - "$receiver_app/Contents/MacOS/ost-l2-capture"
codesign --force --sign - "$receiver_app/Contents/MacOS/ost-receiver"
codesign --force --sign - "$receiver_app"
