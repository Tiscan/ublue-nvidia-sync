# v0.2.1 verification: F3, F5 and F6 are complete; F1 is incomplete; F2 introduces a regression

Nothing here was executed; this is from reading the script and tests. No Critical findings.

## Verdict per fix

| Fix | Does what is claimed | Closes my scenario | New bug |
|---|---|---|---|
| F1 notice file | Yes | **No**, only partly (H-1) | Yes (M-2, M-3) |
| F2 two-kernel floor | Yes | Yes | **Yes**, the pre-flight prune is neutered (M-1) |
| F3 signer gate on default | Yes | Yes | No, but its test is vacuous (L-1) and removal is ungated (M-5) |
| F4 `from_repo` | Yes | Yes | Unguarded failure path (M-4); one behaviour unverified |
| F5 corrupt policy | Yes | Yes | No |
| F6 `declare -F` guard | Yes | Yes | No |

**Complete:** F3, F5, F6. **Complete with a defect:** F4. **Closes the scenario but regresses elsewhere:** F2. **Incomplete:** F1.

## High

**H-1. F1 only delivers the notice at the next timer tick, which is when nobody is there.**
- **Mechanism:** the only unattended flush point is the `--auto` deferral branch, reached only when a seated user session exists at the moment the timer fires. An unattended update happened because nobody was logged in at that time, so the two conditions are anti-correlated.
- **Still slips through (always-on machine, user logs out at night):** the update runs around 00:00–02:00 and writes "Reboot before starting games". The user logs in at 09:00 and gets nothing. That is the kernel-module/userspace mismatch from the original H2. The next tick is again at night with nobody logged in, so the deferral branch never runs. The notice shows only if they run the script by hand.
- **Best case (user still logged in at the next tick):** delivery is up to about 24 hours late, after the gaming session it was meant to prevent.
- **Shutdown-nightly machine:** `Persistent=true` plus `RandomizedDelaySec=2h` fires 0–2 hours after boot. Either the user is not logged in yet (no flush), or they are and get "Reboot before starting games" after they already rebooted.
- **What would close it:** delivery triggered by login (a per-user autostart or user unit that reads the notice), not by the daily timer. Stamping the notice with the boot ID would let a stale reboot notice be dropped.

## Medium

**M-1. F2 regression: the `/boot` pre-flight prune is now a no-op in the normal case.**
- **Mechanism:** the pre-flight calls `prune_kernels` before the transaction, so `new_kernel` is not installed yet. In steady state `good` is the running kernel. `keep` is {running, new (absent), running}, so `kept` is 1. That is below 2, so every other installed kernel is appended and nothing is pruned.
- **Consequence:** the script then fails with "Only N MB free in /boot". In `--auto` this repeats every day, on exactly the small-`/boot` machines the pre-flight exists for.
- **Why the floor is wrong here:** before F2 this path pruned down to the running kernel, which is booted and proven, and then installed the new one. That was never the H3 scenario.
- **Fix direction:** the floor should apply only to the post-transaction call or when new equals running, or it should count a to-be-installed `new_kernel` as kept.
- **Comment/code mismatch:** the comment says "keep the newest other installed kernel", but the loop keeps all others. That is safe, but it is what makes this regression total.
- **Not tested:** every prune test has the new kernel already installed.

**M-2. F1: the deferral nag re-persists itself and causes duplicate and stale notifications.**
- **Mechanism:** `notify_users` persists whenever `auto=yes`, not when nobody received it. The "Updates are waiting" nag is shown live and also stored.
- **Consequence from day 4:** `flush_notice` shows yesterday's "skipped 3 days", then the nag shows "skipped 4 days". That is two critical notifications daily.
- **Consequence after the update finally runs:** the stored nag survives, because `rm -f "$state/deferrals"` does not touch `notice`. It is shown later as "Updates are waiting" when they are not.

**M-3. F1: notices are never invalidated.**
- A transient failure (for example `podman pull` with no network) stores "update failed". The next night's run succeeds with "Already up to date" and writes nothing. The user later gets a failure alarm for a problem that is gone.
- Fix direction: clear the notice when an unattended run completes successfully.
- Related: the file holds one slot. In a single run, "Removed a kernel without a driver" is overwritten by the later success or failure notice.

**M-4. F4: a failing `dnf repoquery` aborts the whole run instead of taking the "unknown" branch.**
- **Mechanism:** `from=$(dnf repoquery … | sed -n 1p)` has no `|| true`. With `pipefail`, a non-zero `dnf` makes the assignment fail. Then `set -e` and the ERR trap exit with "Unexpected failure".
- **Why it matters:** this runs before anything useful has happened, and daily under the timer. The fail-safe `*)` branch is only reached on empty output, not on error.

**M-5. F3 gates the default correction but not the removal.**
- Under a running RPM Fusion driver, a newer Fedora kernel whose akmods module is not built yet has an empty signer. It is still queued as "cannot run this GPU".
- On the first interactive switch, the user is asked to remove it. Answering no calls `error "Canceled"`, which aborts the entire run.
- The F3 comment ("no Universal Blue module is not no driver") applies equally here. The M2 scenario exactly as I described it (default moved) is closed.

## Low

- **L-1. The F3 test passes vacuously.** `MOCK_DEFAULT` is unset before it, so the grubby shim returns the running kernel as default. The correction would not fire even without the gate. Set the default to the newer kernel in that case.
- **L-2. The F1 tests do not test the real code.** `notify_users` is replaced by a hand-written copy of the persistence logic, so M-2 is invisible. Also, `deferral.sh` now calls `flush_notice` before the test has sourced it. That gives "command not found" on stderr, and the test still passes because the harness has no `set -e`.
- **L-3. `flush_notice` deletes the notice whether or not anyone saw it.** That covers a by-hand run over SSH or a TTY, a session with no notification daemon, and a failed `notify-send` (masked by `|| true`). On a by-hand run it should also `echo` the notice to the terminal.
- **L-4. A missing `notify-send` skips persistence too.** `notify_users` returns before the write.
- **L-5. F5 gives an uninformative timer notification.** It fails closed correctly, but the message is "Unexpected failure (exit 1)" and the cause is only in the journal.

## Checked and found fine

- **F5:** `sys.exit(str)` exits 1. The heredoc is a plain command at top level, so `set -e` and the ERR trap fire and the EXIT cleanup runs with `updating=no`. This happens before the backup is written and before the pull. Non-dict JSON and permission errors also exit non-zero through uncaught exceptions.
- **F6:** the guard matches the one in `error()`. Subshell handling through `$$` versus `BASHPID` is correct, and EXIT traps are not inherited by command substitutions.
- **F3 ordering:** `old_signer` is assigned before `audit_newer_kernels` is called. The gate also guarantees the correction target (`old_kernel`) actually has a uBlue driver.
- **F2 `set -e`:** the `[[ … ]] && kept=…` and `|| keep+=` lists inside the `for` loops do not trip `set -e` or the ERR trap. An empty `good` array is safe under `set -u`.
- **F1 `set -e`:** `flush_notice` and `notify_users` return 0 on all normal paths. The EXIT trap is not yet installed at the deferral `exit 0`, so there is no cleanup interaction.
- **F4 syntax:** the `--qf '%{from_repo}\n'` form is consistent with the existing `--restore` usage. `sed -n 1p` avoids SIGPIPE.

## Could not verify from the text

- **What dnf5 reports as `from_repo` for kernels it did not install itself.** This covers kernels installed by GNOME Software/PackageKit offline updates and kernels from before a dnf4-to-dnf5 migration. If it is empty or `<unknown>`, F4 fails safe (warn and leave alone). But the audit would then never remove the most likely source of driverless kernels. That in turn depends on whether PackageKit honours `repos.override.d` on your target release, which I also cannot confirm.
- **Whether `dnf repoquery --installed` can fail offline or under an rpmdb lock.** This decides how often M-4 fires.
- **The exact string dnf5 prints for an unknown origin.** It only matters for the wording of the warning.
