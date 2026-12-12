Here are the bugs and regressions found in the hardened rewrite, ranked by severity.

---

### Critical

#### 1. `--restore` (`restore_rpmfusion`) is completely broken: `disable_excludes` was omitted from `dnf do`
* **Mechanism:** Delta #5 moved `remove_automatic` to *after* `dnf do` and `akmods` verify, so `/etc/dnf/repos.override.d/80-fortnite-on-linux.repo` is still active during the restore transaction. That file excludes `kernel-devel` from `[fedora]`/`[updates*]` and `*nvidia*` from `[rpmfusion-nonfree*]`.
* **Exact lines:** `restore_rpmfusion()` builds `rpmfusion_repos` with the exclude override:
  ```bash
  rpmfusion_repos=(--repo='rpmfusion-nonfree*' --setopt=disable_excludes='rpmfusion-nonfree*,fedora,updates*')
  ```
  and passes it to `dnf repoquery`, **but never passes `--setopt=disable_excludes=...` to the actual `dnf do` transaction**:
  ```bash
  dnf --refresh --setopt=installonly_limit=0 -y do --allowerasing "${actions[@]}"
  ```
* **Impact:** `dnf do` cannot see `akmod-nvidia`, `xorg-x11-drv-nvidia-cuda`, `kernel-devel-$kernel`, or any `${shared[@]}` packages, so `--restore` fails unconditionally. (It also omits `--enable-repo=updates-archive`, so if `kernel-devel-$kernel` has rotated out of `updates`, `--restore` will still fail even after `disable_excludes` is added.)

#### 2. Pending-kernel dead-end detection creates an unrecoverable loop when the user follows its own recovery instructions
* **Mechanism:** When a previous run installed `kmod-nvidia` for `$new_kernel` (`K2`) and failed before setting `K2` as the default (leaving the running kernel `K1` as default with no driver), the script errors out and tells the user to re-run by hand. Re-running by hand hits the exact same check before any update/repair code can execute.
* **Exact lines:**
  ```bash
  mapfile -t pending_kernels < <(rpm -ql kmod-nvidia 2>/dev/null | sed -nE 's@^/(usr/)?lib/modules/([^/]+)/.*@\2@p' | sort -u || true)
  for pending_kernel in "${pending_kernels[@]}"; do
      [ "$pending_kernel" = "$old_kernel" ] && continue
      default_kernel=$(grubby --default-kernel || true)
      default_kernel=${default_kernel#/boot/vmlinuz-}
      if [ "$(modinfo -k "$default_kernel" -F signer nvidia 2>/dev/null || true)" != "$expected_signer" ]; then
          error "The default kernel $default_kernel has no working NVIDIA driver. Re-run by hand: sudo $installed_script"
      fi
      echo "The last update for kernel $pending_kernel waits for a reboot. Reboot, then the driver updates continue."
      setup_automatic
      exit 0
  done
  ```
* **Impact:**
  * **Dead-end loop:** Both this check and `cleanup()` instruct the user to run `sudo /usr/local/sbin/fortnite-on-linux`, which immediately exits 1 on this same `if` block forever until the user manually fixes GRUB or removes `kmod-nvidia`.
  * **False negative:** If a previous run failed *after* `grubby --set-default "/boot/vmlinuz-$new_kernel"` (e.g., `dracut --force --kver "$new_kernel"` failed, leaving a missing or broken initramfs), `modinfo -k "$default_kernel"` still succeeds. Subsequent runs print `"waits for a reboot"` and exit 0 instead of repairing the initramfs (the check never verifies `[ -f "/boot/initramfs-$default_kernel.img" ]` or completion state).

---

### High

#### 3. Kernel-mirror loop silently drops installonly subpackages (`kernel-modules-extra`, `kernel-devel`) and can break updates on `kernel-headers`/`kernel-tools`
* **Exact lines:**
  ```bash
  kernels=("kernel-$new_kernel" "kernel-core-$new_kernel" "kernel-modules-core-$new_kernel" "kernel-modules-$new_kernel")
  mapfile -t installed_kernel_pkgs < <(rpm -qa --qf '%{NAME}\n' 'kernel-*' | sort -u)
  for name in "${installed_kernel_pkgs[@]}"; do
      vr=$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}' "$name" 2>/dev/null || true)
      [ "$vr" = "$old_kernel" ] || continue
      [[ " ${kernels[*]} " == *" $name-$new_kernel "* ]] && continue
      kernels+=("$name-$new_kernel")
  done
  ```
* **Bug 1 (multi-version concatenation):** `kernel-modules-extra` and `kernel-devel` are installonly packages. Whenever 2+ kernels are installed (the normal steady state on Fedora), `rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}' "$name"` prints all installed versions concatenated with no delimiter (e.g. `6.12.10-200.fc41.x86_646.12.11-200.fc41.x86_64`). `[ "$vr" = "$old_kernel" ]` is therefore **always false**, so `kernel-modules-extra-$new_kernel` and `kernel-devel-$new_kernel` are never added. The machine boots into `$new_kernel` without `kernel-modules-extra` (losing drivers for various NICs/Wi-Fi, audio, gamepads, filesystems) and `kernel-devel` stays frozen.
* **Bug 2 (overbroad `'kernel-*'` glob):** Non-kernel-SRPM packages such as `kernel-headers`, `kernel-tools`, and `kernel-tools-libs` match `'kernel-*'`. They are single-version packages, so if their installed NVR happens to match `$old_kernel`, the loop appends `kernel-headers-$new_kernel` (etc.) to `kernels`. Because Fedora does not rebuild those separate SRPMs for every kernel release, `dnf do` fails with "No match for argument".

#### 4. `setup_image_verification()` overwrites `$state/policy.json.bak` on every run, causing `--restore` to break `podman` with a dangling key path
* **Exact lines:** In `setup_image_verification()`:
  ```python
  if os.path.exists(path):
      shutil.copy2(path, backup)
  ```
  And in `remove_automatic()`:
  ```bash
  rm -f "$registries_d" "$cosign_key" "$nvidia_repo_key"
  if [ -f "$state/policy.json.bak" ]; then
      cp "$state/policy.json.bak" /etc/containers/policy.json
  else
      ...
  ```
* **Mechanism:** `setup_image_verification()` runs unconditionally on every invocation (even when the image is already up to date). On Run 1, `policy.json.bak` saves the clean original. On Run 2, `shutil.copy2(path, backup)` **overwrites `policy.json.bak` with the already-modified `/etc/containers/policy.json`** containing `"keyPath": "/etc/pki/containers/ublue-cosign.pub"`. When the user later runs `--restore`, `remove_automatic()` deletes `/etc/pki/containers/ublue-cosign.pub` and restores the overwritten backup (never entering the `else` Python cleanup branch), permanently breaking all `podman pull ghcr.io/ublue-os/...` calls with a missing-key error.
* **Secondary issues:**
  * `with open(path, "w") as f: json.dump(...)` truncates `/etc/containers/policy.json` in place rather than writing to a temp file and atomically renaming; an interrupt or ENOSPC leaves a corrupt/empty `policy.json` that breaks *all* `podman` pulls on the machine.
  * Even if backup creation were gated on `not os.path.exists(backup)`, `cp "$state/policy.json.bak" /etc/containers/policy.json` on `--restore` clobbers any unrelated policy edits made by the user or `containers-common` RPM upgrades since initial install.

---

### Medium

#### 5. `interactive_session()` false-positives on non-seat sessions (SSH, linger), deferring `--auto` updates indefinitely
* **Exact lines:**
  ```bash
  interactive_session() {
      loginctl list-sessions --no-legend 2>/dev/null | awk '$4 != "" { found=1 } END { exit !found }'
  }
  ```
* **Mechanism:** `SEAT` is a middle column in `loginctl list-sessions` (`SESSION UID USER SEAT LEADER CLASS TTY ...`). For a session without a seat (SSH, lingering `systemd --user` session), `loginctl` renders `SEAT` either as `-` (so `$4 == "-"`, which is `!= ""`) or as blank spaces (which `awk`'s default whitespace field-splitting collapses, shifting `LEADER`/`CLASS`/`TTY` into `$4`, also `!= ""`).
* **Verification note:** Exact column rendering (`-` vs spaces) depends on the Fedora/systemd version and cannot be verified from the script text alone, but `awk '$4 != ""'` false-positives under both common formats. Checking `$4 ~ /^seat/` (or querying `Seat` via `loginctl show-session` / JSON output) is required.

#### 6. Self-install guard in `setup_automatic()` silently skips installation under `curl | sudo bash` and `sudo bash <(curl ...)`, leaving a broken timer and permanent kernel exclude
* **Exact lines:**
  ```bash
  self_source=$(readlink -f "$0" 2>/dev/null || true)
  if [ -n "$self_source" ] && [ -f "$self_source" ] && [ "$(readlink -f "$self_source")" != "$installed_script" ]; then
      [ "$(head -c2 "$self_source" 2>/dev/null)" = '#!' ] \
          || error "Cannot self-install: '$0' is not a script file. Run it as: curl -o fortnite-on-linux.sh <url> && sudo ./fortnite-on-linux.sh"
      install -D -m 755 "$self_source" "$installed_script"
  fi
  ```
* **Mechanism:** Under `curl | sudo bash`, `$0` is `bash` (`readlink -f bash` resolves to `$PWD/bash`, which does not exist, so `[ -f "$self_source" ]` is false). Under `sudo bash <(curl ...)`, `$0` is `/dev/fd/63` (a FIFO/pipe, so `[ -f "$self_source" ]` is false). Because `[ -f "$self_source" ]` is in the `if` condition, execution skips the `if` block without erroring, then writes `/etc/dnf/repos.override.d/80-fortnite-on-linux.repo` (excluding all Fedora kernels) and enables `fortnite-on-linux-update.timer` pointing at a non-existent `/usr/local/sbin/fortnite-on-linux`.

#### 7. Epoch comparison bug in `restore_rpmfusion()`: `(none)` vs `0` and uppercase `%{EPOCH}` in `dnf repoquery`
* **Exact lines:**
  ```bash
  have=$(rpm -q --qf '%{EPOCH}:%{VERSION}-%{RELEASE}\n' "$name" | sed -n 1p)
  want=$(dnf repoquery -q "${rpmfusion_repos[@]}" --latest-limit=1 --qf '%{EPOCH}:%{version}-%{release}\n' "$name" | sed -n 1p)
  ```
* **Mechanism:**
  * For packages without an epoch, `rpm -q --qf '%{EPOCH}'` prints `(none)`, whereas `dnf repoquery` prints `0` (RPM requires `%{EPOCHNUM}` to print `0`). When both packages have no epoch and identical `VERSION-RELEASE`, `[ "$have" = "$want" ]` is false, and under `LC_ALL=C`, `(` (ASCII 40) sorts before `0` (ASCII 48), misclassifying an identical version as `upgrade` (which is a no-op in `dnf do`) instead of `reinstall`.
  * Additionally, DNF5 `repoquery --qf` tags are lowercase (`%{epoch}`, matching `%{version}-%{release}` on the same line). If DNF5 does not accept uppercase `%{EPOCH}` and prints it literally (cannot be verified from the script text alone), `want` becomes `%{EPOCH}:...`, breaking all version comparisons in `restore_rpmfusion()`.

#### 8. `set -E` + `ERR` trap causes double desktop notifications on command-substitution failures
* **Exact lines:**
  ```bash
  set -euo pipefail
  set -E
  ...
  on_error() {
      local rc=$?
      if [ "$auto" = yes ]; then
          notify_users "Fortnite on Linux update failed" "Unexpected failure (exit $rc). Run it by hand: sudo $installed_script"
      fi
      exit "$rc"
  }
  trap on_error ERR
  ```
* **Mechanism:** Because `set -E` (`errtrace`) propagates the `ERR` trap into command substitutions, any unguarded `var=$(cmd)` failure (e.g., `image_id=$(podman image inspect ...)`, `container=$(podman create ...)`, `free_boot=$(df ...)`, `new_kernel=$(rpm -qpl ...)`, `new_driver=$(rpm -qp ...)`) fires `on_error` inside the subshell (notification #1), exits the subshell with `$rc`, and then fires `on_error` again in the parent shell (notification #2).

---

### Low

#### 9. FD 9 lock inheritance remains unfixed
* **Exact lines:**
  ```bash
  exec 9>/run/lock/ublue-nvidia-update.lock
  flock -n 9 || error "An update is already running."
  ```
* **Mechanism:** Fd 9 is never closed in child processes (`dnf` scriptlets, `podman`, `runuser ... notify-send`, `systemctl`, `akmods`). Any lingering background process spawned by those commands inherits fd 9 and holds the lock after the script exits, causing subsequent runs to fail with `"An update is already running."`

#### 10. Misleading `cleanup()` message when `dnf do` fails before altering the system
* **Exact lines:** `updating=yes` is set before `if ! dnf ... do ...; then ... error ...; fi`.
* **Mechanism:** If `dnf do` aborts during metadata download, GPG verification, or dependency resolution (nothing on disk was changed), `error` triggers `EXIT` -> `cleanup()`, which prints `"Update did not finish. The current kernel's driver was already replaced."`

#### 11. Minor inconsistencies
* `setup_negativo17_key()` only checks `sha256sum` when `[ ! -f "$nvidia_repo_key" ]`, unlike `cosign_key` and `key` which verify their pinned checksums on every run.
* `prune_kernels()` leaves `installed_versions` as a global variable (missing `local`) and only removes `kernel-modules-extra-$k` and `kernel-devel-$k`, not any other kernel subpackages that the mirror loop may install.
* In `other_keys`, `$expected_signer` is interpolated unescaped into `grep -vxE "fedoraca|$expected_signer"` (a future CN with regex metacharacters like `.` or `+` would be treated as regex).

---

### Note on `--allowerasing` removal and `installonly_limit=2`
* **`installonly_limit=2`:** DNF protects the running kernel (`uname -r`) from installonly pruning, so the running kernel will not be removed mid-transaction. `prune_kernels()` also always keeps `"$old_kernel"` and `"$new_kernel"`.
* **`--allowerasing` removal:** Normal steady-state updates (new kernel + same or newer NVIDIA driver, where `kmod-nvidia` and `${drivers[@]}` upgrade in place and unchanged packages are skipped) should succeed without `--allowerasing`, provided no third-party or extra negativo17 package (such as `nvidia-driver-cuda` or multilib `i686` packages) creates a version-lock conflict with the uBlue RPM set. Whether negativo17's `nvidia-driver-selinux` can drift ahead of the uBlue driver version without conflicting on `--action=upgrade` depends on its RPM `Requires:` metadata, which cannot be verified from the script text alone.