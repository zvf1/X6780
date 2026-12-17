#!/usr/bin/env bash
# install.sh -- Clevo fan/keyboard control for X6780 (Arch/EndeavourOS)
# Usage: curl -fsSL https://raw.githubusercontent.com/zvf1/X6780/main/arch/eosinstall.sh | bash
set -euo pipefail

# ---- Colour helpers ----
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[*]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
die()   { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }
ok()    { echo -e "${GREEN}[✓]${NC} $*"; }

# ---- Constants ----
REPO_RAW="https://raw.githubusercontent.com/zvf1/X6780/main"
DRIVERS_REPO="https://github.com/zvf1/tuxedo-drivers"
UPSTREAM_RAW="https://raw.githubusercontent.com/tuxedocomputers/tuxedo-drivers/main"
INSTALL_DIR="/opt/clevo-fancontrol"
SCRIPT="$INSTALL_DIR/lzhwctrl.py"
SUDOERS_FILE="/etc/sudoers.d/clevo-fancontrol"
DRIVERS_SRC="/usr/src/tuxedo-drivers"
REBUILD_BIN="/usr/local/bin/tuxedo-drivers-rebuild"
HOOK_DIR="/etc/pacman.d/hooks"
HOOK_FILE="$HOOK_DIR/tuxedo-drivers.hook"

# ---- Detect the real user ----
# $USER is preserved even in a `curl | bash` pipe; $SUDO_USER would only be
# set if the entire script was invoked with sudo, which we don't want.
REAL_USER="${SUDO_USER:-$USER}"
[[ -z "$REAL_USER" ]] && die "Could not determine the real username."
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
[[ -z "$REAL_HOME" ]] && die "Could not determine home directory for $REAL_USER."

# ---- Sanity checks ----
[[ "$(id -u)" -eq 0 ]] && die \
  "Do not run this script as root. Run it as your normal user; it will call sudo internally."

command -v sudo  >/dev/null 2>&1 || die "sudo is required but not installed."
command -v pacman >/dev/null 2>&1 || die "This installer is for Arch-based systems (pacman required)."

echo ""
echo "  Clevo X6780 fan/keyboard control -- installer"
echo "  Fan control script : $INSTALL_DIR"
echo "  Tuxedo drivers src : $DRIVERS_SRC"
echo "  User               : $REAL_USER"
echo ""

# ---- 1. Detect kernel headers package ----
KERNEL=$(uname -r)
if   [[ "$KERNEL" == *lts*      ]]; then HEADERS_PKG="linux-lts-headers"
elif [[ "$KERNEL" == *zen*      ]]; then HEADERS_PKG="linux-zen-headers"
elif [[ "$KERNEL" == *hardened* ]]; then HEADERS_PKG="linux-hardened-headers"
elif [[ "$KERNEL" == *rt-lts*   ]]; then HEADERS_PKG="linux-rt-lts-headers"
elif [[ "$KERNEL" == *rt*       ]]; then HEADERS_PKG="linux-rt-headers"
else                                      HEADERS_PKG="linux-headers"
fi
info "Detected kernel $KERNEL → headers package: $HEADERS_PKG"

# ---- 2. Pacman dependencies ----
info "Installing pacman dependencies..."
DEPS=(git base-devel "$HEADERS_PKG" python python-pillow python-pystray tk cpupower)
MISSING=()
for pkg in "${DEPS[@]}"; do
    pacman -Qi "$pkg" &>/dev/null || MISSING+=("$pkg")
done

if [[ ${#MISSING[@]} -gt 0 ]]; then
    info "Installing: ${MISSING[*]}"
    sudo pacman -S --needed --noconfirm "${MISSING[@]}"
else
    ok "All pacman dependencies already installed."
fi

# ---- 3. Clone tuxedo-drivers ----
info "Cloning tuxedo-drivers from $DRIVERS_REPO ..."
if [[ -d "$DRIVERS_SRC/.git" ]]; then
    warn "$DRIVERS_SRC already exists -- pulling latest..."
    # Discard any locally ported sources (the rebuild script re-ports if still needed)
    sudo git -C "$DRIVERS_SRC" checkout -- .
    sudo git -C "$DRIVERS_SRC" pull --ff-only
else
    sudo git clone --depth=1 "$DRIVERS_REPO" "$DRIVERS_SRC"
fi

# ---- 4. Rebuild script + pacman hook, then build for the installed kernel(s) ----
#
# IMPORTANT design note: the rebuild script must NOT use `uname -r`.
# During `pacman -Syu` the *running* kernel's /usr/lib/modules/<ver> directory is
# already deleted (the new kernel replaced it), so building against `uname -r`
# fails with "No such file: .../build/.config". Instead the script walks every
# kernel directory under /usr/lib/modules that has headers installed and builds
# for each of them. It therefore works both from the pacman hook (new kernel not
# yet booted) and when run by hand after a reboot.
info "Installing rebuild script and pacman hook..."

sudo install -dm755 "$HOOK_DIR"

sudo tee "$REBUILD_BIN" > /dev/null << 'EOF'
#!/usr/bin/bash
# tuxedo-drivers-rebuild -- build + install tuxedo-drivers for every installed
# kernel that has headers. Safe to run any time: sudo tuxedo-drivers-rebuild
set -uo pipefail

DRIVERS_SRC="/usr/src/tuxedo-drivers"
UPSTREAM_RAW="https://raw.githubusercontent.com/tuxedocomputers/tuxedo-drivers/main"
PATCH_FILES=(src/clevo_acpi.c src/tuxedo_tuxi/tuxi_acpi.c src/gxtp7380/gxtp7380.c)

log() { echo "[tuxedo-drivers] $*"; }

[[ -d "$DRIVERS_SRC" ]] || { log "$DRIVERS_SRC missing -- nothing to do."; exit 0; }

# Linux >= 6.10 removed struct acpi_driver; the sources must use platform_driver.
# Only fetch upstream's ported files if the tree doesn't already have them.
needs_port() {
    local f
    for f in "${PATCH_FILES[@]}"; do
        grep -q "platform_driver" "$DRIVERS_SRC/$f" 2>/dev/null || return 0
    done
    return 1
}

port_sources() {
    local f tmp
    for f in "${PATCH_FILES[@]}"; do
        tmp=$(mktemp)
        if curl -fsSL "$UPSTREAM_RAW/$f" -o "$tmp" && [[ -s "$tmp" ]]; then
            install -m644 "$tmp" "$DRIVERS_SRC/$f"
        else
            log "WARNING: could not download $f from upstream."
        fi
        rm -f "$tmp"
    done
}

seed_autoconf() {
    local kb="$1" arch
    [[ -s "$kb/include/generated/autoconf.h" ]] && return 0
    log "Seeding autoconf.h from .config..."
    for arch in arm arm64 loongarch mips powerpc riscv s390 sparc x86; do
        mkdir -p "$kb/arch/$arch/crypto"
        touch "$kb/arch/$arch/crypto/Kconfig"
    done
    mkdir -p "$kb/include/generated" "$kb/include/config"
    grep "^CONFIG_" "$kb/.config" | grep -v "^CONFIG_CC_VERSION_TEXT" | \
    while IFS="=" read -r key val; do
        if [ "$val" = "y" ] || [ "$val" = "m" ]; then
            echo "#define $key 1"
        elif [ -n "$val" ]; then
            echo "#define $key $val"
        fi
    done > "$kb/include/generated/autoconf.h"
    grep "^CONFIG_" "$kb/.config" | grep -v "^CONFIG_CC_VERSION_TEXT" \
        > "$kb/include/config/auto.conf"
    touch "$kb/include/config/auto.conf.cmd"
}

clean_tree() {
    find "$DRIVERS_SRC" -type f \( -name '*.o' -o -name '*.ko' -o -name '*.mod' \
        -o -name '*.mod.c' -o -name '.*.cmd' -o -name 'Module.symvers' \
        -o -name 'modules.order' \) -delete 2>/dev/null || true
}

version_ge_6_10() {   # $1 = kernel release string
    local major minor
    major=${1%%.*}; minor=${1#*.}; minor=${minor%%.*}
    [[ "$major" -gt 6 ]] || { [[ "$major" -eq 6 ]] && [[ "$minor" -ge 10 ]]; }
}

built=0; failed=0
for moddir in /usr/lib/modules/*/; do
    kver=$(basename "$moddir")
    kb="$moddir/build"
    if [[ ! -f "$kb/Makefile" || ! -f "$kb/.config" ]]; then
        log "Skipping $kver (no kernel headers installed)."
        continue
    fi

    log "Rebuilding for kernel $kver..."
    if version_ge_6_10 "$kver" && needs_port; then
        log "Sources still use the removed acpi_driver API -- porting from upstream..."
        port_sources
    fi

    seed_autoconf "$kb"
    clean_tree
    if make -C "$kb" M="$DRIVERS_SRC" -j"$(nproc)" modules \
       && make -C "$kb" M="$DRIVERS_SRC" modules_install \
       && depmod -a "$kver"; then
        log "OK: $kver"
        built=$((built + 1))
    else
        log "FAILED: $kver"
        failed=$((failed + 1))
    fi
done

clean_tree
log "Done. built=$built failed=$failed"
[[ "$failed" -eq 0 ]]
EOF
sudo chmod 755 "$REBUILD_BIN"

# Trigger on kernel AND header packages: the build tree only exists once the
# headers are installed. PostTransaction runs after the whole transaction, so
# kernel + headers upgraded together are both in place by then.
sudo tee "$HOOK_FILE" > /dev/null << 'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = linux
Target = linux-headers
Target = linux-lts
Target = linux-lts-headers
Target = linux-zen
Target = linux-zen-headers
Target = linux-hardened
Target = linux-hardened-headers
Target = linux-rt
Target = linux-rt-headers
Target = linux-rt-lts
Target = linux-rt-lts-headers

[Action]
Description = Rebuilding tuxedo-drivers for installed kernels...
When = PostTransaction
Exec = /usr/local/bin/tuxedo-drivers-rebuild
EOF

ok "Pacman hook installed -- tuxedo-drivers will rebuild automatically after kernel upgrades."

info "Building tuxedo-drivers (this takes a moment)..."
sudo "$REBUILD_BIN" || die "tuxedo-drivers build failed -- see output above."
ok "tuxedo-drivers built and installed."

# ---- 5. Modprobe tuxedo modules now ----
# If the running kernel was just replaced by an update (modules dir gone), the
# new modules can only load after a reboot.
# clevo_wmi is required to expose white:kbd_backlight on the X6780.
# tuxedo_keyboard pulls in clevo_acpi and tuxedo_io automatically.
if [[ -d "/usr/lib/modules/$(uname -r)" ]]; then
    for mod in tuxedo_keyboard clevo_wmi; do
        if ! lsmod | grep -q "^$mod"; then
            info "Loading $mod module..."
            sudo modprobe "$mod" || warn "modprobe $mod failed -- may need a reboot."
        fi
    done

    if [[ -d /sys/class/leds/white:kbd_backlight ]]; then
        ok "Keyboard backlight device is present (/sys/class/leds/white:kbd_backlight)"
    else
        warn "Keyboard backlight device not yet visible -- a reboot may be needed."
    fi
else
    warn "Running kernel $(uname -r) was replaced by a system update."
    warn "Drivers are built for the new kernel -- reboot to start using them."
fi

# ---- 7. Disable TCC daemon ----
info "Stopping and disabling tccd (TCC daemon) ..."
if systemctl is-active --quiet tccd 2>/dev/null; then
    sudo systemctl disable --now tccd
    ok "tccd disabled."
elif systemctl list-unit-files tccd.service &>/dev/null 2>&1; then
    sudo systemctl disable tccd 2>/dev/null || true
    ok "tccd was not running but has been disabled."
else
    warn "tccd service not found -- nothing to disable (safe to ignore)."
fi

# ---- 7b. Disable ACPI active fan cooling ----
# The kernel ACPI thermal framework independently activates fan cooling devices
# when CPU temps cross DSDT-defined trip points (typically ~45-55 C on the P65/P67).
# This causes brief 100% fan bursts that fight with lzhwctrl.py, producing an
# audible rev-up/rev-down cycle. Disabling ACPI active cooling hands full fan
# authority to lzhwctrl.py.
#
# We do this two ways:
#   1. Kernel parameter thermal.act=-1 (persistent across reboots)
#   2. Runtime sysfs disable (takes effect immediately without a reboot)

CMDLINE_FILE="/etc/kernel/cmdline"
PARAM="thermal.act=-1"

info "Disabling ACPI active fan cooling (thermal.act=-1)..."

# Persist via /etc/kernel/cmdline (used by mkinitcpio/booster/dracut on Arch)
if [[ -f "$CMDLINE_FILE" ]]; then
    if ! grep -q "$PARAM" "$CMDLINE_FILE"; then
        sudo sed -i "s/$/ $PARAM/" "$CMDLINE_FILE"
        ok "Added $PARAM to $CMDLINE_FILE"
    else
        ok "$PARAM already in $CMDLINE_FILE"
    fi
else
    warn "$CMDLINE_FILE not found -- you may need to add $PARAM to your bootloader manually."
    warn "For systemd-boot: add it to /boot/loader/entries/*.conf on the 'options' line."
    warn "For GRUB: add it to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub and run grub-mkconfig."
fi

# Also disable at runtime right now (no reboot needed for current session)
_disabled=0
for d in /sys/class/thermal/cooling_device*; do
    _type=$(cat "$d/type" 2>/dev/null || true)
    if [[ "$_type" == "Fan" ]]; then
        echo 0 | sudo tee "$d/cur_state" > /dev/null 2>&1 && ((_disabled++)) || true
    fi
done
if [[ $_disabled -gt 0 ]]; then
    ok "Disabled $_disabled ACPI Fan cooling device(s) for current session."
else
    warn "No ACPI Fan cooling devices found in sysfs (may already be inactive or named differently)."
    warn "The kernel parameter will take effect after the next reboot regardless."
fi

# ---- 8. Deploy fan control script ----
info "Creating install directory $INSTALL_DIR ..."
sudo mkdir -p "$INSTALL_DIR"

info "Downloading lzhwctrl.py ..."
sudo curl -fsSL "$REPO_RAW/lzhwctrl.py" -o "$SCRIPT"
sudo chmod 755 "$SCRIPT"

info "Downloading icon ..."
sudo curl -fsSL "$REPO_RAW/lzhwctrl.ico" -o "$INSTALL_DIR/lzhwctrl.ico"

ok "Fan control script installed to $INSTALL_DIR"

# ---- 8b. Install EC reset shutdown service ----
# Ensures the EC fan control is reset to auto on every reboot/shutdown,
# even if the GUI process is already dead. Without this, warm reboots
# inherit the EC software fan control state, causing the fan revving issue.
SHUTDOWN_SVC="clevo-ec-reset.service"
SHUTDOWN_SVC_SRC="$(dirname "$0")/$SHUTDOWN_SVC"
SHUTDOWN_SVC_DST="/etc/systemd/system/$SHUTDOWN_SVC"

info "Installing EC reset shutdown service..."
if [[ -f "$SHUTDOWN_SVC_SRC" ]]; then
    sudo cp "$SHUTDOWN_SVC_SRC" "$SHUTDOWN_SVC_DST"
    sudo systemctl daemon-reload
    sudo systemctl enable "$SHUTDOWN_SVC"
    ok "EC reset shutdown service installed and enabled."
else
    # Inline the service file if not found next to the install script
    sudo tee "$SHUTDOWN_SVC_DST" > /dev/null << 'SVCEOF'
[Unit]
Description=Reset Clevo EC fan control to auto on shutdown/reboot
DefaultDependencies=no
Before=shutdown.target reboot.target halt.target
RequiresMountsFor=/opt/clevo-fancontrol

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStop=/opt/clevo-fancontrol/lzhwctrl.py --ec-helper reset
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
SVCEOF
    sudo systemctl daemon-reload
    sudo systemctl enable "$SHUTDOWN_SVC"
    ok "EC reset shutdown service installed (inline) and enabled."
fi

# ---- 9. Sudoers rule ----
info "Writing sudoers rule (scoped to $SCRIPT --ec-helper only) ..."
SUDOERS_CONTENT="$REAL_USER ALL=(root) NOPASSWD: $SCRIPT --ec-helper *"
SUDOERS_TMP="$(mktemp)"
echo "$SUDOERS_CONTENT" > "$SUDOERS_TMP"

if sudo visudo -c -f "$SUDOERS_TMP" &>/dev/null; then
    sudo install -m 0440 "$SUDOERS_TMP" "$SUDOERS_FILE"
    ok "Sudoers rule written to $SUDOERS_FILE"
else
    rm -f "$SUDOERS_TMP"
    die "visudo syntax check failed -- sudoers rule was NOT written."
fi
rm -f "$SUDOERS_TMP"

# ---- 10. XDG autostart entry ----
info "Writing autostart entry ..."
AUTOSTART_DIR="$REAL_HOME/.config/autostart"
mkdir -p "$AUTOSTART_DIR"
cat > "$AUTOSTART_DIR/clevo-fancontrol.desktop" << EOF
[Desktop Entry]
Type=Application
Name=Clevo Fan Control
Comment=Fan and keyboard backlight control for Clevo X6780
Exec=$SCRIPT
Icon=$INSTALL_DIR/lzhwctrl.ico
Terminal=false
X-GNOME-Autostart-enabled=true
EOF
ok "Autostart entry written to $AUTOSTART_DIR/clevo-fancontrol.desktop"

# ---- 11. Verify install ----
HELPER_OUT=$(sudo -n "$SCRIPT" --ec-helper 2>&1 || true)
if [[ -f "$SCRIPT" ]] && echo "$HELPER_OUT" | grep -q "ec-helper"; then
    ok "Privileged helper is reachable via sudo."
else
    warn "Could not confirm helper path -- check the sudoers rule manually:"
    warn "  sudo -n $SCRIPT --ec-helper"
fi

# ---- Done ----
echo ""
echo -e "${GREEN}Installation complete.${NC}"
echo ""
echo "  To test fan control:"
echo "    sudo -n $SCRIPT --ec-helper set 1 255   # CPU fan 100%"
echo "    sudo -n $SCRIPT --ec-helper reset        # return to EC auto"
echo ""
echo "  To launch now:"
echo "    $SCRIPT &"
echo ""
echo "  The tray icon will autostart on next login."
echo "  tuxedo-drivers will rebuild automatically after kernel upgrades."
echo ""
