# Round 3 verification of v0.2.3

**Verdict:** seven of the eight fixes do what is claimed and close my scenarios; G4 is the exception, because it now deletes a still-valid reboot notice in one case. Nothing Critical or High. I did not run the script or the tests; everything below is from reading the text.

## 1. Fix status

| Fix | Status | Mechanism |
|---|---|---|
| G1 (M-1) | Complete | With `[A, R]` installed and `new` not installed, `kept` = 1 (R) + 1 (incoming) = 2, so the floor is skipped and A is pruned. With `new == old` the kernel is installed, so there is no +1, `kept` = 1 and the floor applies. The `${new_kernel:-}` guard is dead: `keep=("$old_kernel" "$new_kernel")` already trips `set -u` two lines earlier. |
| G2 (H-1) | Closes H-1, side effects in N2 | The `--notice` block is safe under `set -e`: every failing test is inside a `&&`/`||` list, and a failing `notify-send` skips `touch` and falls to `exit 0`. `-nt` is true when the stamp is missing. The desktop entry is valid (Type, Name, absolute Exec, mode 755). `remove_automatic` deletes it. |
| G3 (M-2) | Complete | The prefix assignment on a bash function is scoped to the call and restored afterwards. `persist_notice` is defined globally before `notify_users` exists, and `error()` only calls it behind `declare -F`, so there is no `set -u` hole. |
| G4 (M-3) | Not complete | See N1 and N3. |
| G5 (M-4) | Complete | `|| true` is inside the substitution, after the pipeline, so pipefail's status is swallowed. The pipeline is in a `||` list, so the ERR trap does not fire in the subshell. `local from` is declared separately, and an empty value takes the "unknown" branch. |
| G6 (M-5) | Complete | The `old_signer` gate returns before the prompt and the `dnf remove`. If `/dev/tty` cannot be opened, the redirection fails, `read` never runs, and `|| answer=` gives "no" without tripping `set -e`. Declining returns 0. |
| G7 (L-1, L-2) | Partly | See section 3. |
| G8 (L-3) | Complete | The echo precedes the notification. |

No fix is claimed for L-4 and L-5, so I treat them as still open.

## 2. New findings

### Medium

**N1. G4 deletes a valid "reboot needed" notice after a driver-only update.**
- Night 1: a driver-only update runs (`new_kernel == old_kernel`), writes `state/image` and stores the reboot notice.
- Night 2, still nobody logged in: the pending-kernel loop hits `continue` because kmod-nvidia's kernel is the running one. Nothing is pending and `repair=no`.
- The run reaches the first fast path (`state/image == image_id`) and executes `rm -f "$state/notice"`.
- The user then logs in to a loaded module that no longer matches the on-disk userspace, with no notice.
- The second fast path has the same hole, because `old_driver` is read from disk, not from the loaded module.
- A kernel update is unaffected: the pending-reboot exit comes before the removal.
- Possible fix: remove only failure notices there, or skip the removal when `/sys/module/nvidia/version` differs from the on-disk version.

### Low

**N2. G2 and the old flush now show the same notice twice.**
- The autostart entry shows it at login and touches the stamp. The user cannot remove the file.
- The next timer tick finds the session and `flush_notice` shows it again to everyone.
- If the user rebooted in between, the second showing says "Reboot before starting games" after the reboot.
- The same stale notice appears at first login if the machine was rebooted from the greeter. Nothing compares the notice against boot time.

**N3. G4 invalidation is uneven.**
- In a timer run, `audit_newer_kernels` stores "Removed a kernel without a driver". If the same run then reaches "Already up to date", it deletes that notice minutes later, so nobody ever sees it.
- The pending-reboot exit and the one-call grubby-repair exit are also successful runs but leave an earlier failure notice in place. For example: a reboot notice, then a network failure overwrites it, then the next night takes the pending exit. The user sees "update failed" and the reboot information is gone.

**N4. The floor in `prune_kernels` keeps every kernel, not "the newest other".**
- When `kept < 2`, the loop appends every installed kernel not already kept. The comment describes one.
- A driver-only run with three or more kernels therefore prunes nothing.
- In the pre-flight, a driver-only update with a low `/boot` still fails with "need ~400 MB for the new kernel", although no kernel is being installed.
- This may predate v0.2.3; it sits inside the changed region and no test covers it.

**N5. `/etc/xdg/autostart` is written without `mkdir -p`.**
- Every other target directory is created first.
- If it is missing, `set -e` aborts `setup_automatic` after the service file but before the timer is written and enabled. That happens at the end of an update that has already been applied.

**N6. Silent no-show cases in `--notice`.**
- If `mkdir -p` on the cache directory fails, `set -e` exits before the notification.
- If the notice file is unreadable (root umask 077), `[ -s ]` passes on a searchable directory but both `sed` calls return empty. `notify-send` then fails on every login.

## 3. Tests

**Real and non-vacuous:**
- Pre-flight prune (it fails on the v0.2.1 logic).
- RPM Fusion default test (the default now points at the driverless newer kernel).
- RPM Fusion "left in place".
- Persist, flush and echo with the extracted `notify_users`. This is safe even if the host has `notify-send`, because the loginctl shim returns nothing for `list-users`.
- The four `--notice` runs against the real script.

**Problems:**

- **T1. Origin-query failure test is vacuous.** `tests.sh` runs with `set -uo pipefail` and no `-e`. Without `|| true`, the assignment simply yields an empty `from` and returns 0, so the test passes on the unfixed code. It needs `set -eE` (ideally with the ERR trap) in that subshell.
- **T2. Driver-only prune test never reaches the floor.** `modinfo` still says 7.3.8 has the uBlue driver, left over from the pre-flight case. So 7.3.8 is kept through `good`, `kept` is 2, and the test passes with the floor deleted. Setting the mock to `7.3.9-100… ublue kernel` fixes it. No test anywhere enters `kept < 2`. A three-kernel case would also expose N4.
- **T3. The decline test blocks when run from a terminal.** `/dev/tty` opens, `read` waits, and the prompt goes to stderr, which is redirected into `audit.out`. The result is an invisible hang, and typing "y" makes it fail. It only passes without a controlling terminal. Run it under `setsid` or make the tty path overridable.
- **T4. Callers of `persist_notice=no` are not tested.** The deferral test still mocks `notify_users`, and `state/notice` is absent when it runs, so `flush_notice` returns on its first line. Removing `persist_notice=no` from the deferral block or from `flush_notice` would fail nothing.
- **T5. The `--notice` test inherits `XDG_CACHE_HOME`.** If it is set, the stamp is written into the developer's real cache. Unset it in `run_notice`.
- **T6. No test for N1.** Nothing covers a fast path with a notice present.

## 4. Could not verify from the text

- Whether the notification service is up when the autostart entry fires. If it is not, `notify-send` fails, the stamp is untouched and the first showing falls back to the next timer tick.
- That `/etc/xdg/autostart` exists on every target install (N5).
- The mode of `$state` and the notice file under a non-default root umask (N6).
- The `%{from_repo}` values DNF5 reports for kernels installed through `updates-archive`.
- The timestamp resolution of bash `-nt` on the target filesystem. It only matters if a notice is rewritten in the same tick as the stamp.
