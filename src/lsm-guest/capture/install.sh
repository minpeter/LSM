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
tmp_dir=""
clt_marker=""
cleanup() {
    [ -n "$tmp_dir" ] && rm -rf "$tmp_dir" || true
    [ -n "$clt_marker" ] && rm -f "$clt_marker" || true
    return 0
}
trap cleanup EXIT INT TERM

if [ "$identity" = "-" ]; then
    if [ ! -f "$keychain" ]; then
        tmp_dir=$(mktemp -d)
        tmp_kc="$tmp_dir/lsm-signing.keychain-db"
        openssl req -x509 -newkey rsa:2048 -nodes -keyout "$tmp_dir/k.pem" -out "$tmp_dir/c.pem" -days 7300 \
            -subj "/CN=$name" -addext "extendedKeyUsage=critical,codeSigning" \
            -addext "keyUsage=critical,digitalSignature" -addext "basicConstraints=critical,CA:false" 2>/dev/null
        openssl pkcs12 -export -inkey "$tmp_dir/k.pem" -in "$tmp_dir/c.pem" -out "$tmp_dir/id.p12" -passout pass:lsm
        security create-keychain -p lsm "$tmp_kc"
        security set-keychain-settings "$tmp_kc"
        security import "$tmp_dir/id.p12" -k "$tmp_kc" -P lsm -T /usr/bin/codesign >/dev/null
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k lsm "$tmp_kc" >/dev/null
        mkdir -p "$(dirname "$keychain")"
        mv "$tmp_kc" "$keychain"
        rm -rf "$tmp_dir"
        tmp_dir=""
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
src_hash=$(LC_ALL=C sh -c 'cat Info.plist *.swift' | shasum -a 256 | awk '{print $1}')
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
        clt_marker=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
        touch "$clt_marker"
        clt_label=$(softwareupdate -l 2>/dev/null | sed -n 's/^[[:space:]]*\* Label: //p' | grep -i "Command Line Tools" | tail -n 1 || true)
        if [ -n "$clt_label" ] && sudo -n true 2>/dev/null; then
            sudo -n softwareupdate -i "$clt_label" --verbose
        fi
        rm -f "$clt_marker"
        clt_marker=""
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
# The running helper holds the old build; stop it cleanly and wait for exit so vsock port 19539 is released.
wait_stop() {
    pkill -u "$(id -u)" -x LSMCapture 2>/dev/null || true
    i=0
    while pgrep -u "$(id -u)" -x LSMCapture >/dev/null 2>&1; do
        i=$((i + 1))
        if [ "$i" -ge 50 ]; then
            pkill -9 -u "$(id -u)" -x LSMCapture 2>/dev/null || true
            sleep 0.2
            break
        fi
        sleep 0.1
    done
}
wait_stop
rm -rf "$app"
/usr/bin/ditto "$stage" "$app"
# Kill any stale instance that a running lsm session may have respawned during ditto, and wait before open -g.
wait_stop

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
