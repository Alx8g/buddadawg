#!/bin/sh
# Build Buddadawg.app: release binary + Neural Engine model, signed with a stable local identity so macOS keeps
# its Microphone and Accessibility permissions across rebuilds (ad-hoc signatures change every build and reset them).
set -eu
cd "$(dirname "$0")/.."
APP="build/Buddadawg.app"
IDENTITY="Buddadawg Local Signing"

swift build -c release --product Buddadawg

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Models"
cp .build/release/Buddadawg "$APP/Contents/MacOS/Buddadawg"
cp -R Models/BarkEncoderANE.mlpackage Models/decoder.bin Models/decoder.json Models/vocab.json "$APP/Contents/Resources/Models/"
cp -R ModelsClean "$APP/Contents/Resources/"
cp NOTICE "$APP/Contents/Resources/"
cp Resources/butterdog.gif "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp THIRD-PARTY-NOTICES.md "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>co.alex.buddadawg</string>
  <key>CFBundleName</key><string>Buddadawg</string>
  <key>CFBundleExecutable</key><string>Buddadawg</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>NSMicrophoneUsageDescription</key><string>Buddadawg listens only between fn taps, and transcribes on this Mac.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Buddadawg measures whether a video is really playing, so it can pause and resume it around a dictation instead of toggling playback blindly.</string>
</dict></plist>
PLIST

if ! security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then  # self-signed, so find-identity -v (trusted only) never lists it
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT  # the private key must not linger in /tmp if the import below fails midway
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$IDENTITY" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:bark 2>/dev/null \
    || openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:bark
  security import "$TMP/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P bark -T /usr/bin/codesign
fi
# Pin the designated requirement to the bundle id + our certificate. Without this a self-signed identity falls back to a
# cdhash requirement, every rebuild looks like a new app, and macOS drops the Accessibility grant.
CERT=$(security find-certificate -c "$IDENTITY" -Z | awk '/SHA-1 hash/{print $3; exit}')  # exit: keep CERT single-line if several same-name certs ever match
codesign --force --sign "$CERT" -r="designated => identifier \"co.alex.buddadawg\" and certificate leaf = H\"$CERT\"" "$APP"
du -sh "$APP"
