#!/usr/bin/env bash
# Gets this PC ready to run macOS: installs or upgrades Reims (reims-ctl and its QEMU), with the
# admin password asked in a window instead of a terminal. Run by `lsm prepare` and by the LSM app.
# Safe to run again: it picks up where it stopped, and does nothing once Reims is installed unless
# `--upgrade` (or `--force`) is passed.
#
# Writes $LSM_ROOT/prepare-status (state=running|done|failed, step, text) for the LSM app and
# its output to the terminal, or to $LSM_ROOT/prepare.log when the app started it.
set -euo pipefail

root=${LSM_ROOT:-${XDG_DATA_HOME:-$HOME/.local/share}/lsm}
status=$root/prepare-status
checkout=$root/reims-vgpu
# The Reims commit LSM was tested against for source fallback. REIMS_REF=master takes the newest instead.
ref=${REIMS_REF:-926083754f2818010fbcc32137a28ef0db3d1072}
repo=${REIMS_REPO:-https://github.com/steelbrain/reims-vgpu}
mkdir -p "$root"

upgrade=0
for arg in "$@"; do
    case "$arg" in
        --check)
            if [[ -n ${REIMS_CTL:-} && -x $REIMS_CTL ]]; then exit 0; fi
            for c in "$HOME/.local/bin/reims-ctl" "$HOME/.cargo/bin/reims-ctl"; do
                [[ -x $c ]] && exit 0
            done
            command -v reims-ctl >/dev/null 2>&1
            exit $?
            ;;
        --upgrade|--force)
            upgrade=1
            ;;
        -h|--help)
            echo "Usage: lsm-prepare.sh [--check | --upgrade]"
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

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

# Reproducible QEMU launch wrapper:
# - Flips memory-backend-memfd prealloc=on -> prealloc=off (demand-paged guest RAM, -2..5 GiB RSS)
# - Drops unused ich9-intel-hda + hda-output (macOS 26 x86_64 has no AppleHDA; keeps virtio-sound-pci)
# - Auto-enables usb-kbd.x-ignore-idle=on when the underlying QEMU binary supports it (macbox 6a56e04)
install_qemu_wrapper() {
    local qbin="$1"
    [[ -e "$qbin" ]] || return 0
    local real="${qbin}.real"
    if [[ ! -e "$real" ]]; then
        if head -c 4 "$qbin" 2>/dev/null | grep -q $'\x7fELF'; then
            mv "$qbin" "$real"
        else
            return 0
        fi
    fi
    cat > "$qbin" << 'WRAP'
#!/usr/bin/env bash
# LSM QEMU wrapper (installed by lsm-prepare.sh)
set -euo pipefail
self_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
real="$self_dir/qemu-system-x86_64.real"

out=()
has_kbd=0
has_ignore_idle=0
for arg in "$@"; do
    # Drop unused ich9-intel-hda / hda-output (macOS 26 x86_64 has no AppleHDA kext; virtio-sound-pci stays)
    if [[ "${LSM_QEMU_KEEP_HDA:-0}" != 1 && ${#out[@]} -gt 0 && "${out[${#out[@]}-1]}" == "-device" ]]; then
        case "$arg" in
            ich9-intel-hda,*|ich9-intel-hda|hda-output,*|hda-output)
                unset 'out[${#out[@]}-1]'
                continue
                ;;
        esac
    fi
    # Demand-page guest RAM instead of preallocating full VM size up front
    if [[ "${LSM_QEMU_PREALLOC:-0}" != 1 && "$arg" == memory-backend-memfd,* ]]; then
        arg="${arg//prealloc=on/prealloc=off}"
        arg="${arg//,prealloc-threads=[0-9]*/}"
    fi
    case "$arg" in
        usb-kbd,*|usb-kbd) has_kbd=1 ;;
        *x-ignore-idle*) has_ignore_idle=1 ;;
    esac
    out+=("$arg")
done

if (( has_kbd && !has_ignore_idle )) && [[ "${LSM_QEMU_KEEP_KBD_IDLE:-0}" != 1 ]]; then
    if grep -aqF -- "x-ignore-idle" "$real" 2>/dev/null; then
        out+=(-global usb-kbd.x-ignore-idle=on)
    fi
fi

exec "$real" "${out[@]}"
WRAP
    chmod +x "$qbin"
}

# Reproducible reims-util wrapper:
# Ensures OpenCore images built via `reims-ctl update-opencore` or `reims-util opencore`
# automatically include `clump_size=16` in boot-args while preserving SMBIOS & NVRAM.
install_reims_util_wrapper() {
    local ubin="$1"
    [[ -e "$ubin" ]] || return 0
    local real="${ubin}.real"
    if [[ ! -e "$real" ]]; then
        if head -c 4 "$ubin" 2>/dev/null | grep -q $'\x7fELF'; then
            mv "$ubin" "$real"
        else
            return 0
        fi
    fi
    cat > "$ubin" << 'UWRAP'
#!/usr/bin/env bash
# LSM reims-util wrapper (installed by lsm-prepare.sh)
set -euo pipefail
self_dir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
real="$self_dir/reims-util.real"

if [[ "${LSM_OPENCORE_CLUMP_SIZE:-16}" == 0 ]]; then
    exec "$real" "$@"
fi
clump="clump_size=${LSM_OPENCORE_CLUMP_SIZE:-16}"

is_opencore=0
has_boot_args=0
out=()
expect_boot_args_val=0
for arg in "$@"; do
    if (( expect_boot_args_val )); then
        expect_boot_args_val=0
        if [[ "$arg" != *clump_size=* ]]; then
            arg="${arg} ${clump}"
        fi
        out+=("$arg")
        continue
    fi
    if [[ "$arg" == "opencore" ]]; then
        is_opencore=1
    elif [[ "$arg" == "--boot-args" ]]; then
        has_boot_args=1
        expect_boot_args_val=1
    elif [[ "$arg" == --boot-args=* ]]; then
        has_boot_args=1
        if [[ "$arg" != *clump_size=* ]]; then
            arg="${arg} ${clump}"
        fi
    fi
    out+=("$arg")
done

if (( is_opencore && !has_boot_args )); then
    out+=(--boot-args "keepsyms=1 tlbto_us=0 vti=9 ${clump}")
fi

exec "$real" "${out[@]}"
UWRAP
    chmod +x "$ubin"
}

# Ensure /dev/udmabuf, vm.max_map_count, wrappers, and Hyprland rules are configured.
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
    local ctl
    ctl=$(reims_ctl || true)
    if [[ -n "$ctl" ]]; then
        local ctl_real opt_root
        ctl_real=$(readlink -f "$ctl" 2>/dev/null || echo "$ctl")
        opt_root=$(cd "$(dirname "$ctl_real")/.." 2>/dev/null && pwd || true)
        if [[ -n "$opt_root" && -d "$opt_root/qemu/bin" ]]; then
            install_qemu_wrapper "$opt_root/qemu/bin/qemu-system-x86_64"
            install_reims_util_wrapper "$opt_root/bin/reims-util"
        fi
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

if (( ! upgrade )) && reims_ctl >/dev/null; then
    if [[ ! -e /etc/udev/rules.d/99-udmabuf.rules || $(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0) -lt 262144 ]]; then
        setup_sudo_shim
    fi
    configure_host_tuning
    state done 3 "Reims is installed"
    echo "Reims is already installed: $(reims_ctl) ($("$(reims_ctl)" --version 2>/dev/null || true))"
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

# Without a terminal, sudo asks through a small window of the LSM app.
if [[ ! -e /etc/udev/rules.d/99-udmabuf.rules || $(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0) -lt 262144 ]] || ! command -v git >/dev/null || ! command -v curl >/dev/null; then
    setup_sudo_shim
fi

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
    step=2; last="Checking latest prebuilt Reims & QEMU release"; state running 2 "$last"

    local api_url="https://api.github.com/repos/steelbrain/reims-vgpu/releases/latest"
    if [[ -n ${REIMS_TAG:-} ]]; then
        api_url="https://api.github.com/repos/steelbrain/reims-vgpu/releases/tags/${REIMS_TAG}"
    fi

    local release_json tag url sha_url asset_name expected_sha=""
    release_json=$(curl -fsSL "$api_url" 2>/dev/null || true)
    [[ -n "$release_json" ]] || return 1

    if command -v jq >/dev/null 2>&1; then
        tag=$(printf '%s' "$release_json" | jq -r '.tag_name // empty')
        url=$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | endswith("linux-x86_64.tar.gz")) | .browser_download_url' | head -n 1)
        asset_name=$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | endswith("linux-x86_64.tar.gz")) | .name' | head -n 1)
        sha_url=$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name == "SHA256SUMS") | .browser_download_url' | head -n 1)
        expected_sha=$(printf '%s' "$release_json" | jq -r '.assets[] | select(.name | endswith("linux-x86_64.tar.gz")) | (.digest // empty)' | head -n 1 | sed 's/^sha256://')
    else
        url=$(printf '%s' "$release_json" | grep -oE 'https://github\.com/steelbrain/reims-vgpu/releases/download/[^"]+linux-x86_64\.tar\.gz' | head -n 1 || true)
        sha_url=$(printf '%s' "$release_json" | grep -oE 'https://github\.com/steelbrain/reims-vgpu/releases/download/[^"]+/SHA256SUMS' | head -n 1 || true)
        asset_name=$(basename "$url")
        tag=$(printf '%s' "$url" | sed -E 's#.*/download/([^/]+)/.*#\1#')
    fi
    [[ -n "$url" && -n "$tag" ]] || return 1

    # Skip download if already on this exact tag
    local cur_ctl cur_ver opt_dir
    opt_dir="$HOME/.local/opt/reims-vgpu-${tag}-linux-x86_64"
    cur_ctl=$(reims_ctl || true)
    if [[ -n "$cur_ctl" && -d "$opt_dir/qemu/bin" ]]; then
        cur_ver=$("$cur_ctl" --version 2>/dev/null || true)
        if [[ "$cur_ver" == *"$tag"* ]]; then
            echo "Reims is already at ${tag}; refreshing wrappers & tuning..."
            install_qemu_wrapper "$opt_dir/qemu/bin/qemu-system-x86_64"
            install_reims_util_wrapper "$opt_dir/bin/reims-util"
            configure_host_tuning
            return 0
        fi
    fi

    # Install Arch/Omarchy runtime shared libraries needed by prebuilt QEMU if missing.
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        if [[ " ${ID:-} ${ID_LIKE:-} " == *" arch "* ]]; then
            local missing=()
            for p in spice libslirp dtc sdl3 jq sshfs; do
                pacman -Qi "$p" >/dev/null 2>&1 || missing+=("$p")
            done
            if ! ls /usr/share/vulkan/icd.d/*.json >/dev/null 2>&1; then missing+=(vulkan-swrast); fi
            if (( ${#missing[@]} > 0 )); then
                setup_sudo_shim
                sudo pacman -S --needed --noconfirm "${missing[@]}" || return 1
            fi
        fi
    fi

    # Fetch authoritative SHA256SUMS if published
    if [[ -n "$sha_url" ]]; then
        local sha_line
        sha_line=$(curl -fsSL "$sha_url" 2>/dev/null | grep -F "  ${asset_name}" | head -n 1 || true)
        if [[ -n "$sha_line" ]]; then
            expected_sha="${sha_line%% *}"
        fi
    fi

    local tmp_tar cleanup_tar=1
    if [[ -n ${REIMS_PREBUILT_TARBALL:-} && -f ${REIMS_PREBUILT_TARBALL:-} ]]; then
        tmp_tar="$REIMS_PREBUILT_TARBALL"
        cleanup_tar=0
        echo "Using cached Reims tarball: $tmp_tar"
    else
        step=2; last="Downloading prebuilt Reims ${tag} & QEMU (~20-40s)"; state running 2 "$last"
        tmp_tar=$(mktemp /tmp/reims-vgpu.XXXXXX.tar.gz)
        curl -fL --retry 3 "$url" -o "$tmp_tar" || { rm -f "$tmp_tar"; return 1; }
    fi

    if [[ -n "$expected_sha" ]]; then
        local actual_sha
        actual_sha=$(sha256sum "$tmp_tar" | awk '{print $1}')
        if [[ "$actual_sha" != "$expected_sha" ]]; then
            (( cleanup_tar )) && rm -f "$tmp_tar"
            fail "SHA256 mismatch for ${asset_name}: expected ${expected_sha}, got ${actual_sha}"
        fi
        echo "Verified SHA256 (${asset_name}): ${actual_sha}"
    fi

    # Stage into a fresh versioned directory so any currently running older QEMU stays undisturbed.
    local stage_dir="${opt_dir}.tmp.$$"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir" "$HOME/.local/opt" "$HOME/.local/bin" "$HOME/.local/share/reims-ctl/qemu"
    if ! tar -xzf "$tmp_tar" -C "$stage_dir" --strip-components=1; then
        rm -rf "$stage_dir"
        (( cleanup_tar )) && rm -f "$tmp_tar"
        return 1
    fi
    (( cleanup_tar )) && rm -f "$tmp_tar"

    install_qemu_wrapper "$stage_dir/qemu/bin/qemu-system-x86_64"
    install_reims_util_wrapper "$stage_dir/bin/reims-util"

    rm -rf "$opt_dir"
    mv "$stage_dir" "$opt_dir"

    # Atomically repoint active symlinks to the newly staged versioned install.
    ln -sfn "$opt_dir" "$HOME/.local/opt/reims-vgpu"
    for b in reims-ctl reims-restore reims-util; do
        [[ -x "$opt_dir/bin/$b" ]] && ln -sfn "$opt_dir/bin/$b" "$HOME/.local/bin/$b"
    done
    if [[ -d "$opt_dir/qemu" ]]; then
        ln -sfn "$opt_dir/qemu" "$HOME/.local/share/reims-ctl/qemu/current"
    fi

    configure_host_tuning
    reims_ctl >/dev/null
}

if ! install_prebuilt_reims; then
    setup_sudo_shim
    step=2; last="Downloading Reims source"; state running 2 "$last"
    if [[ ! -d $checkout/.git ]]; then
        rm -rf -- "$checkout"
        git init -q "$checkout"
        git -C "$checkout" remote add origin "$repo"
    fi
    git -C "$checkout" fetch --depth 1 origin "$ref"
    git -C "$checkout" checkout -q --detach FETCH_HEAD

    step=3; last="Building Reims and QEMU from source (20 to 60 minutes)"; state running 3 "$last"
    "$checkout/scripts/install-ctl.sh" --yes
    configure_host_tuning
fi

reims_ctl >/dev/null || fail "Reims's installer finished, but reims-ctl is not there."
state done 3 "Reims is installed"
echo "Done: $(reims_ctl) ($("$(reims_ctl)" --version 2>/dev/null || true))"
