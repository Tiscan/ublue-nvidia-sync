# Round 5 review of v0.2.5: fix verification and kernel-handling pass

Everything below is from reading the text; I did not run the script or the tests. There are no Critical or High findings. There are two Medium and eight Low findings; P2 is incomplete and P7 is partly done.

## 1. Fix verification

| Fix | Verdict | Mechanism |
|---|---|---|
| P1 (M1) | Complete | `error` and `on_error` pass `failure`, the final call passes `reboot`, the audit call defaults to `info`, and the deferral nag is not stored. A failure writes only `notice.failure`, so `notice.reboot` survives. Each kind has its own stamp. |
| P2 (L1) | **Incomplete** | `rm -f` is correct and all four early exits call it. The full-update success path does not (see L1 below). |
| P3 (L2) | Complete | Under `pipefail` a failing `getent` fails the pipeline, `|| true` absorbs it, `home` is empty and the user is skipped. No ERR fires because it is inside a `||` list. |
| P4 (L3) | Complete | The `A || B || continue` chain is right, and a missing `find` or vanished file gives empty output, so the notice is treated as fresh. In `flush_notice`, even if the ERR trap fires in the substitution subshell, `on_error` only exits that subshell. `-mtime +7` means 8 days or more, which is harmless. |
| P5 (L4) | Complete | `${XDG_CACHE_HOME:-…}` treats empty as unset, and `HOME` is passed explicitly. |
| P6 (L5) | Complete | A notice pending in the old format at upgrade time is dropped unseen; the old `…seen` stamp is orphaned. Both are acceptable. |
| P7 (M2) | Partly | The `[ -z "$shown" ]` check, the end-to-end `--notice` run and the empty-loaded case are real. Gaps are listed under M2. |
| P8 (T-c) | Complete | Under `setsid` with no controlling terminal, opening `/dev/tty` fails, `read` returns non-zero and `answer=` takes the "no" path. No later bare call reaches the prompt: each has `auto=yes`, an empty stale list, or the RPM Fusion gate. |

No fix introduces a new bug that I can find.

## 2. Changed regions

- **`--notice` loop under `set -e`:** the `[ … ] && [ … ] && continue` inside the `if` is safe. Bash does not exit when a compound command fails because of a command whose failure was being ignored.
- **`chmod 644 "$state"/notice.*`:** the glob always matches, because the `printf` just created a file; if the `printf` fails, errexit fires first. Stray `notice.*` files also get chmod'd, which is harmless.
- **Stamp write:** `notify-send … && touch "$stamp"` exits the loop under `set -e` if `touch` fails (cache directory exists but is not writable). The remaining kinds are then not shown. This is adjacent to your accepted cache-directory residual; I list it as L5.
- **Readers and writers:** I found no reader of the old single file and no writer without a kind suffix.

## 3. Findings

### Medium

**M1. `prune_kernels` and `installonly_limit=2` remove kernels the audit just promised to keep.**
The keep list is running, new, newest-with-uBlue-driver, plus the floor. The audit's exemptions are not in it. Three cases:

- **Non-Fedora kernel.** Running K1 (uBlue driver), Koji build K3 installed on purpose, image carries K2. The audit prints "leaving it alone". The transaction or the post-transaction prune then removes K3, unattended.
- **Declined removal.** Same layout with a Fedora K3. The user answers N and sees "Keeping them". The prune removes K3 minutes later under "Removing old kernels".
- **Foreign-signed module.** A newer kernel with a module signed by another key gets a warning from the audit and is then pruned.

The machine still boots K2 with a driver, so this is not a boot-safety bug. It is unattended removal of a kernel the script said it would not touch. The exemptions need to reach the prune, or the messages should not promise them.

**M2. Tests: the boot-critical code has no coverage, and several notice checks are weak.**

- **Untested kernel paths.** Nothing exercises the `cleanup` trap's decision, the pending/repair loop, or the order of `set-default old`, depmod, verify, dracut, `set-default new`. All of them extract the same way the deferral block does, and run against the existing grubby and modinfo shims.
- **Call sites of `clear_failure_notice`.** They are not tested, which is why L1 survived.
- **Failure file never asserted.** No test checks that `notify_users … failure` creates `notice.failure`. The "failure kept apart" test passes even if that write does nothing.
- **Shell options.** The tests source `notify_users` without `nullglob` or `set -e`, so the chmod glob is not run under the script's real options.
- **`--notice` gaps.** Not exercised:
  - The "reboot done, skip" branch of the inlined comparison. The test comment says it is stubbed, but it is not; a `sed` on the `/sys` path, like the one for `state=`, would cover it.
  - The 7-day skip for info notices.
  - `XDG_CACHE_HOME=` set to empty; the test unsets it instead.
  - A failing `notify-send` leaving no stamp.
- **`notice_reboot_done`.** The main real case is missing: module loaded, nothing on disk for the running kernel (a kernel update awaiting reboot).
- **Shared grubby log.** "Default boot kernel corrected" reads a log that the decline run already wrote to. Truncate it between the two runs.
- **Non-hermetic prune cases.** The first three prune cases run before the modinfo shim exists, so they call the host's `modinfo`.
- **By-hand "y" answer.** Not tested; it needs a pty, for example via `script`.

**Can the dispatch loop be tested without a session bus? Yes.** Only the literal `/run/user/$uid/bus` blocks it. To cover it:

1. Rewrite that path with `sed`, as the test already does for `state=`.
2. Create a socket at the rewritten path with a Python one-liner.
3. Make the `loginctl` shim answer `list-users`. It currently prints nothing, so the loop body, including the P3 fix, never runs.
4. Add a `getent` shim and a `runuser` shim that records its arguments and execs the rest.
5. Point `installed_script` at the temp copy.

That covers skipping on a failed lookup, skipping without a socket, the `HOME` and empty `XDG_CACHE_HOME` hand-off, the stamp landing in the user's cache, and `|| true` on a `runuser` failure under `set -eE`.

### Low

- **L1. P2 gap: a full successful update does not clear the failure notice.** There is no `clear_failure_notice` after "Update finished!". Night 1 fails, night 2 updates fully. A user who did not log in between sees "update failed, run it by hand" beside "updated, reboot". It self-heals on night 3 through the pending-reboot exit. The same applies after a by-hand full update over SSH.
- **L2. The image-ID fast path does not check that a driver is installed.** If `kmod-nvidia` is removed by something else while `$state/image` still matches, every run says "Already up to date" with no driver. The second fast path checks `old_signer`; the first does not.
- **L3. Both `dnf -y remove` calls may also remove unused dependencies.** This applies if DNF5's default `clean_requirements_on_remove` behaves as I expect. Removing the last `kernel-devel` could then take a toolchain that was pulled in as a dependency. That contradicts the comment "nothing outside this kernel's dependency tree". I could not verify this.
- **L4. Two messages are inaccurate.**
  - The final message advertises `grubby --set-default` for the old kernel. The next run treats that as a broken default and flips it back with "Repaired".
  - `confirm` says "Canceled, nothing was changed" at the 32-bit prompt. By then the rest of Fedora is upgraded and the audit may have removed kernels.
- **L5. A failed `touch "$stamp"` aborts the `--notice` loop** (see section 2).
- **L6. Pre-flight prune edge cases.**
  - It counts the incoming kernel as kept. If the transaction then fails, one kernel remains. It is the running one with its driver intact, so the machine boots.
  - The boot default is not in the keep list. This only matters before the switch from RPM Fusion; GRUB falls back to the first entry.
- **L7. `flush_notice` on a first install or upgrade run.** It calls an `$installed_script` that does not exist yet or is still the old version. The result is stderr noise only.
- **L8. Possible double display.** A user with a bus but no seat gets the live notification and the stored one at next login, because the live path writes no stamp.

## 4. Kernel scenarios

K0 < K1 < K2 < K3. "Driver" means a module signed by Universal Blue.

| Scenario | What the script does | Boots with driver? |
|---|---|---|
| Running K1 with driver; Fedora K2 is default and driverless | Audit sets default to K1 first, then removes K2 | Yes |
| Same, user declines the removal | Default is still corrected to K1 | Yes (K2 later pruned, see M1) |
| Default entry removed by something else | Empty default is skipped by the audit. In the pending loop it reads as "no driver", so repair points the default at the intact pending kernel | Yes when the pending kernel is intact |
| Normal update K1 to K2 | Default goes to K1, then verify and dracut, then K2 | Yes on K2; K1 boots without a driver, by design |
| Power loss between the two `set-default` calls | Boots driverless K1; next run repairs the default to K2 with one grubby call | After the next run |
| Transaction fails before changing anything | `cleanup` takes the else branch; nothing moved | Yes (K1) |
| Transaction partly applied, K2 verified with initramfs | `cleanup` makes K2 the default | Yes |
| Driver-only update fails early (K1 = new kernel) | Version mismatch keeps `cleanup` from promoting anything | Yes |
| Post-transaction signer or version check fails | Default stays on driverless K1 | Boots without a driver; near-unreachable, the same RPM was verified before the transaction |
| Running driverless K2, driver on K1 | Default K1: "waits for reboot". Default K2: repaired to K1 | Yes after reboot |
| Driver-only update with only K0 and K1 installed | Floor keeps K0 | Yes |

Other points from this pass:

- **Audit gates.** After any kernel update awaiting reboot, `old_signer` is empty, so the audit neither moves the default nor removes anything, and the pending loop takes over. I found no path where the audit removes the running kernel, a kernel with a uBlue module, or the kernel it just made default.
- **Prompt exit codes.** Declining, EOF and a failed `dnf remove` all return 0. A grubby failure aborts before anything is removed.
- **Retry after a partial failure.** The repair fall-through's transaction is a no-op for already-installed packages. The retry works because depmod, the checks and dracut run again, not because anything is reinstalled.

## 5. Could not verify

- How DNF5 picks the victim under `installonly_limit=2` when a newer non-running kernel exists (M1 holds through the prune either way).
- Whether `dnf5 do` exits 0 on "Nothing to do"; the retry path depends on it.
- DNF5 autoremove behaviour on `remove` (L3).
- What `grubby --default-kernel` returns for a dangling saved entry.
- That `kmod-nvidia` requires its exact kernel and runs depmod in its scriptlets.
- Whether bash fires the ERR trap inside a substitution in an `if` condition (harmless either way).
- `setsid --wait` behaviour in your CI environment.
- That the text is actually "v0.2.5"; it carries no version string.
