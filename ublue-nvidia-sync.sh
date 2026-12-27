#!/usr/bin/bash
# Updates Fedora and NVIDIA together using the signed Universal Blue drivers.
# Usage: sudo ./ublue-nvidia-sync.sh             install or update everything
#        sudo ./ublue-nvidia-sync.sh --restore   go back to the RPM Fusion NVIDIA driver
#        --auto                                used by the daily timer: no questions,
#                                               skips when someone is logged in,
#                                               notifies when a reboot is needed or on failure
#        --notice                              used by /etc/xdg/autostart at desktop login: shows the
#                                               notification an unattended run left behind
#        --version                             print the version and exit (no sudo needed)
# For Fedora Workstation on x86_64 with Secure Boot, DNF5 (Fedora 41+) and an NVIDIA GPU
# supported by the open kernel modules (GTX 16xx, RTX 20xx and newer).
# On CachyOS it runs the official CachyOS Easy Anti-Cheat setup (eac-setup) instead.
# Run with sudo. Reboot manually once the update has finished.
# Based on the original script by AmilieFOSS (https://fixupx.com/AmilieFOSS), with sincere thanks.
# Hardened rewrite: fixes /boot exhaustion, the pending-reboot dead end, unattended
# --allowerasing, half-switched failure states; adds sigstore image verification,
# a pinned negativo17 GPG key, failure notifications and old-kernel pruning.

set -euo pipefail
set -E
shopt -s nullglob
export LC_ALL=C

# Released version. Bumped with every CHANGELOG release; tests.sh checks the two match.
version=0.3.1

# These are needed by error() and the ERR trap, so they come first.
auto=no
opt=""
notice_only=no
state=/var/lib/ublue-nvidia-sync
installed_script=/usr/local/sbin/ublue-nvidia-sync
# The installed path as the filesystem really spells it. On some layouts /usr/local/sbin is
# a link to /usr/local/bin, so comparing $0 (always readlink -f'd) against the literal
# path never matches and the script tries to install the file onto itself.
installed_real=$(readlink -f "$installed_script" 2>/dev/null || echo "$installed_script")
# shellcheck disable=SC2100  # not arithmetic, a hyphenated unit name
unit=ublue-nvidia-sync-update

error() {
    echo "Error: $*" >&2
    # In timer mode a failure must not be silent (journalctl alone is not read).
    # notify_users is not defined yet during the earliest checks.
    if [ "$auto" = yes ] && declare -F notify_users >/dev/null; then
        notify_users "uBlue NVIDIA Sync update failed" "$* Run it by hand: sudo $installed_script" failure
    fi
    exit 1
}

# Parse the options before any system checks so that timer-mode failures
# (missing podman, wrong DNF version, no NVIDIA GPU) notify instead of failing
# silently every day. --restore is dispatched later, after the functions it
# calls are defined.
case "${1:-}" in
    "") ;;
    --restore) opt=--restore ;;
    --auto) auto=yes ;;
    --notice) notice_only=yes ;;
    --version) echo "ublue-nvidia-sync $version"; exit 0 ;;
    *) error "Unknown option '$1'. Run without options to install or update, --restore to go back to RPM Fusion, or --version." ;;
esac

# --notice: started from /etc/xdg/autostart at desktop login, as the logged-in user, so no
# root, no lock and nothing else. Shows the notice an unattended run left behind, once per
# user: the per-user stamp records that this exact notice file was already shown.
# Notices live one per kind ($state/notice.<kind>: failure, reboot, info) so that a
# failure can never overwrite a reboot that is still pending. Each has its own stamp.
if [ "$notice_only" = yes ]; then
    cache=${XDG_CACHE_HOME:-$HOME/.cache}
    command -v notify-send >/dev/null || exit 0
    for kind in failure reboot info; do
        notice=$state/notice.$kind
        stamp=$cache/ublue-nvidia-sync.seen.$kind
        [ -s "$notice" ] && [ -r "$notice" ] && [ "$notice" -nt "$stamp" ] || continue
        # The reboot this notice asked for has happened (the loaded module is the one on
        # disk): nothing to show. Inlined: the functions below are not defined yet.
        if [ "$kind" = reboot ]; then
            loaded=$(cat /sys/module/nvidia/version 2>/dev/null || true)
            [ -n "$loaded" ] && [ "$loaded" = "$(modinfo -F version nvidia 2>/dev/null || true)" ] && continue
        fi
        # An informational notice no longer matters after a week.
        [ "$kind" != info ] || [ -z "$(find "$notice" -mtime +7 2>/dev/null)" ] || continue
        mkdir -p "$cache" 2>/dev/null || exit 0
        # A stamp that cannot be written must not stop the other kinds from being shown.
        notify-send -u critical -a "uBlue NVIDIA Sync" "$(sed -n 1p "$notice")" "$(sed -n 2p "$notice")" && { touch "$stamp" 2>/dev/null || true; }
    done
    exit 0
fi

# Unexpected failures (set -e exits) also notify in timer mode. With set -E the trap
# also fires inside command substitutions; $$ stays the parent PID while BASHPID
# changes, so the subshell case just exits and lets the parent notify once.
on_error() {
    local rc=$?
    [ "$$" = "$BASHPID" ] || exit "$rc"
    if [ "$auto" = yes ] && declare -F notify_users >/dev/null; then
        notify_users "uBlue NVIDIA Sync update failed" "Unexpected failure (exit $rc). Run it by hand: sudo $installed_script" failure
    fi
    exit "$rc"
}
trap on_error ERR

if [ "$EUID" -ne 0 ]; then
    error "Please run this script with sudo."
fi

if [ "$(uname -m)" != "x86_64" ]; then
    error "This script is only for x86_64 Fedora, it is not intended for ARM. Running on Apple Silicon? Try Aurora Linux."
fi

# Prevent two updates running at the same time.
mkdir -p /run/lock
exec 9>/run/lock/ublue-nvidia-update.lock
flock -n 9 || error "An update is already running."
# First line of every run, so a terminal or the journal shows which version did the work.
echo "ublue-nvidia-sync $version"

repo_override=/etc/dnf/repos.override.d/80-ublue-nvidia-sync.repo
cosign_key=/etc/pki/containers/ublue-cosign.pub
cosign_url=https://raw.githubusercontent.com/ublue-os/main/main/cosign.pub
# Pinned 2026-12-12 from the published Universal Blue image trust root.
cosign_sha256=af78ecfda6eb21c35195af3739341715e9cfc3f2f5911dd9c10b0670547bf6e8
registries_d=/etc/containers/registries.d/ublue-os.yaml
nvidia_repo_key=/etc/pki/rpm-gpg/RPM-GPG-KEY-negativo17
nvidia_repo_key_url=https://negativo17.org/repos/RPM-GPG-KEY-slaanesh
# Pinned 2026-12-12; fingerprint cross-checked against the published list at
# https://github.com/negativo17/gpg-keys (current key 2024-09-01) and secureblue's pin.
nvidia_repo_key_sha256=cd037a2d00bd3126e808d53921e28ca7bafabc1834abd675d4ad4b5b4d850f49
nvidia_repo_key_fpr=0C5D0F470484AE2FC40A9B6597F3008993E8909B
# Packages tied to one kernel version. Not kernel*: that would also hold back kernel-headers
# and kernel-tools, which do not need to arrive together with a driver.
kernel_packages=kernel,kernel-core,kernel-modules,kernel-modules-core,kernel-modules-extra,kernel-devel,kernel-devel-matched

# CachyOS ships its own signed EAC kernel with NVIDIA modules and a setup tool, so hand over to it.
# shellcheck disable=SC1091  # /etc/os-release always exists on supported systems
distro=$(. /etc/os-release && echo "${ID:-} ${ID_LIKE:-}")
if [[ " $distro " == *" cachyos "* ]] || { command -v pacman >/dev/null && [ -f /etc/pacman.d/cachyos-mirrorlist ]; }; then
    [ "${1:-}" = "" ] || error "Option '$1' is for Fedora only. On CachyOS run without options."
    echo "CachyOS detected, using the official CachyOS Easy Anti-Cheat setup (eac-setup)."
    echo "Guide: https://wiki.cachyos.org/configuration/easy_anti_cheat/"
    # eac-setup needs cachyos-settings 1.4.4 or newer, and Arch only supports full upgrades.
    pacman -Syu --needed cachyos-settings
    eac-setup
    echo "When Secure Boot is on, start a gaming session with: sudo eac-setup boot"
    exit 0
fi
command -v dnf >/dev/null || error "Only Fedora and CachyOS are supported, see https://deandark.me/FortniteOnLinux/#other-distros"
command -v podman >/dev/null || error "podman is missing, install it with: dnf install podman"

# repos.override.d and `dnf do` are DNF5-only features (Fedora 41+); assert instead of
# failing half-way through an update on DNF4.
dnf_version=$(dnf --version 2>/dev/null | head -1 || true)
[[ "$dnf_version" =~ (^|[[:space:]])5\. ]] || error "This script needs DNF5 (Fedora 41+), found: ${dnf_version:-none}"

# PCI vendor 0x10de is NVIDIA, class 0x03xxxx is a display controller.
nvidia_gpu=no
for dev in /sys/bus/pci/devices/*; do
    [ "$(cat "$dev/vendor" 2>/dev/null)" = 0x10de ] && [[ "$(cat "$dev/class")" == 0x03* ]] && nvidia_gpu=yes
done
[ "$nvidia_gpu" = yes ] || error "No NVIDIA GPU found. AMD and Intel GPUs do not need this script, see https://deandark.me/FortniteOnLinux/#amd"

# Shown at the desk (persist_notice=no): live, not stored for later.
persist_notice=yes

# Desktop notification for everyone logged in, used by the timer.
# $3 (optional) names the kind kept on disk: "failure", "reboot" or "info".
notify_users() {
    local uid user
    # A timer run only happens with nobody logged in, so this notification reaches an
    # empty room. Keep it on disk: it is shown once per user at the next desktop login
    # (autostart entry) and at the next run that finds someone logged in.
    if [ "$auto" = yes ] && [ "$persist_notice" = yes ]; then
        mkdir -p "$state"
        printf '%s\n%s\n' "$1" "$2" > "$state/notice.${3:-info}"
        # Readable by the users who will be shown it, whatever the root umask is.
        chmod 755 "$state"; chmod 644 "$state"/notice.*
    fi
    command -v notify-send >/dev/null || return 0
    while read -r uid user _; do
        [ -S "/run/user/$uid/bus" ] || continue
        runuser -u "$user" -- env DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
            notify-send -u critical -a "uBlue NVIDIA Sync" "$1" "$2" || true
    done < <(loginctl list-users --no-legend)
}

# True once the loaded NVIDIA module is the one on disk, i.e. the reboot a notice asked
# for has happened.
notice_reboot_done() {
    local loaded on_disk
    loaded=$(cat /sys/module/nvidia/version 2>/dev/null || true)
    on_disk=$(modinfo -F version nvidia 2>/dev/null || true)
    [ -n "$loaded" ] && [ "$loaded" = "$on_disk" ]
}

# A successful run retires a failure notice from an earlier night. Nothing else: a
# "reboot needed" notice stays until the reboot (see notice_reboot_done), and an
# informational one until it is a week old.
clear_failure_notice() {
    rm -f "$state/notice.failure"
    return 0
}

# Show the notifications left by unattended runs. Always echoed: a by-hand run over SSH,
# or a session without a notification daemon, must not lose them unseen. Every logged-in
# user gets them through the same --notice path as the desktop login, so the per-user
# stamp makes each one exactly once per user however many times this runs.
flush_notice() {
    # Formats up to 0.2.4: one two- or three-line file with no kind in its name.
    rm -f "$state/notice"
    local kind notice uid user home
    for kind in failure reboot info; do
        notice=$state/notice.$kind
        [ -s "$notice" ] || continue
        if [ "$kind" = reboot ] && notice_reboot_done; then
            rm -f "$notice"
            continue
        fi
        if [ "$kind" = info ] && [ -n "$(find "$notice" -mtime +7 2>/dev/null)" ]; then
            rm -f "$notice"
            continue
        fi
        echo "Notice from the last unattended run: $(sed -n 1p "$notice"). $(sed -n 2p "$notice")"
    done
    while read -r uid user _; do
        # A lookup that fails (an account removed while its session lingers) is "no home".
        home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)
        [ -n "$home" ] && [ -S "/run/user/$uid/bus" ] || continue
        # XDG_CACHE_HOME is cleared: the stamp must land in the user's cache, not root's.
        # On a first install the installed copy does not exist yet (or is the old one);
        # the login entry will show the notice later.
        [ -x "$installed_script" ] || continue
        runuser -u "$user" -- env HOME="$home" XDG_CACHE_HOME= DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
            "$installed_script" --notice || true
    done < <(loginctl list-users --no-legend)
}

# Asks the firmware to trust a key on the next boot, with a one-time password.
request_enrollment() {
    local hash_file
    hash_file=$(mktemp)
    mokutil --generate-hash="$2" > "$hash_file"
    mokutil --import "$1" --hash-file "$hash_file" || { rm -f "$hash_file"; error "Could not request the key enrollment."; }
    rm -f "$hash_file"
}

confirm() {
    local answer
    [ "$auto" = no ] || error "$1 Needs an answer, run it by hand: sudo $installed_script"
    # Without a terminal the answer is no.
    read -rp "$1 [y/N] " answer < /dev/tty || answer=
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || error "Canceled. Nothing from the driver update was changed; anything the run printed before this point stands."
}

# In timer mode, never swap kernel modules and userspace libraries under a live session:
# unloaded modules (uvm, modeset, drm) could not load and new GPU processes would hit
# driver/library version mismatches. Defer to the next day instead. Per-session Seat
# lookup instead of column math: a session without a seat (SSH, linger) shifts the
# columns and would otherwise defer forever.
interactive_session() {
    local s seat cls
    while read -r s _; do
        # Only user sessions count: a GDM greeter session also sits on seat0
        # whenever nobody is logged in, and treating it as interactive would
        # defer unattended updates on every idle login screen.
        cls=$(loginctl show-session "$s" -p Class --value 2>/dev/null || true)
        [ "$cls" = user ] || continue
        seat=$(loginctl show-session "$s" -p Seat --value 2>/dev/null || true)
        if [ -n "$seat" ] && [ "$seat" != "-" ]; then
            return 0
        fi
    done < <(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}' || true)
    return 1
}

setup_automatic() {
    [ "$auto" = no ] || return 0
    # Only self-install from a regular file with a shebang. Under `curl | sudo bash` $0 is
    # "bash" and under `sudo bash <(curl ...)` it is a pipe fd: copying those would install
    # garbage as the update tool. Refuse instead of installing a broken timer.
    local self_source had_override=no
    [ -s "$repo_override" ] && had_override=yes
    self_source=$(readlink -f "$0" 2>/dev/null || true)
    if [ -n "$self_source" ] && [ -f "$self_source" ] && [ "$self_source" != "$installed_real" ]; then
        [ "$(head -c2 "$self_source" 2>/dev/null)" = '#!' ] \
            || error "Cannot self-install: '$0' is not a script file. Run it as: curl -o ublue-nvidia-sync.sh <url> && sudo ./ublue-nvidia-sync.sh"
        install -D -m 755 "$self_source" "$installed_script"
    fi
    [ -f "$installed_script" ] \
        || error "Cannot enable the daily timer: the script is not installed as $installed_script. Save it to a file and run: sudo ./ublue-nvidia-sync.sh"
    mkdir -p "${repo_override%/*}"
    printf '# Written by %s, removed by its --restore.\n[fedora]\nexcludepkgs=%s\n\n[updates*]\nexcludepkgs=%s\n\n# Keeps RPM Fusion from mixing its NVIDIA packages into the Universal Blue driver.\n[rpmfusion-nonfree*]\nexcludepkgs=*nvidia*\n' \
        "$installed_script" "$kernel_packages" "$kernel_packages" > "$repo_override"
    cat > "/etc/systemd/system/$unit.service" <<EOF
[Unit]
Description=Update Fedora, the kernel and the Universal Blue NVIDIA driver
Wants=network-online.target
After=network-online.target
ConditionACPower=true

[Service]
Type=oneshot
ExecStart=$installed_script --auto
TimeoutStartSec=2h
Nice=10
IOSchedulingClass=idle
EOF
    # Show a notice left by an unattended run at the next desktop login, once per user.
    # The notice file is compared against a per-user stamp so it is shown exactly once.
    # Runs the installed script as the logged-in user with --notice (no shell one-liner:
    # a desktop Entry Exec only accepts double-quoted strings, so this stays a plain path).
    mkdir -p /etc/xdg/autostart
    cat > /etc/xdg/autostart/ublue-nvidia-sync-notice.desktop <<EOF
[Desktop Entry]
Type=Application
Name=uBlue NVIDIA Sync notice
Comment=Shows the result of the last unattended NVIDIA/kernel update
X-GNOME-Autostart-enabled=true
Exec=$installed_script --notice
EOF
    cat > "/etc/systemd/system/$unit.timer" <<EOF
[Unit]
Description=Daily update of Fedora and the Universal Blue NVIDIA driver

[Timer]
OnCalendar=daily
RandomizedDelaySec=2h
Persistent=true

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$unit.timer"
    echo "Automatic daily updates are on, logs: journalctl -u $unit"
    # The exclusion is the one change here that affects other tools, so it is announced
    # once, on the run that creates it, and not on every later run.
    [ "$had_override" = yes ] || echo "Kernel updates are now excluded from dnf and the software store (Discover, GNOME Software).
Kernels arrive only through this script, together with their NVIDIA driver."
}

# Install the pinned Universal Blue cosign key and make podman enforce the image signature
# for ghcr.io/ublue-os pulls (sigstore attachments, verified against the pinned key).
setup_image_verification() {
    mkdir -p "$state"
    if [ ! -f "$cosign_key" ]; then
        mkdir -p "${cosign_key%/*}"
        curl -fsSL -o "$cosign_key.tmp" "$cosign_url" || error "Could not download the Universal Blue cosign key."
        mv "$cosign_key.tmp" "$cosign_key"
        chmod 644 "$cosign_key"
    fi
    echo "$cosign_sha256  $cosign_key" | sha256sum -c --quiet \
        || error "The Universal Blue cosign key has the wrong checksum, delete $cosign_key and run again."
    cat > "$registries_d" <<EOF
# Written by $installed_script, removed by its --restore.
docker:
  ghcr.io/ublue-os:
    use-sigstore-attachments: true
EOF
    # Merge a sigstoreSigned entry into the podman policy. python3 is part of every Fedora
    # Workstation install. This must NOT fail open: the RPMs inside the image carry no GPG
    # signature of their own, so without this entry the image signature is never checked
    # and the userspace packages (including the setuid nvidia-modprobe) install unverified.
    # The module-signer check only covers kmod-nvidia. A failure here stops the run before
    # the pull; the policy backup is left in place for --restore.
    python3 - "$state/policy.json.bak" <<'PY'
import json, os, shutil, sys

backup = sys.argv[1]
path = "/etc/containers/policy.json"
entry = {
    "type": "sigstoreSigned",
    "keyPath": "/etc/pki/containers/ublue-cosign.pub",
    "signedIdentity": {"type": "matchRepository"},
}
os.makedirs(os.path.dirname(backup), exist_ok=True)
try:
    doc = json.load(open(path))
except FileNotFoundError:
    # No policy at all: start from the stock accept-anything default.
    doc = {"default": [{"type": "insecureAcceptAnything"}], "transports": {}}
except json.JSONDecodeError:
    # A corrupt policy must not be silently replaced by one that accepts anything.
    sys.exit("could not update the podman image policy: /etc/containers/policy.json is not valid JSON")
# Back up ONLY the pre-existing original, and only once: re-copying on every run
# would store the already-modified policy, so --restore would reinstate a policy
# that points at the key file it just deleted.
if not os.path.exists(backup):
    if os.path.exists(path):
        shutil.copy2(path, backup)
    else:
        with open(backup, "w") as f:
            json.dump(doc, f, indent=2)
transports = doc.setdefault("transports", {})
lst = transports.setdefault("docker", {}).setdefault("ghcr.io/ublue-os", [])
if not any(e.get("type") == "sigstoreSigned" and e.get("keyPath") == entry["keyPath"] for e in lst):
    lst.insert(0, entry)
# Atomic replace: a crash mid-write must not leave a truncated policy.json,
# which would break every podman pull on the machine.
tmp = path + ".fnil.new"
with open(tmp, "w") as f:
    json.dump(doc, f, indent=2)
os.chmod(tmp, 0o644)   # os.replace would otherwise take the mode from the umask
os.replace(tmp, path)
try:
    import subprocess
    subprocess.run(["restorecon", path], stderr=subprocess.DEVNULL)
except Exception:
    pass
PY
    echo "Universal Blue image signatures are now verified on pull."
}

# Install the pinned negativo17 signing key and set nvidia_gpgkey to its file:// URL
# for the ephemeral repository. Never fetch-and-trust a live key: a compromised host could
# serve a matching RPM + key pair. The pin is the defense. Sets a variable instead of
# printing, so error() inside this function exits the main shell, not a subshell.
setup_negativo17_key() {
    if [ ! -f "$nvidia_repo_key" ]; then
        local tmp fp
        tmp=$(mktemp)
        curl -fsSL -o "$tmp" "$nvidia_repo_key_url" || { rm -f "$tmp"; error "Could not download the negativo17 signing key."; }
        if command -v gpg >/dev/null; then
            fp=$(gpg --show-keys --with-colons "$tmp" 2>/dev/null | awk -F: '/^fpr/ {print $10; exit}' || true)
            [ "$fp" = "$nvidia_repo_key_fpr" ] || { rm -f "$tmp"; error "The negativo17 signing key has the wrong fingerprint."; }
        fi
        mkdir -p "${nvidia_repo_key%/*}"
        install -m 644 "$tmp" "$nvidia_repo_key"
        rm -f "$tmp"
    fi
    # Verify the installed copy every run, like the other pinned keys.
    echo "$nvidia_repo_key_sha256  $nvidia_repo_key" | sha256sum -c --quiet \
        || error "The negativo17 signing key has the wrong checksum, delete $nvidia_repo_key and run again."
    nvidia_gpgkey="file://$nvidia_repo_key"
}

remove_automatic() {
    systemctl disable --now "$unit.timer" 2>/dev/null || true
    rm -f "/etc/systemd/system/$unit.service" "/etc/systemd/system/$unit.timer" "$repo_override" "$installed_script"
    rm -f "$registries_d" "$cosign_key" "$nvidia_repo_key" /etc/xdg/autostart/ublue-nvidia-sync-notice.desktop
    # Restore the podman policy from the backup taken before the merge, then
    # ALWAYS run the surgical removal on the result: a backup written by the
    # old every-run copy logic already contains our entry, and restoring it
    # verbatim would leave a policy pointing at the key file deleted below.
    if [ -f "$state/policy.json.bak" ]; then
        cp "$state/policy.json.bak" /etc/containers/policy.json
    fi
    python3 - <<'PY' || true
import json, os
path = "/etc/containers/policy.json"
try:
    doc = json.load(open(path))
    # Mutate in place: blind nested assignment KeyErrors on a policy without
    # a "docker" transport, the exception gets swallowed by || true, and the
    # entry survives pointing at the key file deleted below.
    docker = doc.get("transports", {}).get("docker", {})
    lst = docker.get("ghcr.io/ublue-os", [])
    kept = [e for e in lst
            if not (e.get("type") == "sigstoreSigned" and e.get("keyPath") == "/etc/pki/containers/ublue-cosign.pub")]
    if kept != lst:
        if kept:
            docker["ghcr.io/ublue-os"] = kept
        else:
            # An empty list for a transport denies all pulls: remove the key.
            docker.pop("ghcr.io/ublue-os", None)
        tmp = path + ".fnil.new"
        with open(tmp, "w") as f:
            json.dump(doc, f, indent=2)
        os.chmod(tmp, 0o644)   # os.replace would otherwise take the mode from the umask
        os.replace(tmp, path)
        try:
            import subprocess
            subprocess.run(["restorecon", path], stderr=subprocess.DEVNULL)
        except Exception:
            pass
except Exception:
    pass
PY
    rm -rf "$state"
    systemctl daemon-reload
    podman rmi -f "ghcr.io/ublue-os/akmods-nvidia-open:main-$(rpm -E %fedora)" >/dev/null 2>&1 || true
}

# Remove kernels that are neither the running one nor the newest one. Belt and braces
# alongside installonly_limit=2: the kernel exclusion means normal updates never prune,
# so without this /boot fills up over time.
# GNOME Software turns the driver page's button into "Enable…" when the package's
# AppStream metadata carries GnomeSoftware::requires-akmods-key and the local
# /etc/pki/akmods cert is not enrolled in shim. This driver is signed with the uBlue MOK,
# so that prompt is a false positive. Drop the metadata file after the transaction; the
# nvidia-driver RPM writes it back on its next update, which lands here again.
driver_metainfo_file=/usr/share/metainfo/com.nvidia.driver.metainfo.xml
hide_gs_driver_metainfo() {
    rm -f "$driver_metainfo_file"
}

prune_kernels() {
    local keep=("$old_kernel" "$new_kernel") k name pkgs=()
    local -a installed_versions=() good=()
    mapfile -t installed_versions < <(rpm -qa --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core | sort -V || true)
    # Also keep the newest installed kernel that has a working driver. The running kernel
    # may have none (booted into a build uBlue lags behind), and then it is worthless as a
    # fallback while the kernel that can actually run this GPU would otherwise be pruned.
    for k in "${installed_versions[@]}"; do
        [ "$(modinfo -k "$k" -F signer nvidia 2>/dev/null || true)" = "$expected_signer" ] && good=("$k")
    done
    keep+=("${good[@]}")
    # Never prune down to a single kernel: after a driver-only update (new kernel = running
    # kernel) the keep list is one kernel whose driver was just replaced and never booted.
    # Keep the newest other installed kernel as well. A new kernel that is not installed
    # yet (the /boot pre-flight runs before the transaction) counts as kept: the machine
    # will have it a minute later, and otherwise nothing would ever be pruned there.
    local kept=0
    for k in "${installed_versions[@]}"; do
        [[ " ${keep[*]} " == *" $k "* ]] && kept=$((kept + 1))
    done
    [ -z "${new_kernel:-}" ] || [[ " ${installed_versions[*]} " == *" $new_kernel "* ]] || kept=$((kept + 1))
    if [ "$kept" -lt 2 ]; then
        local extra=""
        for k in "${installed_versions[@]}"; do
            [[ " ${keep[*]} " == *" $k "* ]] || extra="$k"   # ascending: the last one is the newest
        done
        [ -z "$extra" ] || keep+=("$extra")
    fi
    for k in "${installed_versions[@]}"; do
        [[ " ${keep[*]} " == *" $k "* ]] && continue
        # Kernels newer than the running one belong to audit_newer_kernels, which decides
        # by origin and signature what may go. Pruning only ever removes older ones, so a
        # kernel the audit left alone on purpose (a Koji build, one the user declined to
        # remove) is not removed here as "old".
        [ "$(printf '%s\n' "$old_kernel" "$k" | sort -V | tail -1)" = "$old_kernel" ] || continue
        # Queue only packages that are actually installed: one missing name in a
        # `dnf remove` set aborts the whole removal and pruning never happens.
        for name in kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra kernel-devel; do
            rpm -q "$name-$k" >/dev/null 2>&1 && pkgs+=("$name-$k")
        done
    done
    [ "${#pkgs[@]}" -gt 0 ] || return 0
    echo "Removing old kernels to keep /boot healthy: ${pkgs[*]}"
    # clean_requirements_on_remove off: only the kernel's own packages go, not packages that
    # were pulled in as dependencies of a kernel-devel being removed.
    dnf -y --setopt=clean_requirements_on_remove=False remove "${pkgs[@]}" \
        || echo "Warning: could not remove old kernels, /boot may fill up over time." >&2
    return 0
}

# A Fedora kernel newer than the running one is only usable with a Universal Blue module
# for it. One without is a trap in the boot menu: reboot into it and the GPU has no driver
# until uBlue catches up. Never touch the running kernel, never one with a working module,
# never a kernel that did not come from Fedora (KOJI or test builds).
audit_newer_kernels() {
    local ver signer default_kernel name
    local -a stale=() pkgs=()
    while read -r ver; do
        [ "$ver" != "$old_kernel" ] || continue
        [ "$(printf '%s\n' "$old_kernel" "$ver" | sort -V | tail -1)" = "$ver" ] || continue
        signer=$(modinfo -k "$ver" -F signer nvidia 2>/dev/null || true)
        # A newer kernel WITH a module is a pending update; that case is handled below.
        [ "$signer" = "$expected_signer" ] && continue
        if [ -n "$signer" ]; then
            echo "Warning: newer kernel $ver has an NVIDIA module signed by '$signer', not Universal Blue." >&2
            continue
        fi
        # Only kernels that came from the Fedora repos qualify. The RPM vendor does not
        # tell them apart: a Koji build someone installed on purpose carries the same one.
        local from
        # A failing query must take the "unknown origin" branch, not abort the run.
        from=$(dnf repoquery --installed -q --qf '%{from_repo}\n' "kernel-core-$ver" 2>/dev/null | sed -n 1p || true)
        case "$from" in
            fedora|updates|updates-archive|anaconda) ;;
            *)
                echo "Warning: newer kernel $ver has no Universal Blue driver but did not come from the Fedora repos (from: ${from:-unknown}); leaving it alone." >&2
                continue
                ;;
        esac
        stale+=("$ver")
    done < <(rpm -qa --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel-core | sort -V)
    # The boot default must never point at a kernel without a driver. Only when the
    # running driver is Universal Blue's: under a working RPM Fusion driver a kernel with
    # an akmods module is fine, and "no Universal Blue module" is not "no driver".
    if [ "$old_signer" = "$expected_signer" ]; then
        default_kernel=$(grubby --default-kernel || true)
        default_kernel=${default_kernel#/boot/vmlinuz-}
        if [ -n "$default_kernel" ] && [ "$default_kernel" != "$old_kernel" ] \
            && [ "$(modinfo -k "$default_kernel" -F signer nvidia 2>/dev/null || true)" != "$expected_signer" ]; then
            grubby --set-default "/boot/vmlinuz-$old_kernel"
            echo "The default boot kernel $default_kernel has no Universal Blue driver; the default is now $old_kernel."
        fi
    fi
    [ "${#stale[@]}" -gt 0 ] || return 0
    for ver in "${stale[@]}"; do
        for name in kernel kernel-core kernel-modules kernel-modules-core kernel-modules-extra kernel-devel; do
            rpm -q "$name-$ver" >/dev/null 2>&1 && pkgs+=("$name-$ver")
        done
    done
    if [ "$old_signer" != "$expected_signer" ]; then
        # Same gate as the boot default: under a working RPM Fusion driver a kernel
        # without a module only waits for akmods to build one. Nothing to remove.
        echo "Newer kernels without a Universal Blue module (left in place under the current driver): ${stale[*]}"
        return 0
    fi
    echo "Newer Fedora kernels without a Universal Blue driver: ${stale[*]}"
    echo "uBlue has not built the NVIDIA driver for them yet, so they cannot run this GPU."
    if [ "$auto" = no ]; then
        # Declining skips the removal; it must not abort the whole update.
        local answer
        read -rp "Remove them? The current kernel $old_kernel stays; they come back once uBlue has a driver for them. [y/N] " answer < /dev/tty || answer=
        [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "Keeping them; do not boot them until uBlue has a driver."; return 0; }
    fi
    # dnf remove takes dependents with it (kernel-devel-matched, third-party kmod builds
    # for that kernel); that is expected. Nothing outside this kernel's dependency tree
    # is allowed to be erased to resolve the removal: no --allowerasing.
    if dnf -y --setopt=clean_requirements_on_remove=False remove "${pkgs[@]}"; then
        echo "Removed: ${stale[*]}"
        if [ "$auto" = yes ]; then
            notify_users "Removed a kernel without a driver" "Kernel ${stale[*]} is newer than the running one but uBlue has no NVIDIA driver for it. Removed it so the boot menu holds no driverless entry."
        fi
    else
        echo "Warning: could not remove ${stale[*]}; do not boot them until uBlue has a driver." >&2
    fi
    return 0
}

restore_rpmfusion() {
    local akmods_key=/etc/pki/akmods/certs/public_key.der kernel ublue shared only key_status name have want
    local reinstall=() upgrade=() downgrade=() actions=() rpmfusion_repos from_repos repolist
    repolist=$(dnf repolist --enabled 2>/dev/null || true)
    [[ "$repolist" == *"rpmfusion-nonfree"* ]] \
        || error "The RPM Fusion nonfree repository is not enabled, see https://rpmfusion.org/Configuration"
    # Packages installed from local files (@commandline) are the Universal Blue ones and old akmods builds.
    # Note: this also sweeps up any manually installed *nvidia* packages; the list is printed below.
    mapfile -t ublue < <(dnf repoquery -q --installed --qf '%{name} %{from_repo}\n' '*nvidia*' \
        | awk '$2 == "@commandline" || $2 == "fedora-nvidia" { print $1 }' | sort -u)
    kernel=$(grubby --default-kernel)
    kernel=${kernel#/boot/vmlinuz-}

    # RPM Fusion ships some packages under the same names. Those are swapped for the
    # RPM Fusion build instead of removed, because DNF cannot remove and install one name together.
    # The kernel-devel install needs the Fedora excludes lifted as well: the override file
    # is still in place during this transaction (it is removed only after success).
    rpmfusion_repos=(--repo='rpmfusion-nonfree*' --setopt=disable_excludes='rpmfusion-nonfree*,fedora,updates*')
    # Nothing left from Universal Blue (removed by hand or a failed run) still gets the RPM Fusion driver and the lock removed.
    shared=()
    [ "${#ublue[@]}" -eq 0 ] || mapfile -t shared < <(dnf repoquery -q "${rpmfusion_repos[@]}" --qf '%{name}\n' "${ublue[@]}" | sort -u)
    mapfile -t only < <(printf '%s\n' "${ublue[@]}" | grep -vxF -f <(printf '%s\n' "${shared[@]}") | grep . || true)
    for name in "${shared[@]}"; do
        # Compare with epoch included: RPM Fusion uses epochs and a plain version sort
        # can misclassify an upgrade as a downgrade, aborting the transaction.
        # %{EPOCHNUM} on the rpm side and lowercase %{epoch} on the dnf5 side both
        # print 0 for epoch-less packages (verified on Fedora 45; rpm's %{EPOCH}
        # prints EMPTY for them, which broke the equality check).
        # sed -n 1p instead of head -1: head can exit before rpm finishes printing
        # multilib installs, and with pipefail that kills the whole assignment.
        have=$(rpm -q --qf '%{EPOCHNUM}:%{VERSION}-%{RELEASE}\n' "$name" | sed -n 1p)
        want=$(dnf repoquery -q "${rpmfusion_repos[@]}" --latest-limit=1 --qf '%{epoch}:%{version}-%{release}\n' "$name" | sed -n 1p)
        if [ "$have" = "$want" ]; then
            reinstall+=("$name")
        elif [ "$have" != "$want" ] && [ "$(printf '%s\n' "$have" "$want" | sort -V | tail -1)" = "$want" ]; then
            upgrade+=("$name")
        else
            downgrade+=("$name")
        fi
    done
    actions=(--action=install akmod-nvidia xorg-x11-drv-nvidia-cuda "kernel-devel-$kernel")
    [ "${#only[@]}" -eq 0 ] || actions+=(--action=remove "${only[@]}")
    # --from-repo applies to every item after it. (The comma list is one argument.)
    # Fedora Workstation's third-party toggle enables rpmfusion-nonfree-nvidia-driver
    # instead of the full RPM Fusion repos, so build the list from what is actually
    # enabled instead of hard-coding two repo IDs that may not exist here.
    from_repos=$(dnf repolist --enabled 2>/dev/null | awk '$1 ~ /^rpmfusion-nonfree/ {print $1}' | paste -sd,)
    from_repos=${from_repos:-rpmfusion-nonfree}
    # shellcheck disable=SC2054
    [ "${#shared[@]}" -eq 0 ] || actions+=(--from-repo="$from_repos")
    [ "${#reinstall[@]}" -eq 0 ] || actions+=(--action=reinstall "${reinstall[@]}")
    [ "${#upgrade[@]}" -eq 0 ] || actions+=(--action=upgrade "${upgrade[@]}")
    [ "${#downgrade[@]}" -eq 0 ] || actions+=(--action=downgrade "${downgrade[@]}")

    echo "These NVIDIA packages will be removed or replaced: ${ublue[*]}"
    echo "Then the RPM Fusion driver is installed and built for kernel $kernel."
    confirm "Switch back to the RPM Fusion NVIDIA driver?"

    # The DNF override is still in place during this transaction (it is removed only
    # after success), so the same excludes must be lifted here as in the repoquery
    # calls above, or akmod-nvidia, kernel-devel and the shared packages stay hidden
    # and the transaction fails with "no match". updates-archive keeps kernel-devel
    # installable when its kernel build has rotated out of [updates].
    rpm -q fedora-repos-archive >/dev/null 2>&1 || dnf install -y fedora-repos-archive
    # `dnf do` is DNF5's transaction command, not the shell keyword.
    # shellcheck disable=SC1010
    dnf --refresh --setopt=installonly_limit=0 --setopt=disable_excludes='rpmfusion-nonfree*,fedora,updates*' \
        --enable-repo=updates-archive --setopt=updates-archive.skip_if_unavailable=1 \
        -y do --allowerasing "${actions[@]}"
    # akmods signs with this key, so it has to exist before the build.
    [ -s "$akmods_key" ] || kmodgenca -a
    echo "Building the NVIDIA module for kernel $kernel, this takes a few minutes. Don't reboot yet."
    akmods --force --kernels "$kernel"
    modinfo -k "$kernel" -F version nvidia >/dev/null 2>&1 \
        || error "The RPM Fusion NVIDIA module did not build, don't reboot yet. Logs: /var/cache/akmods/nvidia/"

    # Only now that the RPM Fusion driver is verified do we tear down the automation.
    # Before, a failed transaction left the user with no script, no timer and no exclusion.
    remove_automatic

    echo "Back on the RPM Fusion NVIDIA driver."
    key_status=$(mokutil --test-key "$akmods_key" 2>&1 || true)
    case "$key_status" in
        *"is already enrolled"*) echo "Reboot when ready." ;;
        *"is already in the enrollment request"*) echo "Reboot and enroll the RPM Fusion key on the blue MOK Manager screen." ;;
        *)
            request_enrollment "$akmods_key" rpmfusion
            echo "Reboot. On the blue MOK Manager screen choose: Enroll MOK, Continue, Yes, type the password 'rpmfusion', Reboot."
            echo "Until then the NVIDIA driver will not load."
            ;;
    esac
    echo "Note: games with Easy Anti-Cheat for Linux, like Fortnite, do not start while the RPM Fusion key is enrolled."
}

if [ "$opt" = --restore ]; then
    restore_rpmfusion
    exit 0
fi

# Fail fast if this run cannot end with automation installed: under
# `curl | sudo bash` the script cannot self-install, and discovering that only
# at the very end (after the driver switch) would leave the machine without
# the DNF kernel exclusion while the update itself has already been applied.
# --restore does not install anything; --auto runs the installed copy.
self_source=$(readlink -f "$0" 2>/dev/null || true)
if [ "$self_source" != "$installed_real" ]; then
    [ -n "$self_source" ] && [ -f "$self_source" ] \
        || error "Cannot run this way: the script must be a saved file so it can install itself. Save it first: curl -o ublue-nvidia-sync.sh <url> && sudo ./ublue-nvidia-sync.sh"
fi

# In timer mode, defer when someone is logged in (see interactive_session above).
if [ "$auto" = yes ] && interactive_session; then
    # Someone is at the desk: this is where a notification left by an unattended run shows.
    flush_notice
    # A desktop that stays logged in for days would defer forever with nothing but a
    # journal line. Count the deferrals and nag after a few, instead of staying silent.
    mkdir -p "$state"
    deferrals=$(( $(cat "$state/deferrals" 2>/dev/null || echo 0) + 1 ))
    echo "$deferrals" > "$state/deferrals"
    echo "A desktop session is active, skipping the unattended update for today ($deferrals in a row)."
    if [ "$deferrals" -ge 3 ]; then
        # Shown live to someone at the desk; it must not be stored and shown again.
        persist_notice=no notify_users "Updates are waiting" "Someone is always logged in, so the daily NVIDIA/kernel update has been skipped $deferrals days in a row. Log out overnight or run: sudo $installed_script"
    fi
    exit 0
fi
rm -f "$state/deferrals"
# A by-hand run happens at the desk too.
[ "$auto" = yes ] || flush_notice

key=/etc/pki/ublue/public_key.der
key_url=https://raw.githubusercontent.com/ublue-os/akmods/main/certs/public_key.der
key_sha256=4e5c68474cb133fd8984d9599762cece9100c3e6cd8a9709aeaabd85dd9e70d1
mok_password=universalblue
old_kernel=$(uname -r)
# The driver can be missing after removing the RPM Fusion packages.
old_driver=$(modinfo -F version nvidia 2>/dev/null || echo none)
fedora=$(rpm -E %fedora)

# Check that the current setup is working before changing anything.
sb_state=$(mokutil --sb-state 2>/dev/null || true)
[[ "$sb_state" == *"SecureBoot enabled"* ]] || error "Secure Boot is disabled."

# Download the Universal Blue key and enroll it on the first run.
if [ ! -f "$key" ]; then
    mkdir -p "${key%/*}"
    curl -fsSL -o "$key.tmp" "$key_url" || error "Could not download the Universal Blue key."
    mv "$key.tmp" "$key"
fi
echo "$key_sha256  $key" | sha256sum -c --quiet || error "The Universal Blue key has the wrong checksum, delete it and run again."

enroll_steps="Reboot now. On the blue MOK Manager screen choose: Enroll MOK, Continue, Yes, type the password '$mok_password', Reboot. Then run this script again."
key_status=$(mokutil --test-key "$key" 2>&1 || true)
case "$key_status" in
    *"is already enrolled"*)
        echo "Universal Blue key is enrolled."
        ;;
    *"is already in the enrollment request"*)
        echo "Universal Blue key is waiting for enrollment. $enroll_steps"
        exit 0
        ;;
    *)
        [ "$auto" = no ] || error "Universal Blue key is not enrolled, run by hand: sudo $installed_script"
        request_enrollment "$key" "$mok_password"
        echo "Universal Blue key enrollment requested. $enroll_steps"
        exit 0
        ;;
esac

# The signer is derived from the pinned key instead of hardcoded in every check, so the
# checks cannot drift from the trust root when Universal Blue rotates the certificate.
expected_signer=""
if command -v openssl >/dev/null; then
    # No head -1 here: a cert subject has exactly one commonName, and head would
    # close the pipe early (pipefail would silently discard the derived signer).
    expected_signer=$(openssl x509 -inform DER -in "$key" -noout -subject -nameopt multiline 2>/dev/null \
        | sed -nE 's/^[[:space:]]*commonName[[:space:]]*=[[:space:]]*(.+)$/\1/p' || true)
fi
[ -n "$expected_signer" ] || expected_signer="ublue kernel"

# Easy Anti-Cheat refuses to start while any MOK it does not know is enrolled.
mapfile -t other_keys < <(mokutil --list-enrolled 2>/dev/null | sed -nE 's/^ *Subject:.*CN=([^,/]+).*/\1/p' | grep -vxF -e fedoraca -e "$expected_signer" || true)
if [ "${#other_keys[@]}" -gt 0 ]; then
    echo "Warning: other Machine Owner Keys are enrolled: ${other_keys[*]}"
    echo "Games with Easy Anti-Cheat for Linux, like Fortnite, will not start until they are removed:"
    echo "  find their files with 'cd /tmp && mokutil --export', remove each with 'sudo mokutil --delete /tmp/MOK-000N.der', then reboot."
    echo "  Modules signed by those keys (akmods or DKMS builds such as v4l2loopback or VirtualBox) then stop loading."
fi

old_signer=$(modinfo -F signer nvidia 2>/dev/null || true)
if [ "$old_driver" != none ] && [ "$old_signer" != "$expected_signer" ]; then
    echo "Current NVIDIA driver is not signed by Universal Blue, switching to it."
fi
[ -f "/boot/vmlinuz-$old_kernel" ] || error "Current kernel file is missing."
[ -f "/boot/initramfs-$old_kernel.img" ] || error "Current initramfs is missing."
# Newer kernels without a Universal Blue driver: fix the boot default, then remove them.
audit_newer_kernels

# The RPM Fusion driver is replaced in the same DNF transaction as the install.
# Packages with the same name as a Universal Blue one (nvidia-settings, nvidia-modprobe, ...) are replaced by the install.
mapfile -t rpmfusion < <(rpm -qa --qf '%{NAME}\n' 'akmod-nvidia*' 'xorg-x11-drv-nvidia*' | sort -u)
if [ "${#rpmfusion[@]}" -gt 0 ]; then
    echo "These installed NVIDIA packages will be removed: ${rpmfusion[*]}"
    # Asked before the download, so a "no" costs nothing.
    confirm "Remove the current NVIDIA drivers and switch to Universal Blue?"
fi
# Modules akmods built for each kernel (kmod-nvidia-<kernel>) are left over after akmod-nvidia is gone.
mapfile -t akmods_builds < <(rpm -qa --qf '%{NAME}\n' 'kmod-nvidia-*' | sort -u)
[ "${#akmods_builds[@]}" -eq 0 ] || echo "Old RPM Fusion modules will be removed: ${akmods_builds[*]}"
rpmfusion+=("${akmods_builds[@]}")

# The kernel and NVIDIA packages are left out here: below they are updated together,
# to the newest kernel Universal Blue has built the driver for.
echo "Updating the rest of Fedora."
# Not *nvidia*: that would also hold back nvidia-gpu-firmware and with it linux-firmware.
dnf --refresh -y upgrade --exclude="$kernel_packages",'kmod-nvidia*,akmod-nvidia*,nvidia-driver*,nvidia-kmod-common,nvidia-modprobe,nvidia-persistenced,nvidia-settings,nvidia-xconfig,nvidia-libXNVCtrl*,libnvidia-*,xorg-x11-nvidia*,xorg-x11-drv-nvidia*'

# A driver installed for a kernel that is not running yet means the last update waits
# for a reboot — but ONLY defer when the boot default actually has a working driver.
# After a failed run the default can point at a kernel whose driver was removed; that
# state never fixes itself by rebooting, so it is repaired below instead. The repair
# flag also disables the "Already up to date" fast paths, which would otherwise exit
# successfully without ever fixing the boot default.
repair=no
mapfile -t pending_kernels < <(rpm -ql kmod-nvidia 2>/dev/null | sed -nE 's@^/(usr/)?lib/modules/([^/]+)/.*@\2@p' | sort -u || true)
for pending_kernel in "${pending_kernels[@]}"; do
    [ "$pending_kernel" = "$old_kernel" ] && continue
    default_kernel=$(grubby --default-kernel || true)
    default_kernel=${default_kernel#/boot/vmlinuz-}
    if [ "$(modinfo -k "$default_kernel" -F signer nvidia 2>/dev/null || true)" != "$expected_signer" ] \
        || [ ! -s "/boot/initramfs-$default_kernel.img" ]; then
        echo "Warning: the default kernel $default_kernel has no working NVIDIA driver or no initramfs." >&2
        echo "Continuing with the update to repair this; do not reboot until it finishes." >&2
        repair=yes
        break
    fi
    # The default kernel is safe; the newest driver simply waits for a reboot.
    echo "The last update for kernel $pending_kernel waits for a reboot (the default kernel $default_kernel has a working driver)."
    clear_failure_notice   # a by-hand success retires it too
    setup_automatic
    exit 0
done
if [ "$repair" = yes ] \
    && [ "$(modinfo -k "$pending_kernel" -F signer nvidia 2>/dev/null || true)" = "$expected_signer" ] \
    && [ -s "/boot/initramfs-$pending_kernel.img" ]; then
    # The pending kernel itself is intact (e.g. only the default entry was flipped
    # back by hand): the repair is one grubby call, no network or transaction needed.
    grubby --set-default "/boot/vmlinuz-$pending_kernel"
    echo "Repaired: the default boot kernel is now $pending_kernel, whose driver and initramfs are intact."
    clear_failure_notice   # a by-hand success retires it too
    setup_automatic
    exit 0
fi
# repair=yes and the pending kernel is not intact either: fall through into the
# update, which reinstalls the driver, regenerates the initramfs and fixes the default.

# Download the new drivers into a temporary folder.
folder=$(mktemp -d /var/tmp/ublue-nvidia.XXXXXXXX)
container=""
updating=no

cleanup() {
    if [ "$updating" = yes ]; then
        if [ -n "${new_kernel:-}" ] && [ -n "${new_driver:-}" ] \
            && [ "$(modinfo -k "$new_kernel" -F signer nvidia 2>/dev/null || true)" = "$expected_signer" ] \
            && [ "$(modinfo -k "$new_kernel" -F version nvidia 2>/dev/null || true)" = "$new_driver" ] \
            && [ -s "/boot/initramfs-$new_kernel.img" ]; then
            # The new kernel's driver AND initramfs verified; the old kernel has no
            # driver left, so the new kernel is the safe default, not the old one.
            # Signer alone is not enough: a version mismatch or a failed dracut
            # must not promote a half-installed kernel to the default.
            grubby --set-default "/boot/vmlinuz-$new_kernel" || echo "Could not set the default boot entry." >&2
            echo "Update did not finish, but kernel $new_kernel has a working driver and initramfs and is now the default." >&2
        else
            # Covers both a transaction that failed before changing anything (safe
            # retry) and one that failed after removing the old driver (retry
            # completes the switch). Either way the honest instruction is the same.
            echo "Update did not finish. Re-run this script by hand to complete or safely retry: sudo $installed_script" >&2
        fi
    fi
    if [ -n "$container" ]; then
        podman rm -f "$container" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$folder"
}
trap cleanup EXIT

# Verify the container image signature (pinned cosign key, podman sigstore policy).
# The RPMs in the image are unsigned: this signature is the ONLY verification of the
# userspace packages, so setup_image_verification fails closed instead of continuing.
setup_image_verification

image="ghcr.io/ublue-os/akmods-nvidia-open:main-$fedora"
echo "Checking for new Universal Blue NVIDIA drivers on ghcr.io."
# The image stays cached (about 800 MB), so an unchanged image costs only a small request.
previous=$(podman image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)
podman pull "$image"
image_id=$(podman image inspect --format '{{.Id}}' "$image")
if [ -n "$previous" ] && [ "$previous" != "$image_id" ]; then
    podman rmi "$previous" >/dev/null 2>&1 || true
fi
# The signer check: kmod-nvidia removed by something else while the image is unchanged
# must not read as "up to date" with no driver.
if [ "$repair" = no ] && [ "$old_signer" = "$expected_signer" ] \
    && [ "$(cat "$state/image" 2>/dev/null || true)" = "$image_id" ]; then
    echo "Already up to date."
    # A failure notice from an earlier night is stale once a run succeeds.
    clear_failure_notice   # a by-hand success retires it too
    setup_automatic
    exit 0
fi
container=$(podman create "$image" /bin/true)
podman cp "$container":/rpms "$folder/"

# Find out which kernel the new driver was built for.
packages=("$folder"/rpms/kmods/kmod-nvidia-*.rpm)

[ "${#packages[@]}" -eq 1 ] || error "Could not find a single NVIDIA kernel package."
kmod=${packages[0]}

new_kernel=$(rpm -qpl "$kmod" | sed -nE 's@^/(usr/)?lib/modules/([^/]+)/.*nvidia\.ko(\..*)?$@\2@p' | sort -u)
new_driver=$(rpm -qp --qf '%{VERSION}' "$kmod")
[[ "$new_kernel" =~ ^[0-9][A-Za-z0-9._+-]*\.x86_64$ ]] || error "Could not find the matching kernel version."
[ "$(rpm -qp --qf '%{NAME}' "$kmod")" = kmod-nvidia ] || error "Unexpected package name."

echo "Current kernel: $old_kernel"
echo "New kernel:     $new_kernel"
echo "Current NVIDIA: $old_driver"
echo "New NVIDIA:     $new_driver"

# Make sure the download isn't older than what we already have.
if [ "$(printf '%s\n' "$old_kernel" "$new_kernel" | sort -V | tail -1)" != "$new_kernel" ]; then
    if [ "$repair" = yes ]; then
        error "Universal Blue has not built the driver for kernel $old_kernel yet, and the default boot kernel is broken until they do. Do not reboot into $default_kernel; re-run this script until the build appears."
    fi
    error "Universal Blue has not built the driver for kernel $old_kernel yet. Try again in a day or two."
fi
# Switching from RPM Fusion may go to an older driver version, that is fine.
if [ "$old_signer" = "$expected_signer" ]; then
    [ "$(printf '%s\n' "$old_driver" "$new_driver" | sort -V | tail -1)" = "$new_driver" ] || error "Downloaded driver is older."
fi

if [ "$repair" = no ] && [ "$old_kernel" = "$new_kernel" ] && [ "$old_driver" = "$new_driver" ] && [ "$old_signer" = "$expected_signer" ]; then
    echo "Already up to date."
    mkdir -p "$state"
    # A failure notice from an earlier night is stale once a run succeeds.
    clear_failure_notice   # a by-hand success retires it too
    echo "$image_id" > "$state/image"
    setup_automatic
    exit 0
fi

# Check the driver libraries all have the same version.
drivers=("$folder"/rpms/nvidia/*.rpm)
[ "${#drivers[@]}" -gt 0 ] || error "NVIDIA driver packages are missing."
for package in "${drivers[@]}"; do
    [ "$(rpm -qp --qf '%{VERSION}' "$package")" = "$new_driver" ] || error "NVIDIA package versions do not match."
done

# 32-bit userspace libraries: Steam and Wine games need i686 Vulkan/OpenGL. If the machine
# has 32-bit NVIDIA libraries installed but the new driver set does not carry them,
# that is a breaking change, not something to apply silently.
mapfile -t i686_installed < <(rpm -qa --qf '%{NAME}.%{ARCH}\n' '*nvidia*' | grep '\.i686$' | sort -u || true)
mapfile -t i686_available < <(printf '%s\n' "$folder"/rpms/nvidia/*.rpm | grep '\.i686\.rpm$' || true)
if [ "${#i686_installed[@]}" -gt 0 ] && [ "${#i686_available[@]}" -eq 0 ]; then
    warning32="32-bit NVIDIA libraries are installed (${i686_installed[*]}) but the new driver set has none; 32-bit games (Steam, Wine) may break."
    if [ "$auto" = yes ]; then
        error "$warning32"
    fi
    echo "Warning: $warning32"
    confirm "Switch to the new driver anyway?"
fi

# Check the kernel modules before installing them. The module set is asserted by NAME
# (NVIDIA documents nvidia, nvidia-modeset, nvidia-drm, nvidia-uvm, nvidia-peermem; the
# kmod package uses - or _ separators) rather than by count, so a driver branch that adds
# or drops a module fails loudly on the missing name instead of every future update failing
# on a changed count. Every module found is still verified for signer and vermagic.
mkdir "$folder/inspect"
(cd "$folder/inspect"; rpm2cpio "$kmod" | cpio -idm --quiet --no-absolute-filenames)
mapfile -d '' -t modules < <(find "$folder/inspect" -type f -name 'nvidia*.ko*' -print0)
[ "${#modules[@]}" -gt 0 ] || error "No NVIDIA kernel modules found in the driver package."
for expected_module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    alt=${expected_module//-/_}
    found=no
    for module in "${modules[@]}"; do
        base=$(basename "$module"); base=${base%%.ko*}
        if [ "$base" = "$expected_module" ] || [ "$base" = "$alt" ]; then found=yes; break; fi
    done
    [ "$found" = yes ] || error "Kernel module '$expected_module' is missing from the driver package."
done
for module in "${modules[@]}"; do
    [ "$(modinfo -F signer "$module")" = "$expected_signer" ] || error "Unexpected module signer."
    [[ "$(modinfo -F vermagic "$module")" == "$new_kernel "* ]] || error "Module is for a different kernel."
done

# Install the matching kernel and drivers in one DNF transaction.
# Mirror the version-tied kernel subpackages that are EXCLUDED from the Fedora repos
# (kernel_packages) but are NOT in the base set: for each, if the version matching the
# RUNNING kernel is installed, install the version matching the NEW kernel, so
# kernel-devel and kernel-modules-extra do not stay frozen on an old version forever.
# Explicit list only: `rpm -q` on installonly packages prints every installed
# version, and a version-match must be exact or devel/extra are silently skipped.
# kernel-headers and kernel-tools are deliberately NOT here: they are not excluded
# from the Fedora repos, so they update on their own.
kernels=("kernel-$new_kernel" "kernel-core-$new_kernel" "kernel-modules-core-$new_kernel" "kernel-modules-$new_kernel")
for name in kernel-modules-extra kernel-devel kernel-devel-matched; do
    # Query the full NEVRA directly: piping rpm through grep -q risks SIGPIPE
    # under pipefail when grep exits on the first match.
    rpm -q "$name-$old_kernel" >/dev/null 2>&1 || continue
    kernels+=("$name-$new_kernel")
done

# Pre-flight: make sure /boot can actually take the new kernel before the transaction
# starts removing the old driver. ENOSPC inside kernel-install scriptlets is the worst
# place to fail, and it usually hits the unattended timer.
free_boot=$(df -B1 --output=avail /boot | tail -1)
if [ "$free_boot" -lt 419430400 ]; then
    prune_kernels || true
    free_boot=$(df -B1 --output=avail /boot | tail -1)
    [ "$free_boot" -ge 419430400 ] \
        || error "Only $((free_boot / 1048576)) MB free in /boot, need ~400 MB for the new kernel. Free some space and re-run."
fi

# The Fedora updates repo only carries the newest kernel build; when uBlue lags behind,
# the kernel this driver is built for may have rotated out. updates-archive keeps older
# kernel builds installable, closing that window.
rpm -q fedora-repos-archive >/dev/null 2>&1 || dnf install -y fedora-repos-archive
archive_repo=(--enable-repo=updates-archive)

# nvidia-driver-selinux only exists in the negativo17 repo; with the key pinned, and
# upgraded (not just installed) so it does not rot while the ephemeral repo is absent.
setup_negativo17_key
selinux_action=--action=install
rpm -q nvidia-driver-selinux >/dev/null 2>&1 && selinux_action=--action=upgrade

# The kmod package carries no kernel version in its NEVR, only in its files: a new
# kernel with an unchanged driver version ships an RPM with the SAME
# name-version-release as the one installed for the previous kernel. DNF then reports
# it as already installed and skips it, so the new kernel lands without a module (the
# signer check below stops the run, with the boot default left on the old kernel).
# Reinstall replaces it when the NEVRs are identical; a different NEVR is an upgrade,
# which --action=install already performs.
kmod_action=--action=install
kmod_evr=$(rpm -qp --qf '%{EPOCHNUM}:%{VERSION}-%{RELEASE}' "$kmod")
if [ "$(rpm -q --qf '%{EPOCHNUM}:%{VERSION}-%{RELEASE}' kmod-nvidia 2>/dev/null | sed -n 1p)" = "$kmod_evr" ]; then
    kmod_action=--action=reinstall
fi

echo "Installing the kernel and NVIDIA drivers, don't reboot yet"
updating=yes
actions=("$kmod_action" "$kmod" --action=install "${kernels[@]}" "${drivers[@]}" "$selinux_action" nvidia-driver-selinux)
[ "${#rpmfusion[@]}" -eq 0 ] || actions+=(--action=remove "${rpmfusion[@]}")
# --allowerasing is only used when the RPM Fusion driver is being replaced in the same
# transaction (an interactive switch). In steady state and in --auto mode nothing is
# allowed to erase user packages to resolve a conflict: the update fails and reports
# instead of silently removing things.
erase_flags=()
[ "${#rpmfusion[@]}" -eq 0 ] || erase_flags=(--allowerasing)
# `dnf do` is DNF5's transaction command, not the shell keyword.
# shellcheck disable=SC1010
if ! dnf --refresh --setopt=installonly_limit=2 --setopt=disable_excludes='fedora,updates*' --disable-repo='rpmfusion-nonfree*' \
    "${archive_repo[@]}" --setopt=updates-archive.skip_if_unavailable=1 \
    --repofrompath="fedora-nvidia,https://negativo17.org/repos/nvidia/fedora-$fedora/x86_64/" \
    --setopt=fedora-nvidia.gpgkey="$nvidia_gpgkey" --setopt=fedora-nvidia.gpgcheck=1 \
    -y do "${erase_flags[@]}" "${actions[@]}"; then
    if [ "${#rpmfusion[@]}" -gt 0 ]; then
        error "The switch to Universal Blue failed; the previous driver is still installed. Re-run by hand: sudo $installed_script"
    fi
    error "The update transaction failed. Re-run by hand: sudo $installed_script"
fi

hide_gs_driver_metainfo
grubby --set-default "/boot/vmlinuz-$old_kernel"

# Check the installed driver and prepare the new kernel for boot. dracut runs
# BEFORE the new kernel becomes the default: if it fails, the default must not
# point at a kernel without an initramfs.
depmod -a "$new_kernel"
modinfo -k "$new_kernel" nvidia >/dev/null 2>&1 \
    || error "No NVIDIA module is installed for kernel $new_kernel; the kmod package was not replaced. Re-run by hand: sudo $installed_script"
[ "$(modinfo -k "$new_kernel" -F signer nvidia)" = "$expected_signer" ] || error "Installed driver has the wrong signer."
[ "$(modinfo -k "$new_kernel" -F version nvidia)" = "$new_driver" ] || error "Installed driver has the wrong version."
dracut --force --kver "$new_kernel"
grubby --set-default "/boot/vmlinuz-$new_kernel"
updating=no
mkdir -p "$state"
echo "$image_id" > "$state/image"

# Keep /boot healthy: with the kernel exclusion in place nothing else prunes old kernels.
prune_kernels

echo "Update finished! Kernel: $new_kernel, NVIDIA: $new_driver"
echo "Reboot when ready, then check: nvidia-smi shows $new_driver and 'modinfo -F signer nvidia' shows '$expected_signer'."
echo "The new kernel is the default. The old kernel is kept as a fallback, but it has no NVIDIA driver anymore."
setup_automatic
# A failure notice from an earlier night is stale now that the update has succeeded.
clear_failure_notice
[ "$auto" = no ] || notify_users "NVIDIA driver updated" "Reboot before starting games. Kernel $new_kernel, NVIDIA $new_driver." reboot
