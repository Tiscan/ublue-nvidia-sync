# Red-team review of ublue-nvidia-sync.sh v0.2.0

**Verdict:** I found no Critical bug, and no scenario where D4 or D5 removes the running kernel or the only kernel with a driver. The serious problems are in unattended behaviour (interruption, notifications nobody sees), in pruning down to a single kernel, and in D4 judging "uBlue has no driver" from local state before it has asked uBlue. Nothing here was executed; all findings come from reading the text.

## High

**H1. An unattended run can be interrupted mid-transaction, and the session check happens only once.**
- `interactive_session` is checked at start, but the run then does a full `dnf upgrade` plus the kernel transaction under `Nice=10` and `IOSchedulingClass=idle`.
- With `Persistent=true`, a machine that was off overnight fires the job up to 2h after boot, often while it sits at the greeter.
- If the user logs in mid-run, libraries are swapped under a live session, which is exactly what D2 exists to prevent.
- If the user powers off, dnf is killed mid-transaction; so does `TimeoutStartSec=2h`.
- Recommendation: hold a shutdown/sleep inhibitor (`systemd-inhibit`) around the transactions and re-check the session immediately before `dnf do`.

**H2. Timer-mode notifications reach almost nobody.**
- `--auto` only proceeds when no seated user session exists, and `notify_users` only reaches users with a live session bus.
- So "update failed", "reboot before starting games" and D4's "Removed a kernel" are sent to an empty room, and they are transient.
- Combined with the kernel exclusion, a persistently failing timer (rotated pin, negativo17 down) silently freezes the kernel.
- Recommendation: persist the last outcome in `$state` and surface it from the deferral path (which runs daily while someone is logged in) or at next login.

**H3. Pruning leaves a single kernel after a driver-only update.**
- Scenario: installed K1 and K2, running K2, and uBlue ships a new driver for K2, so `new_kernel == old_kernel`.
- After the transaction, `keep` is {K2}; K1 is removed.
- The machine now has one kernel, whose on-disk driver has just been replaced and never booted.
- The same happens in the pre-flight prune. D5 does not help, because `good` is also K2.
- Recommendation: always keep at least two installed kernels, regardless of driver state.

## Medium

**M1. D4 decides "uBlue has no driver" before the image is pulled.**
- The test is only "no nvidia module is installed locally".
- Scenario: nouveau or a fresh RPM Fusion install, running K1, and `dnf upgrade` just installed K2 without a reboot (or akmods has not built yet).
- K2 is declared stale and the user is told uBlue has not built for it, which is unverified and often false.
- Declining aborts the whole script through `confirm`, so the user cannot install at all without accepting.
- If uBlue does have K2, the script removes it and reinstalls it minutes later.
- Recommendation: run the removal half after `new_kernel` is known and skip any kernel equal to `new_kernel`. Make declining mean "skip", not `error`.

**M2. The D4 boot-default fix treats "not uBlue-signed" as "no driver".**
- It triggers on `old_driver != none`, which is also true for a working RPM Fusion driver.
- Scenario: first run on RPM Fusion, running K1, default K2 with a working akmods module.
- The default is flipped to K1 with the message "has no Universal Blue driver".
- If the user then declines the switch, or uBlue lags, the script exits with "Canceled, nothing was changed" although the default changed and kernels may have been removed.
- Conversely, when the running kernel is driverless the fix is skipped entirely, so the stated invariant does not hold. The later repair block usually catches that case.
- Recommendation: gate the fix on `old_signer = expected_signer` and correct the cancel message.

**M3. The "Fedora Project" vendor check does not mean "came from the Fedora repos".**
- As far as I know, official Koji builds and updates-testing kernels installed by hand carry the same vendor. Only scratch and COPR builds differ.
- Scenario: running K2 with the uBlue driver; the user installs K3 from Koji to test a fix. The next timer run removes it without asking.
- Recommendation: use dnf's `from_repo` or install reason. In `--auto`, consider fixing the default and warning only.
- The comment "nothing else is allowed to be erased" is wrong: `dnf remove` always takes dependents with it (`kernel-devel-matched`, third-party `kmod-*` for that kernel).

**M4. Kernels D4 spares are not spared later.**
- `prune_kernels` has no vendor or foreign-signer check.
- Scenario: running K2, scratch build K9 installed (D4 warns and leaves it). uBlue ships K3. Post-transaction prune keeps {K2, K3} and removes K9.
- Before that, `installonly_limit=2` sees K2, K9 and incoming K3. It will either erase K9 or conflict with installing K3; I could not determine which.

**M5. D1 writes the policy but never proves it is the effective one.**
- containers-policy uses the most specific matching scope. An existing entry for `ghcr.io/ublue-os/akmods-nvidia-open` would bypass the new one.
- I believe a `$HOME/.config/containers/policy.json` for root overrides the `/etc` file, which would also bypass it.
- Recommendation: use a dedicated policy file (default reject, this one scope) passed to `podman pull --signature-policy`, if your podman supports that flag. That removes the merge, the backup and the restore surgery. Otherwise assert the effective policy after the merge.

**M6. The default is deliberately pointed at a driverless kernel for a window.**
- After the transaction, `grubby --set-default old_kernel` runs before `depmod` and `dracut`.
- By then the old kernel has lost its module, while kernel-install has already built an initramfs for the new one.
- A SIGKILL or power loss in that window boots a driverless default. It self-heals only on the next run, which is deferred if the user is logged in.

**M7. Deferral may never clear.**
- `interactive_session` ignores session `State`.
- I believe logged-out sessions with leftover processes can stay in `closing` with seat and class intact; if so, the timer defers forever.
- Seatless GPU sessions (Sunshine, headless remote desktop) are not protected at all.

## Low

- **Signer check is a string comparison.** `modinfo -F signer` reads a name, not a verified signature. "No signer" also covers a stale `modules.dep` and unsigned modules, and D4 would call such a kernel driverless.
- **`--restore` overwrites the policy with an old backup.** It copies the first-run backup over `policy.json`, discarding later changes. The surgical removal alone is enough.
- **Corrupt policy becomes accept-anything.** A `policy.json` that fails to parse is replaced with an `insecureAcceptAnything` default.
- **Early self-install guard is weaker than the late one.** It checks only `-f`. `cd /usr/bin; curl … | sudo bash` resolves `$0` to `/usr/bin/bash`, passes, and fails at the very end on the shebang test, which is the outcome the guard exists to prevent.
- **`on_error` can call an undefined function.** It calls `notify_users` without the `declare -F` guard, and it can fire before that function is defined.
- **Deferral counter is fragile.** Non-numeric content in `$state/deferrals` aborts under `set -u`.
- **Lock can outlive the script.** Children inherit fd 9, so a daemon started by a scriptlet would hold the lock.
- **Timer is re-enabled on every manual run.** This overrides a user who disabled it on purpose.
- **Hard dependency on negativo17.** Every kernel update loads that repo for one optional package.
- **Any tag in the repository is accepted.** `matchRepository` allows any signed tag; the kernel and driver version checks limit the damage.

## What is right

- The `$$`/`BASHPID` guard in the ERR trap, and keeping `error()` out of command substitutions.
- The `A && B` and `A || B` forms inside loops and functions are all safe under `set -e`; I found no errexit landmine in D4 or D5.
- D1 fails closed, replaces atomically, backs up once, and handles the empty-list case on restore.
- D3's `readlink -f` comparison is correct, including when the target does not exist yet.
- D4 never touches the running kernel or a kernel with any module.
- D5's logic is correct. It only matters in the pre-flight prune, because afterwards the single `kmod-nvidia` package always belongs to `new_kernel`.
- D6 is right.
- `--allowerasing` is restricted to the interactive switch, automation is torn down only after a verified restore, and the pending/repair logic holds up.

## Test harness gaps

- **No errexit coverage.** Tests run with `set -uo pipefail`, without `-e`, `-E` or the ERR trap.
- **D1 is untested.** The path is hard-coded in the heredoc, so idempotence, an existing scope, corrupt JSON, backup-once and restore removal cannot be exercised.
- **D3 and D6 are untested.**
- **D4 cases missing:**
  - `old_driver=none`
  - a foreign-signed default kernel (M2)
  - declining the prompt (`confirm` is stubbed to a no-op)
  - a failing `dnf remove`
  - mixed vendors (the shim returns one vendor for every kernel)
- **D5 cases missing:**
  - `new == old` (H3)
  - pre-flight with `new_kernel` not installed
  - The existing D5 test models a state that cannot occur after the transaction.
- **Shims are too forgiving.** `modinfo` ignores `-F` and always exits 0; `dnf` always succeeds.
- **The main flow is untested.** Nothing covers the pending/repair state machine, `cleanup`, the fast paths or the restore action builder. That logic is top-level code and would need to move into functions to be testable.
- **The module-matcher test re-implements the loop** rather than running the extracted code.

## Could not verify

- **PackageKit/GNOME Software and `repos.override.d` (potentially High).** If PackageKit on your target releases still uses the libdnf (DNF4) backend, it ignores `repos.override.d`. GNOME Software would then install driverless kernels, contradicting the script's own message. Check with `pkcon get-updates`.
- **Glob support.** Whether `disable_excludes` accepts globs (`updates*`), and whether dnf5 errors on `--disable-repo='rpmfusion-nonfree*'` when no such repo exists (fresh nouveau machine).
- **`installonly_limit`.** How dnf5 behaves when the incoming kernel is not the newest (M4).
- **uBlue image contents.** The layout (`/rpms/nvidia`), whether `kmod-nvidia` is really the package name, and whether its scriptlets run depmod.
- **System behaviour.** GRUB's fallback when the saved default entry is removed, and `closing` session behaviour on your systemd.
