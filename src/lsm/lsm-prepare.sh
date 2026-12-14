#!/usr/bin/env bash
# Gets this PC ready to run macOS: installs Reims (reims-ctl and its QEMU) from source, with the
# admin password asked in a window instead of a terminal. Run by `lsm prepare` and by the LSM app.
# Safe to run again: it picks up where it stopped, and does nothing once Reims is installed.
#
# Writes $LSM_ROOT/prepare-status (state=running|done|failed, step, text) for the LSM app and
# its output to the terminal, or to $LSM_ROOT/prepare.log when the app started it.
set -euo pipefail

root=${LSM_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/lsm}
status=$root/prepare-status
checkout=$root/reims-vgpu
# The Reims commit LSM was tested against. REIMS_REF=master takes the newest instead.
ref=${REIMS_REF:-eadc8b4a0d8b790918fba59dc487578bb18943f3}
repo=${REIMS_REPO:-https://github.com/steelbrain/reims-vgpu}
mkdir -p "$root"

state() { # state step text
    printf 'state=%s\npid=%s\nstep=%s\ntext=%s\n' "$1" "$$" "$2" "$3" > "$status.tmp" && mv "$status.tmp" "$status"
}
step=0 last=
fail() { last=$*; echo "error: $*" >&2; exit 1; }
trap 'rc=$?; [[ $rc == 0 ]] || state failed "$step" "${last:-Stopped}"' EXIT

reims_ctl() {
    if [[ -n ${REIMS_CTL:-} && -x $REIMS_CTL ]]; then printf '%s\n' "$REIMS_CTL"; return 0; fi
    for c in "$HOME/.local/bin/reims-ctl" "$HOME/.cargo/bin/reims-ctl"; do
        [[ -x $c ]] && { printf '%s\n' "$c"; return 0; }
    done
    local c
    c=$(command -v reims-ctl 2>/dev/null || true)
    [[ -n $c ]] && printf '%s\n' "$c"
}

if [[ ${1:-} == --check ]]; then reims_ctl >/dev/null; exit; fi

# Ensure /dev/udmabuf, vm.max_map_count, and Hyprland rules are configured for QEMU + reims-vgpu.
configure_host_tuning() {
    if [[ ! -e /etc/udev/rules.d/99-udmabuf.rules ]]; then
        echo 'KERNEL=="udmabuf", MODE="0666"' | sudo tee /etc/udev/rules.d/99-udmabuf.rules >/dev/null
        sudo udevadm control --reload-rules >/dev/null 2>&1 || true
        sudo udevadm trigger /dev/udmabuf >/dev/null 2>&1 || true
    fi
    if [[ $(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0) -lt 262144 ]]; then
        echo "vm.max_map_count = 262144" | sudo tee /etc/sysctl.d/99-lsm-vm.conf >/dev/null
        sudo sysctl -w vm.max_map_count=262144 >/dev/null 2>&1 || true
    fi
    if [[ -f "$HOME/.config/hypr/hyprland.lua" ]] && ! grep -q "hyprbars:no_bar.*lsm-mac\|lsm-mac.*hyprbars:no_bar" "$HOME/.config/hypr/hyprland.lua"; then
        cat >> "$HOME/.config/hypr/hyprland.lua" << 'HYPR'

-- LSM (Linux Subsystem for macOS) Omarchy 4.6 window rules
hl.window_rule({ match = { class = "^lsm-mac$" }, tag = "-default-opacity", float = true, border_size = 0, rounding = 0, opacity = "1 1", ["hyprbars:no_bar"] = true })
hl.window_rule({ match = { class = "^lsm-mac-tiled$" }, tag = "-default-opacity", border_size = 0, rounding = 0, opacity = "1 1", ["hyprbars:no_bar"] = true })
HYPR
        hyprctl reload >/dev/null 2>&1 || true
    fi
}

setup_sudo_shim() {
    [[ -n ${shim:-} ]] && return 0
    shim=$(mktemp -d)
    trap 'rc=$?; rm -rf -- "$shim"; [[ $rc == 0 ]] || state failed "$step" "${last:-Stopped}"' EXIT
    real_sudo=$(command -v sudo || true)
    [[ -n $real_sudo || $EUID == 0 ]] || { step=1; fail "sudo is missing. Install it, or run this as root."; }
    if [[ ! -t 0 && $EUID != 0 ]]; then
        askpass=${LSM_ASKPASS:-$(command -v lsm-launcher || true)}
        [[ -n $askpass ]] || { step=1; fail "No window to ask for your password. Run lsm prepare in a terminal."; }
        cat > "$shim/askpass" <<EOF
#!/bin/sh
exec "$askpass" --askpass "\$@"
EOF
        cat > "$shim/sudo" <<EOF
#!/bin/sh
exec "$real_sudo" -A "\$@"
EOF
        chmod +x "$shim/askpass" "$shim/sudo"
        export SUDO_ASKPASS=$shim/askpass PATH=$shim:$PATH
    fi
}

if reims_ctl >/dev/null; then
    if [[ ! -e /etc/udev/rules.d/99-udmabuf.rules || $(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0) -lt 262144 ]]; then
        setup_sudo_shim
    fi
    configure_host_tuning
    state done 3 "Reims is installed"
    echo "Reims is already installed: $(reims_ctl)"
    exit 0
fi

# Reims refuses to start a VM below Linux 7.2. Say so now, not after a long build.
kernel=$(uname -r)
if [[ ${LSM_SKIP_KERNEL_CHECK:-} != 1 ]]; then
    IFS=. read -r kmaj kmin _ <<< "$kernel"
    kmin=${kmin%%[!0-9]*}
    if (( kmaj < 7 || (kmaj == 7 && kmin < 2) )); then
        step=1; fail "This PC runs Linux $kernel. macOS needs Linux 7.2 or newer. Update the kernel, restart, and open LSM again."
    fi
fi

# Without a terminal, sudo asks through a small window of the LSM app. Reims's installer calls
# plain `sudo`, so a shim first in PATH adds -A.
setup_sudo_shim

# Reims's installer needs git and curl before it can install the rest.
step=1; last="Installing git and curl"; state running 1 "$last"
if ! command -v git >/dev/null || ! command -v curl >/dev/null; then
    . /etc/os-release
    case " ${ID:-} ${ID_LIKE:-} " in
        *" debian "*|*" ubuntu "*) sudo apt-get update && sudo apt-get install -y git curl ca-certificates ;;
        *" fedora "*) sudo dnf install -y git-core curl ca-certificates ;;
        *" arch "*) sudo pacman -S --needed --noconfirm git curl ca-certificates ;;
        *) fail "Install git and curl for ${ID:-this distro}, then try again." ;;
    esac
fi

install_prebuilt_reims() {
    [[ $(uname -m) == x86_64 ]] || return 1
    [[ ${REIMS_FROM_SOURCE:-0} == 0 ]] || return 1
    step=2; last="Downloading prebuilt Reims & QEMU (~20s instead of 45m build)"; state running 2 "$last"
    local url
    url=$(curl -fsSL https://api.github.com/repos/steelbrain/reims-vgpu/releases/latest 2>/dev/null         | grep -oE 'https://github\.com/steelbrain/reims-vgpu/releases/download/[^"]+linux-x86_64\.tar\.gz' | head -n 1 || true)
    [[ -n $url ]] || return 1

    # Install Arch/Omarchy runtime shared libraries needed by prebuilt QEMU (spice, libslirp, dtc, Vulkan).
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        if [[ " ${ID:-} ${ID_LIKE:-} " == *" arch "* ]]; then
            local pkgs=(spice libslirp dtc sdl3 jq sshfs)
            if ! ls /usr/share/vulkan/icd.d/*.json >/dev/null 2>&1; then pkgs+=(vulkan-swrast); fi
            sudo pacman -S --needed --noconfirm "${pkgs[@]}" || return 1
        fi
    fi

    local opt_dir="$HOME/.local/opt/reims-vgpu"
    local tmp_tar
    tmp_tar=$(mktemp /tmp/reims-vgpu.XXXXXX.tar.gz)
    curl -fL --retry 3 "$url" -o "$tmp_tar" || { rm -f "$tmp_tar"; return 1; }
    mkdir -p "$opt_dir" "$HOME/.local/bin" "$HOME/.local/share/reims-ctl/qemu"
    tar -xzf "$tmp_tar" -C "$opt_dir" --strip-components=1 || { rm -f "$tmp_tar"; return 1; }
    rm -f "$tmp_tar"

    for b in reims-ctl reims-restore reims-util; do
        [[ -x "$opt_dir/bin/$b" ]] && ln -sf "$opt_dir/bin/$b" "$HOME/.local/bin/$b"
        [[ -x "$opt_dir/$b" ]] && ln -sf "$opt_dir/$b" "$HOME/.local/bin/$b"
    done
    if [[ -d "$opt_dir/qemu" ]]; then
        ln -sfn "$opt_dir/qemu" "$HOME/.local/share/reims-ctl/qemu/current"
    fi
    configure_host_tuning
    reims_ctl >/dev/null
}

if ! install_prebuilt_reims; then
    step=2; last="Downloading Reims source"; state running 2 "$last"
    if [[ ! -d $checkout/.git ]]; then
        rm -rf -- "$checkout"
        git init -q "$checkout"
        git -C "$checkout" remote add origin "$repo"
    fi
    git -C "$checkout" fetch --depth 1 origin "$ref"
    git -C "$checkout" checkout -q --detach FETCH_HEAD

    step=3; last="Building Reims and QEMU from source (20 to 60 minutes)"; state running 3 "$last"
    # --yes installs what it needs through sudo, which the shim above makes a window.
    "$checkout/scripts/install-ctl.sh" --yes
    configure_host_tuning
fi

reims_ctl >/dev/null || fail "Reims's installer finished, but reims-ctl is not there."
state done 3 "Reims is installed"
echo "Done: $(reims_ctl)"
