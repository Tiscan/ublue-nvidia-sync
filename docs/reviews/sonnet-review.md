# Audit of findings 1–7

## Finding 1: /boot exhaustion
**Verdict: CONFIRMED in mechanism, with overstated numbers.**

- **Mechanism.** The Fedora/updates override excludes kernel packages, so no other `dnf` transaction ever installs a kernel. The script's own transaction runs with `--setopt=installonly_limit=0`, which means unlimited. Nothing prunes anything, and the comment "old kernel is kept" is intentional. Normal Fedora pruning (limit 3) never fires, so old kernels accumulate by design.
- **Overstated.** "Guaranteed eventual" holds only if the user never runs `dnf remove --oldinstallonly` or similar, and only if /boot is a small separate partition. The default Fedora Workstation 1 GiB ext4 /boot qualifies, but some layouts don't have it. The 150–200 MB per kernel figure looks high. vmlinuz, initramfs, System.map, config and the BLS entry are more like 70–130 MB, so I can't confirm the number from the script. The practical horizon is a few months, depending on how often uBlue rebuilds.
- **Missed.** The failure happens in the middle of the dnf transaction (kernel-install and dracut scriptlets), not in a pre-flight step. That is the worst place for ENOSPC, and it will most often hit the unattended timer. Any prune routine must protect the running kernel, the new kernel and the boot default.
- **Severity.** Real, slow and likely. Plausible-high, not theoretical.

## Finding 2: updates-repo race
**Verdict: PARTIALLY CORRECT. The window is narrower than described and the failure is safe.**

- **Unverifiable from the script.** Whether Fedora's `updates` keeps only the latest kernel. The existence of `updates-archive` is consistent with that, but the script can't prove it.
- **Scenario correction.** "Fedora ships kernel N+1 before uBlue rebuilds" does not fail by itself. If the uBlue image is unchanged, `$state/image` matches and the script exits "Already up to date". Failure needs a new-to-this-machine uBlue image for kernel N after Fedora has superseded N. Examples are a first install in a lag window or a machine that was off for a while.
- **Failure mode.** The `dnf do` fails at resolution, before any change. The trap then re-sets the default kernel to the one it already is. It self-heals once uBlue catches up. This is transient and noisy, not damaging.
- **The proposed fix is partly pre-wired.** `disable_excludes='fedora,updates*'` already matches `updates-archive` if the repo is enabled. But the script never checks whether `disable_excludes` honors globs. In the restore path the glob form `rpmfusion-nonfree*` is used the same way. I can't verify glob support from the script text. If it were unsupported, the install path would already fail every time, which suggests the author tested it.
- **Severity.** Low to moderate, an edge case.

## Finding 3: `-y --allowerasing` unattended
**Verdict: PARTIALLY CORRECT.**

- **Confirmed.** The comment "DNF asks for confirmation" is false, because `-y` is passed in both manual and auto modes. The only human gate is `confirm()`, and it lists only the directly matched RPM Fusion names. It does not show what `--allowerasing` also drags out as dependents.
- **Overstated for `--auto`.** In auto mode, if any RPM Fusion packages exist, `confirm()` calls `error`. So the first-switch removal never happens unattended. In steady state `rpmfusion` is empty (the `kmod-nvidia-*` glob does not match the uBlue package named `kmod-nvidia`). `--allowerasing` can then only act on conflicts between old and new uBlue/negativo packages, for example a subpackage dropped from `/rpms/nvidia`.
- **Weak examples.** "Steam/Wine/Mesa" is speculative. Mesa doesn't depend on NVIDIA packages. Steam could only be affected through an explicit dependency on NVIDIA libs, which I can't verify.
- **Fix viability.** Dropping `--allowerasing` in `--auto` looks workable, since the replace-by-name case only occurs on a manual first switch.
- **Severity.** Low-moderate. The comment inaccuracy is certain, but the data-loss path is narrow.

## Finding 4: epoch / tilde in version comparison
**Verdict: MOSTLY REFUTED for the main flow; speculative for restore.**

- **Main flow.** All `sort -V` comparisons are on kernel `uname -r` strings, or on `modinfo -F version` versus `rpm -qp --qf '%{VERSION}'`. Both sides of the driver comparison are upstream NVIDIA version strings, not RPM EVRs, so epoch never enters. NVIDIA versions don't use `~`. Kernel versions don't carry epochs. GNU `sort -V` also handles `~` (it sorts before everything). The finding doesn't apply here.
- **Restore.** `have`/`want` are `VERSION-RELEASE` of same-named packages from different vendors. An epoch mismatch could in theory misclassify upgrade versus downgrade. I believe both vendors use Epoch 3, but I can't verify that from the script. Whether a misclassified `--action=upgrade` aborts or silently no-ops in DNF5 is also not verifiable from the script.
- **Severity.** Theoretical.

## Finding 5: half-switched states
**(a) CONFIRMED, and worse than stated.**
- `restore_rpmfusion` runs `confirm`, then `remove_automatic`, then `dnf`. `remove_automatic` deletes the timer, units, repo override, the installed script and `$state`, and force-removes the podman image.
- There is no EXIT trap on the restore path, because the trap is defined later. If dnf fails (network, a kernel-devel mismatch), the user can no longer re-run the installed script. The timer is gone and the Fedora-kernel exclusion is lifted. A later `dnf upgrade` can then install a Fedora kernel that has no uBlue kmod, while the uBlue packages are still installed.
- **Proposed fix caveat.** "Move `remove_automatic` after the transaction" would break restore. The restore transaction installs `kernel-devel-$kernel`, which the override excludes from `fedora` and `updates*`. Restore only passes `disable_excludes` for `rpmfusion-nonfree*`. So the current ordering is likely load-bearing, and reordering requires adding `disable_excludes` for Fedora repos.
- Also, `kernel-devel-$kernel` for the default kernel can hit the same updates-pruning problem as finding 2, and it fails after the teardown.

**(b) PARTIALLY CORRECT.**
- It is true that the old kernel's driver is gone after a transaction that has already run. But falling back to the old, known-bootable kernel is a defensible choice. It boots with nouveau/simpledrm, whereas a kernel with a failed signer or dracut check might not boot cleanly.
- The finding misses the real consequence. After a late failure, the next run reaches the `pending` check. `rpm -ql kmod-nvidia` shows the new kernel, which differs from the running `old_kernel`. The script prints "waits for a reboot" and exits 0. This repeats daily, silently, with the default pinned to a kernel that has no driver. The system never self-repairs, and the timer reports success.

**(c) CONFIRMED.**
- `notify_users` is called only on the final success path. Failures and the pending exit are journal-only.
- Severity is low alone, but it compounds with 1, 2 and 5b.

## Finding 6: supply chain
**Verdict: PARTIALLY CORRECT. The framing of the module checks is wrong, and one claim is probably wrong.**

- **Correct.** Userspace RPMs come from a mutable tag (`main-$fedora`) over registry TLS with default podman policy. The script has no cosign verification (not checkable from the script text).
- **"Kernel modules are verified" is overstated.** `modinfo -F signer` only reads signer metadata from the file. It is not cryptographic verification. The kernel's module loader against the enrolled MOK does the real verification at load time. The script's checks also look only at files matching `nvidia*.ko*`, not at the RPM's scriptlets, which run as root.
- **Real exposure is larger.**
  - Local RPMs installed through `dnf do` are not signature-checked (`localpkg_gpgcheck` defaults off).
  - The image's RPM scriptlets execute as root, and `nvidia-modprobe` is setuid. So image compromise equals root, not just "userspace libs".
  - I believe the uBlue akmods signing private key is published in the upstream repo, which would make MOK enrollment weak protection. I can't verify this from the script, so treat it as something to check.
- **negativo17 key.** The script sets `fedora-nvidia.gpgkey` but never sets `gpgcheck`. Whether signatures are checked depends on dnf's global default, which isn't asserted. With `-y`, the key import is auto-accepted. The fingerprint and rotation date are not verifiable from the script.
- **"nvidia-driver-selinux never receives updates" is likely wrong.** The package is named in `actions` on every install transaction, with the repo defined in that same command. Whether `do --action=install` upgrades an already-installed package in DNF5 isn't verifiable from the script. If it does, the package is refreshed on every script-driven update, and only plain `dnf upgrade` skips it. The script's upgrade step also deliberately excludes `nvidia-driver*`.
- **Severity.** Moderate as a genuine trust-root concern, though inherent to the design. The selinux-staleness point is negligible.

## Finding 7: brittle literals
**(a) Five modules: PARTIALLY CORRECT.** The count is brittle, but it fails closed and visibly. It is also the only completeness check, since the loop checks only the modules that exist. Removing it would lower safety. The module names are hyphenated (`nvidia-modeset`), not underscored. Low severity.

**(b) Hardcoded signer string: CONFIRMED but trivia.** The string appears in the other-keys filter, `old_signer` checks, the module loop and the post-install check. The public key is SHA-pinned, so it can't drift. This is a maintainability issue, not a bug.

**(c) kernel-devel never installed for the new kernel: CONFIRMED.** `kernels=` omits devel, and devel is excluded from Fedora repos. DKMS/akmods users (the script's own warning mentions v4l2loopback and VirtualBox) can't build for the new kernel. Moderate for those users.

**(d) Self-install: PARTIALLY CORRECT, mechanism probably wrong.**
- Under `curl | sudo bash`, `$0` is `bash`. `readlink -f bash` resolves against the cwd, not PATH, so `install` most likely fails with "cannot stat" rather than copying `/usr/bin/bash`. The `bash <(curl)` case similarly gives a nonexistent `/proc/.../fd/pipe:[n]` path.
- Either way the real problem is the same. `setup_automatic` runs last and aborts under `set -e`, after the update succeeded. The timer and override are never created, with a non-zero exit. If a bash binary did get copied, the timer's `--auto` would fail.

**(e) i686:** unverifiable from the script. The script removes RPM Fusion's i686 libs by name, so all arches go. It installs whatever is in `/rpms/nvidia`, so the outcome depends on what uBlue ships.

**(f) DNF5 assumptions:** valid but low today. Only `command -v dnf` is checked, and on DNF4 the `dnf do` step fails after the upgrade.

## What BOTH reviews may have missed

1. **pending-reboot dead-end** (see 5b). A late failure plus the trap leaves a permanent silent no-op with a driverless default kernel.
2. **Live-session breakage from the daily `--auto` timer.**
   - The transaction replaces kmod files for the running kernel and upgrades userspace libs while the user is logged in.
   - Modules not yet loaded (uvm, modeset, drm) can no longer be loaded on the old kernel.
   - New GPU processes hit driver/library version mismatches until a reboot.
   - `ConditionACPower` doesn't guard against active sessions.
3. **Permanent kernel pinning without staleness alerts.** The override blocks all Fedora kernels, security fixes included. If uBlue stalls, the machine stays on an old kernel with no notification. The script only warns when the new kernel is older than the running one.
4. **`pipefail` with `grep -q`.** `mokutil --sb-state | grep -q` and `dnf repolist | grep -q` can return 141 if the producer writes after grep exits. That would give a false "Secure Boot is disabled" or "RPM Fusion not enabled". The risk is low, since the output is small, but it is real.
5. **Restore removes any `@commandline` package matching `*nvidia*`.** This includes unrelated manually installed packages. The confirmation prints the list, but `--allowerasing -y` also removes dependents.
6. **Unverified kmod RPM scriptlets** (see 6). Only module files are inspected. Scriptlets and other files in the same RPM are not.
7. **Lock fd 9 is inherited by child processes** (dnf scriptlets, podman). A lingering child could hold the lock after the script exits. Minor.