#!/bin/sh
set -eu

identity=${1:--}
base="$HOME/Library/Application Support/LSM"
app="$base/LSMCapture.app"
stage="$PWD/LSMCapture.app"
# LSM's own signing identity. macOS ties the Screen Recording and Accessibility permissions to
# the signature: an ad-hoc signature changes with every build, this one stays, so a rebuild
# keeps the permissions. Its keychain has a fixed password, so SSH sessions can unlock it.
keychain="$HOME/Library/Keychains/lsm-signing.keychain-db"
name="LSM Capture Signing"

if [ "$identity" = "-" ]; then
    if [ ! -f "$keychain" ]; then
        tmp=$(mktemp -d)
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp/k.pem" -out "$tmp/c.pem" -days 7300 \
            -subj "/CN=$name" -addext "extendedKeyUsage=critical,codeSigning" \
            -addext "keyUsage=critical,digitalSignature" -addext "basicConstraints=critical,CA:false" 2>/dev/null
        openssl pkcs12 -export -inkey "$tmp/k.pem" -in "$tmp/c.pem" -out "$tmp/id.p12" -passout pass:lsm
        security create-keychain -p lsm "$keychain"
        security set-keychain-settings "$keychain"
        security import "$tmp/id.p12" -k "$keychain" -P lsm -T /usr/bin/codesign >/dev/null
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k lsm "$keychain" >/dev/null
        rm -rf "$tmp"
    fi
    security unlock-keychain -p lsm "$keychain"
    # codesign looks up identities in the search list only.
    if ! security list-keychains -d user | grep -q lsm-signing; then
        eval "set -- $(security list-keychains -d user | tr '\n' ' ')"
        security list-keychains -d user -s "$@" "$keychain"
    fi
    # Sign with the persistent self-signed identity hash (without requiring root CA trust):
    # codesign produces a stable Designated Requirement (identifier + certificate leaf hash)
    # so macOS TCC preserves Screen Recording and Accessibility grants across every rebuild!
    cert_hash=$(security find-identity -p codesigning "$keychain" | awk -v n="$name" "index(\$0, n){print \$2; exit}")
    if [ -n "$cert_hash" ]; then
        identity=$cert_hash
    else
        echo "Warning: persistent signing identity not found; falling back to ad hoc signing."
    fi
fi

mkdir -p "$stage/Contents/MacOS" "$base"
cp Info.plist "$stage/Contents/Info.plist"
cache_dir="$HOME/Library/Caches/LSM/capture-build"
src_hash=$(LC_ALL=C sh -c "cat Info.plist SceneWaker.swift Transport.swift WindowScene.swift WindowStream.swift main.swift" | shasum -a 256 | awk "{print \$1}")
arch=$(uname -m)
prebuilt_bin="$PWD/prebuilt/LSMCapture-$arch"
prebuilt_hash_file="$PWD/prebuilt/LSMCapture-$arch.sha256"
cached_bin="$cache_dir/$src_hash/LSMCapture"

if [ -f "$prebuilt_bin" ] && [ -f "$prebuilt_hash_file" ] && [ "$(tr -d "[:space:]" < "$prebuilt_hash_file")" = "$src_hash" ]; then
    echo "Using prebuilt LSMCapture binary for $arch (zero Xcode CLT needed, $src_hash)"
    cp "$prebuilt_bin" "$stage/Contents/MacOS/LSMCapture"
    chmod +x "$stage/Contents/MacOS/LSMCapture"
elif [ -f "$cached_bin" ]; then
    echo "Using cached LSMCapture binary ($src_hash)"
    cp "$cached_bin" "$stage/Contents/MacOS/LSMCapture"
    chmod +x "$stage/Contents/MacOS/LSMCapture"
else
    # Auto-install Xcode Command Line Tools headlessly if swiftc is missing.
    if ! xcrun --find swiftc >/dev/null 2>&1; then
        echo "Installing Xcode Command Line Tools headlessly..."
        touch /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
        clt_label=$(softwareupdate -l 2>/dev/null | sed -n "s/^\* Label: //p" | grep -i "Command Line Tools" | tail -n 1 || true)
        if [ -n "$clt_label" ] && sudo -n true 2>/dev/null; then
            sudo -n softwareupdate -i "$clt_label" --verbose
        fi
        rm -f /tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
    fi
    xcrun swiftc -swift-version 6 -O *.swift -o "$stage/Contents/MacOS/LSMCapture"
    mkdir -p "$cache_dir/$src_hash"
    cp "$stage/Contents/MacOS/LSMCapture" "$cached_bin"
fi
if [ "$identity" = "-" ]; then
    codesign --force --sign - --identifier org.lsm.capture "$stage"
else
    codesign --force --sign "$identity" --identifier org.lsm.capture "$stage"
fi
codesign --verify "$stage"
# The running helper holds the old build; LSM opens the new one when it connects.
pkill -u "$(id -u)" -x LSMCapture 2>/dev/null && sleep 0.5 || true
/usr/bin/ditto "$stage" "$app"
# Kill any stale instance that a running lsm session may have respawned during ditto.
pkill -u "$(id -u)" -x LSMCapture 2>/dev/null || true

# Start at login, so the helper is ready when LSM connects instead of starting then.
agent="$HOME/Library/LaunchAgents/org.lsm.capture.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$agent" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>org.lsm.capture</string>
  <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-g</string><string>$app</string></array>
  <key>RunAtLoad</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
EOF

open -g "$app" --args --request
echo "Signed as: $(codesign -dv --verbose=2 "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
echo 'If macOS asks, allow LSMCapture in Screen & System Audio Recording and Accessibility.'
