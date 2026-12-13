# Round 4 verification of v0.2.4

**Verdict:** no Critical or High findings. K4, K5, K6 and T1, T2, T4, T5 are complete. K1, K2 and K3 do what is claimed and close N1, N2 and N3 as reported, but the single notice slot opens one new loss path (M1), and the new notice tests have a vacuous assertion and two untested paths. I read the text only; nothing was run.

## 1. Fix by fix

| Fix | Does what is claimed | Closes the scenario | Status |
|---|---|---|---|
| K1 | Yes. All four exits call `clear_failure_notice` in auto mode, and the kind is written and read consistently. | N1 and N3 as reported. | Complete as claimed; see M1, L1, L3. |
| K2 | Yes. Works for kernel+driver updates (before reboot the running kernel has no module on disk, so the comparison fails) and for driver-only updates (loaded version differs from disk). | N1/N2 "stale after reboot". | Complete; fails towards showing when the module is not loaded. |
| K3 | Yes. Flush only echoes and delegates to `--notice`, so both paths share the stamp. | N2 double display. | Complete; see L2, L4. |
| K4 | Yes. `extra` ends as the newest installed kernel not in the keep list, and only when fewer than two are kept. | N4. | Complete. |
| K5 | Yes. | N5. | Complete. |
| K6 | Yes. The notice is made readable; a failed cache mkdir exits silently. | N6 for the unreadable case. | Complete. A user whose cache directory cannot be created is still never shown the notice, by design. |
| T1 | Yes. Under `set -eE` with pipefail, a missing `|| true` on the origin query would abort the subshell. | — | Complete. |
| T2 | Yes. Both cases fail without the floor or with the old keep-everything floor. | — | Complete. |
| T3 | Yes. Under `setsid` the `/dev/tty` open fails and the decline branch is taken. | — | Complete; see T-c. |
| T4 | Yes. Dropping the `persist_notice=no` prefix fails the test (unbound variable under `set -u`). | — | Complete. |
| T5 | Yes. | — | Complete. |

Mechanisms I checked and found sound:
- **`clear_failure_notice` with a missing file:** `sed` fails inside the substitution, the ERR trap fires in the subshell and only exits, and the parent sees an empty string and returns 0.
- **`--notice` under `set -e`:** the ERR trap is not yet installed, every substitution is guarded or sits inside a test, and the `&&` chain cannot abort.
- **`notice_reboot_done` with no module loaded or no driver on disk:** the `-n "$loaded"` guard makes both cases false.
- **The final reboot notice:** `setup_automatic` returns immediately in auto mode, and `notify_users` returns 0.

## 2. New findings

### Medium

**M1. A valid reboot notice is still lost when a failure lands between the update and the login.** This is the N1 outcome by a new route.
- Night 1: a full update writes the "reboot" notice.
- Night 2: nobody has logged in or rebooted, and the run fails (for example `dnf --refresh upgrade` with the network down). The failure notice overwrites the reboot notice.
- Night 3: the run succeeds through the pending-reboot exit or the image-id fast path. `clear_failure_notice` deletes the file.
- The user logs in and sees nothing, though the reboot is still pending.

The cause is one slot plus clear-on-success. The fast paths never re-check whether a reboot is still pending before leaving the slot empty.

**M2 (tests). The new notice tests leave K2 and K3 largely unguarded.**
- **Vacuous assertion:** `[ ! -s "$shown" ]` in "reboot notice dropped once the reboot happened" tests for a file named after the output. It is always true, so the "not shown" half is unchecked; it should be a string-empty test. Only the file-removed half is real.
- **Inlined `--notice` comparison never exercised:** every `--notice` test writes a two-line notice, so line 3 is never "reboot". The inline copy can drift from `notice_reboot_done` undetected. The sysfs path is hard-coded there, so a test would depend on the host.
- **Per-user dispatch never runs:** the `loginctl` shim prints nothing for `list-users`, so the `getent`/`runuser`/`--notice` loop in `flush_notice` is never reached. The flush test proves only "echo, file kept".
- **Guards not covered:** the loaded-empty case of `notice_reboot_done`, and K6's unreadable-notice and mkdir-failure exits.

### Low

**L1. A by-hand success never retires a failure notice.** `clear_failure_notice` is gated on auto mode, and a by-hand run writes nothing. The user does what the notice says ("Run it by hand"), it succeeds, and other users still get "update failed" at login until an unattended run next succeeds. The same happens to the same user if they ran it over SSH.

**L2. A `getent` failure in `flush_notice` aborts the run.** `home=$(getent passwd "$user" | cut ...)` has no guard. Under pipefail, a logged-in user with no passwd entry (deleted account with a lingering session) makes the assignment fail.
- By hand: `on_error` exits silently with no message, before any update.
- In auto mode: it writes an "Unexpected failure" notice over the real one and notifies live, every day.

An empty home field is handled; a failed lookup is not.

**L3. Informational notices share the slot and never retire.**
- A "Removed a kernel" notice (empty kind) written while a reboot is pending replaces the reboot notice. The trigger is narrow, since kernels are excluded from normal updates.
- Nothing ever removes an empty-kind notice. It is echoed on every by-hand run and every deferral, and shown to any user who first logs in months later.

**L4. `flush_notice` sets `HOME` but passes root's `XDG_CACHE_HOME` through.** Under `sudo -E` or a root shell with it set, `--notice` uses root's cache path. Either the mkdir fails and nothing is shown, or the stamp differs from the login path and the notice shows twice. T5 fixed this in the test only.

**L5. Notices written by v0.2.3 have no kind line.** A leftover failure notice is not cleared by a success, and a leftover reboot notice is shown after the reboot, until something overwrites them.

**T-c (tests). The first bare `audit_newer_kernels` call still prompts on the real terminal.** It runs with `auto=no` in the main shell before the `setsid` case and reaches `read < /dev/tty`. From a terminal it blocks, with the prompt hidden in `audit.out`. Answering "y" writes to `dnf.log`, which is not truncated before the decline assertion.

## 3. Could not verify from the text

- That `/sys/module/nvidia/version` and `modinfo -F version nvidia` produce byte-identical strings. If they do not, K2 never suppresses; it fails towards showing.
- That `modinfo` is on the autostart session's `PATH` on every supported release. If it is not, the reboot notice is shown after the reboot.
- That the notification service is ready when the autostart entry fires. If `notify-send` fails, no stamp is written and the next flush retries.
- The exact environment `runuser -u` hands to the child, and the column layout of `loginctl list-users`.
- Whether bash's `-nt` compares sub-second times. This matters only for a notice rewritten within the same second as the stamp.
