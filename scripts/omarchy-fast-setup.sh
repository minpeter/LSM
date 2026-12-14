#!/usr/bin/env bash
# One-command Omarchy 4.6 setup for LSM (Linux Subsystem for macOS)
# Prebuilt Reims (~20s) + Zero-CLT Prebuilt LSMCapture (~2.7s) + Patched LSM (Hyprland 0.54+, hyprbars:no_bar, vsock)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.local/bin:$PATH"

echo "[1/5] Installing Omarchy/Arch build & runtime dependencies..."
sudo pacman -S --needed --noconfirm cmake ninja gcc pkgconf sdl3 spice libslirp dtc jq curl git openssh sshfs

echo "[2/5] Building & installing patched LSM..."
cmake -S "$REPO_DIR" -B "$REPO_DIR/build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$HOME/.local"
cmake --build "$REPO_DIR/build" -j"$(nproc)"
ctest --test-dir "$REPO_DIR/build" --output-on-failure
cmake --install "$REPO_DIR/build"

echo "[3/5] Running fast prebuilt Reims & host setup (udmabuf, sysctl, hyprland.lua, vsock mount)..."
install -Dm755 "$REPO_DIR/scripts/lsm-vsock-sftp" "$HOME/.local/share/lsm/lsm-vsock-sftp"
lsm prepare

echo "[4/5] Applying optimal Omarchy 4.6 LSM defaults..."
lsm config window-mode tiled
lsm config preload-apps 0

echo "[5/5] Verifying environment with lsm doctor..."
lsm doctor || true

cat << 'NEXT'

Done! Next steps:
  1. First time only:    lsm setup --accept-license
  2. Install an app:     lsm install ~/Downloads/Aside.dmg
  3. Zero-CLT capture:   lsm capture-setup && lsm config capture-mode independent   (~2.7s prebuilt!)
  4. Launch app:         lsm run at.studio.AsideBrowser
  5. Mount macOS home:   lsm mount        (mounts ~/MacHome via sshfs)
  6. Instant freeze:     lsm pause        (drops QEMU CPU to ~1%, wakes on next lsm run)
  7. Benchmark latency:  lsm bench com.apple.TextEdit 15
NEXT
