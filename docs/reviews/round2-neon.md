### Part 1: Verification of Round-1 Fixes & Post-Red-Team Changes

* **C1 (`--restore` excludes & archive repo) — CONFIRMED (with a repo-ID gap noted in Part 2 #4)**
  * **Mechanism:** `restore_rpmfusion()` passes `--setopt=disable_excludes='rpmfusion-nonfree*,fedora,updates*'` in both `rpmfusion_repos` (used by the `dnf repoquery` calls) and the `dnf ... do` transaction. It installs `fedora-repos-archive` if absent (`rpm -q fedora-repos-archive || dnf install -y fedora-repos-archive`) and passes `--enable-repo=updates-archive` to `dnf ... do`. The glob `updates*` matches both `[updates*]` in `80-fortnite-on-linux.repo` and `updates-archive`.
  * *(Unverifiable from text alone: exact libdnf5 runtime behavior of globbed `disable_excludes` against `repos.override.d` sections on Fedora 41+, though the syntax matches libdnf5's `disable_excludes` option.)*

* **C2 (pending-kernel repair path) — PARTIALLY CONFIRMED (bypassed in one path; see Part 2 #3)**
  * **Mechanism:** The `pending_kernels` loop checks `grubby --default-kernel` and verifies both `modinfo -k "$default_kernel" -F signer nvidia` against `$expected_signer` and `-f "/boot/initramfs-$default_kernel.img"`. If either fails, it prints a warning and `break`s into the update path; only when both pass does it exit 0 with the "waits for a reboot" message.
  * **Gap:** If `$state/image` already equals `$image_id` (e.g., the user switched default back to `$old_kernel` after a completed update or lost `/boot/initramfs-$default_kernel.img`), the early-exit at `if [ "$(cat "$state/image" ...)" = "$image_id" ]` silently exits 0 with `"Already up to date."` and never repairs the default kernel.

* **H3 (kernel-mirror loop) — CONFIRMED**
  * **Mechanism:** Replaced the `kernel-*` glob with the explicit 3-name loop `for name in kernel-modules-extra kernel-devel kernel-devel-matched` using `rpm -q "$name" 2>/dev/null | grep -qFx "$name-$old_kernel" || continue`. Exact whole-line fixed-string matching handles multi-version installonly output without over-matching `kernel-headers` or `kernel-tools`.
  * *(Minor note: `rpm -q "$name-$old_kernel" >/dev/null 2>&1 || continue` would avoid any theoretical `pipefail` + `grep -q` SIGPIPE hazard, though glibc block-buffering makes SIGPIPE unlikely for 2–3 lines.)*

* **H4 (podman `policy.json` backup, atomic replace, and post-red-team removal rewrite) — CONFIRMED**
  * **Mechanism:** In `setup_image_verification()`, backup creation is gated by `if not os.path.exists(backup):`, and the live policy is written to `path + ".fnil.new"` and swapped via `os.replace(tmp, path)` followed by `restorecon`. In `remove_automatic()`, the fallback `else` branch mutates `docker["ghcr.io/ublue-os"]` in place, calls `docker.pop("ghcr.io/ublue-os", None)` when `kept` is empty, and atomically replaces via `os.replace(tmp, path)`.
  * *(Minor note in Part 2 #6: the `else` branch omits `with open(...)` and `restorecon`.)*

* **M5 (session check via per-session `Seat` lookup) — CONFIRMED FOR SSH/LINGER, BROKEN FOR FEDORA WORKSTATION LOGIN SCREEN (see Part 2 #1)**
  * **Mechanism:** `interactive_session()` extracts column 1 (session ID) with `awk '{print $1}'` and queries `loginctl show-session "$s" -p Seat --value`, returning 0 only when `Seat` is non-empty and not `-`. This fixes SSH/linger column shifting.
  * **New/remaining defect:** It does not check `Class`, so GDM's greeter session on `seat0` keeps `--auto` deferred indefinitely when nobody is logged in.

* **M6 (self-install hard error before writing timer/override) — CONFIRMED (with late-failure ordering issue; see Part 2 #5)**
  * **Mechanism:** `setup_automatic()` checks that `readlink -f "$0"` is a regular file starting with `#!` before `install`, and then asserts `[ -f "$installed_script" ] || error ...` before writing `$repo_override` or the systemd service/timer. Under `curl | sudo bash` on a fresh machine, it errors out before writing the timer or override.

* **M7 (RPM/DNF5 epoch comparison) — CONFIRMED**
  * **Mechanism:** `restore_rpmfusion()` compares `rpm -q --qf '%{EPOCHNUM}:%{VERSION}-%{RELEASE}\n'` against `dnf repoquery ... --qf '%{epoch}:%{version}-%{release}\n'` (both emit `0` for epoch-less packages) and uses `sed -n 1p` instead of `head -1` to avoid SIGPIPE under `pipefail` on multilib packages.

* **M8 (`set -E` subshell `ERR` trap deduplication) — CONFIRMED**
  * **Mechanism:** `on_error()` checks `[ "$$" = "$BASHPID" ] || exit "$rc"`. Because `$$` stays the main shell PID while `$BASHPID` changes in subshells/command substitutions, subshells exit silently without calling `notify_users`, and the parent notifies once.

* **L10 (`cleanup()` honest messages & safe default) — PARTIALLY CONFIRMED (promotes unverified/broken kernel; see Part 2 #2)**
  * **Mechanism:** `cleanup()` differentiates between a verified `$new_kernel` and an incomplete/failed transaction, and no longer falsely claims the old kernel still has a working driver. However, its verification check is incomplete (signer-only).

* **L11 (negativo17 checksum every run, `local` in `prune_kernels`, regex-safe signer grep) — PARTIALLY CONFIRMED**
  * **Mechanism:**
    1. `sha256sum -c` on `$nvidia_repo_key` is outside the `if [ ! -f "$nvidia_repo_key" ]` block — runs every invocation. **Confirmed.**
    2. `other_keys` uses `grep -vxF -e fedoraca -e "$expected_signer"` (fixed-string, whole-line) — **Confirmed.**
    3. `installed_versions` in `prune_kernels()` is now `local -a`, **but** the post-red-team loop `for name in ...` introduced a new unlocal variable `name` (low impact, as `name` is not live across the call sites).

* **L9 (flock fd 9 inheritance) — ACCEPTED RESIDUAL** (unchanged, as documented).

* **Post-red-team `prune_kernels` change (queue only installed packages) — CONFIRMED**
  * **Mechanism:** Checks `rpm -q "$name-$k" >/dev/null 2>&1 && pkgs+=("$name-$k")` for each package name before passing `"${pkgs[@]}"` to `dnf -y remove`. Safe under `set -e`/`set -E` because `rpm -q` is on the LHS of `&&`. (`kernel-devel-matched` is omitted from the list, though DNF removes it automatically as a reverse dependency of `kernel-devel-$k`.)

---

### Part 2: New Bugs Introduced & Material Issues Missed (Ranked by Severity)

#### 1. [HIGH] `interactive_session()` defers `--auto` forever at the Fedora Workstation GDM login screen
* **Location:** `interactive_session()` (`Seat` check) and the `--auto` guard.
* **Mechanism:** On Fedora Workstation (the script's target), GDM runs a greeter session (`User=gdm`, `Class=greeter`) attached to `seat0` whenever no user is logged in. `loginctl show-session "$s" -p Seat --value` returns `seat0` for that greeter session, so `[ -n "$seat" ] && [ "$seat" != "-" ]` succeeds and `interactive_session()` returns `0`.
* **Impact:** The daily `--auto` timer will skip updates both when a user is logged in *and* when the machine is idle at the GDM login screen—effectively disabling unattended updates on Fedora Workstation.
* **Fix direction:** Also query `-p Class --value` (and optionally `-p State --value`) and only treat `Class=user` (or `user-early`) sessions that are not `closing` as active desktop sessions.
* *(Note: Standard Fedora Workstation/GDM `systemd-logind` behavior; cannot be executed directly from the script text alone.)*

#### 2. [HIGH] `cleanup()` promotes `$new_kernel` as default and reports a "working driver" even after a version-mismatch or `dracut` failure
* **Location:** `cleanup()` and the post-`dnf do` verification block (`grubby` / `dracut`).
* **Mechanism:**
  1. `grubby --set-default "/boot/vmlinuz-$new_kernel"` is executed *before* `dracut --force --kver "$new_kernel"`.
  2. If `modinfo -k "$new_kernel" -F version nvidia` fails (calling `error "Installed driver has the wrong version."`) or `dracut --force --kver "$new_kernel"` fails, `updating` is still `yes`, so `cleanup()` runs.
  3. `cleanup()` checks **only** `modinfo -k "$new_kernel" -F signer nvidia = "$expected_signer"`. It does not check `version = "$new_driver"` and does not check `-s "/boot/initramfs-$new_kernel.img"` (unlike the C2 check, which explicitly checks for the initramfs).
* **Impact:** A failed version check or failed/missing initramfs still results in `cleanup()` setting `$new_kernel` as the default boot entry and telling the user `"kernel $new_kernel has a working driver and is now the default."`
* **Fix direction:** Run `dracut --force --kver "$new_kernel"` *before* `grubby --set-default "/boot/vmlinuz-$new_kernel"`, and have `cleanup()` require matching `signer`, matching `version`, and `-s "/boot/initramfs-$new_kernel.img"` (or track a `verified=yes` flag set only after `dracut` succeeds).

#### 3. [MEDIUM-HIGH] C2 repair path is silently short-circuited when `$state/image` matches `$image_id`
* **Location:** `pending_kernels` repair loop vs. `if [ "$(cat "$state/image" ...)" = "$image_id" ]`.
* **Mechanism:** If the default kernel is broken or missing its driver/initramfs while `$state/image` already holds the current `$image_id` (e.g., user ran the script's own suggested `grubby --set-default /boot/vmlinuz-$old_kernel` after an update finished, or the initramfs was later lost, and then re-ran the script to repair), the C2 loop prints `"Continuing with the update to repair this..."` and `break`s—only for the `$state/image` check 25 lines later to print `"Already up to date."` and `exit 0` without repairing the default kernel or regenerating the initramfs.
* **Fix direction:** Set a `repair=yes` flag inside the C2 warning branch and skip the `$state/image` fast-path when `repair=yes`.

#### 4. [MEDIUM-HIGH] `--restore` fails on Fedora Workstation's default third-party `rpmfusion-nonfree-nvidia-driver` repo
* **Location:** `restore_rpmfusion()`, `--from-repo=rpmfusion-nonfree,rpmfusion-nonfree-updates`.
* **Mechanism:** Fedora Workstation's built-in "Third-Party Repositories" toggle enables `rpmfusion-nonfree-nvidia-driver` (not `rpmfusion-nonfree` or `rpmfusion-nonfree-updates`). In `restore_rpmfusion()`:
  * `[[ "$repolist" == *"rpmfusion-nonfree"* ]]` passes.
  * `rpmfusion_repos=(--repo='rpmfusion-nonfree*' ...)` finds the shared packages in `rpmfusion-nonfree-nvidia-driver`.
  * Then `actions+=(--from-repo=rpmfusion-nonfree,rpmfusion-nonfree-updates)` restricts the transaction to two repo IDs that are not enabled, causing `dnf do` to fail.
* **Fix direction:** Use `--from-repo='rpmfusion-nonfree*'` (consistent with `rpmfusion_repos`) or include `rpmfusion-nonfree-nvidia-driver` in the list.

#### 5. [MEDIUM] M6 self-install failure happens at the very end of the script, after mutating the system
* **Location:** `setup_automatic()` called at the end of the script (after `dnf upgrade`, `dnf do`, `dracut`, `prune_kernels`, and writing `$state/image`).
* **Mechanism:** On a first run via `curl ... | sudo bash`, the script performs the entire Fedora upgrade and Universal Blue driver installation, writes `$state/image`, and only *then* calls `setup_automatic()`, which aborts with `error "Cannot enable the daily timer..."` before writing `$repo_override`.
* **Impact:** The machine is left with the Universal Blue driver installed but *no* DNF kernel exclusion (`80-fortnite-on-linux.repo`), so the next GNOME Software or `dnf upgrade` run will install a mismatched kernel and break NVIDIA unless the user downloads the script and re-runs it.
* **Fix direction:** Validate self-installability (when `auto=no` and not `--restore`) up front before making any system changes.

#### 6. [LOW] Minor defects in newly edited regions
* **`remove_automatic()` fallback policy edit:** Uses `json.dump(doc, open(tmp, "w"), indent=2)` without a `with` context manager (relies on CPython refcounting to flush/close before `os.replace`) and does not run `restorecon /etc/containers/policy.json` after `os.replace`, unlike `setup_image_verification()`.
* **`prune_kernels()` unlocal `name`:** The post-red-team `for name in ...` loop forgot to include `name` in `local keep=... k pkgs=()`. Same for `self_source` in `setup_automatic()`. (Neither clobbers a live global today, so low severity.)