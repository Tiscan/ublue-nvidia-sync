# Round 2 review

I worked from the script text only. Anything that depends on dnf5, systemd or podman behaviour is marked UNVERIFIED. Findings are ranked by severity.

## Part 1: verification of the round-1 fixes

| Fix | Verdict | Deciding mechanism |
|---|---|---|
| **H1** restore lifts excludes | Mostly confirmed | `rpmfusion_repos` carries `--setopt=disable_excludes=...`. It is used in both `repoquery` calls, and the same option is repeated on the `dnf do` line. `rpm -q fedora-repos-archive \|\| dnf install -y` runs after `confirm` and before the transaction, and `--enable-repo=updates-archive` is present. UNVERIFIED: that dnf5's `disable_excludes` accepts globs (`rpmfusion-nonfree*`, `updates*`). The archive repo id matches the override glob `[updates*]`, so it also carries `excludepkgs=kernel…`. The whole archive path depends on that glob lifting it. The main transaction already relied on `updates*`, so this is probably fine. |
| **H2** policy backup and atomic write | Confirmed for the main path, with caveats | The backup is gated by `if not os.path.exists(backup)`, and `os.replace(tmp, path)` is a same-directory rename, so it is atomic. The removal branch mutates `docker` in place, since `doc["transports"]["docker"]` is the live object. It pops the key when `kept` is empty, which is correct because an empty requirement list is invalid. Caveats are in B6. |
| **Dead-end** repair path | Partially confirmed | The `break` on a broken default does fall through. Two later "Already up to date" exits can still swallow the repair (B2). |
| **Mirror** | Confirmed | `rpm -q <name>` prints N-V-R.A, so `grep -qFx "$name-$old_kernel"` is an exact-line match. The explicit 3-name list removes the glob over-match. There is a theoretical SIGPIPE issue under pipefail (B8). |
| **Sessions** | Confirmed for SSH and linger, with one new false positive | `loginctl show-session -p Seat --value` returns empty for seatless sessions, so SSH and linger no longer defer. GDM greeter sessions still defer (B4). |
| **Self-install** | Refuted as stated | The error is raised, but not "before anything is written". It fires at the end of the run (B1). |
| **Epoch** | Confirmed | `%{EPOCHNUM}` is rpm's numeric tag and prints 0. dnf5's `%{epoch}` printing 0 is UNVERIFIED, but the script's comment says it was tested on F45. |
| **ERR trap** | Confirmed | `$$` stays the parent PID in subshells and `$BASHPID` changes, so the trap just exits there. No `error()` call runs inside a subshell. `setup_negativo17_key` was correctly changed to set a variable. |
| **Cleanup message** | Confirmed | The first branch is gated on `modinfo -k $new_kernel -F signer`. It uses `${new_kernel:-}`, so it is safe under `set -u`. |
| **Minor** | Confirmed | `tmp fp` are `local`. All three keys are checksummed every run. `grep -vxF -e … -e …` is fixed-string and exact. `self_source` is still global, which is harmless. |
| **prune_kernels** | Confirmed | `rpm -q … && pkgs+=` is a non-final `&&` element, so it does not trip set -e or the ERR trap, and the inner `for` returning 1 is also exempt. Calling it as `prune_kernels \|\| true` disables errexit inside it, which is intentional. |

## Part 2: bugs in the new code

### B1 (medium-high): self-install check is at the end of the run, after the update has been applied
`setup_automatic` is called only after the transaction, `dracut`, writing `$state/image`, and the "Update finished!" output.

Under `curl | sudo bash`, `$0` is `bash`. `readlink -f` gives `$PWD/bash`, `-f` fails, and `[ -f "$installed_script" ]` fails on a first run. The result:
- The new kernel and driver are installed and the default is switched.
- `repo_override` is never written, so GNOME Software and `dnf upgrade` can pull a driverless Fedora kernel. That is exactly the hazard the exclusion exists to prevent.
- The script exits 1 after printing "Update finished". Every later run also ends in "Already up to date" followed by the same error.

If a stale copy exists at `$installed_script`, the check passes silently. The timer then runs the old copy, not the script just executed.

The fix is to run the self-install precheck before any state change.

### B2 (medium): repair path can still exit 0 without repairing
After the warning and `break`, two paths exit 0:
- **Image match.** `cat "$state/image" = "$image_id"` leads to "Already up to date", then `setup_automatic` and `exit 0`.
- **Same kernel and driver.** The `old_kernel = new_kernel && old_driver = new_driver && signer ok` branch exits the same way.

Both can fire while the default kernel is still broken. Separately, the repair needs a working network, a successful pull and signature check, and `new_kernel >= running`. If the running kernel is newer than the uBlue-built one, the "has not built the driver for kernel … yet" error repeats forever. That message never mentions the broken default.

When a pending kernel with a verified signer and an initramfs is already installed, the script could simply run `grubby --set-default` locally. It would not need the network or the whole update.

### B3 (medium, UNVERIFIED): `updates-archive` enabled in every main transaction
- `--refresh` plus `--enable-repo=updates-archive` loads that repo's metadata on every run.
- dnf5's `skip_if_unavailable` defaults to false (UNVERIFIED), so an archive outage fails every daily update.
- The archive carries all stable builds, so the solver may resolve unrelated dependencies from it.

Enabling it only when the exact `kernel-core-$new_kernel` is absent from the normal repos would limit that. Whether `disable_excludes` globs lift the archive's excludes (H1 above) is the other unverifiable point.

### B4 (medium-low): greeter sessions defer forever
`interactive_session` accepts any session with a non-empty Seat. A GDM greeter (Class=greeter) holds seat0 whenever nobody is logged in. A PC that idles at the login screen never updates in timer mode. Filtering on `-p Class --value` (user only) would fix it.

### B5 (low-medium): precondition failures never notify in timer mode
`auto=no` is the initial value and the `case` sets `auto=yes` only after these checks:
- the lock check (`flock`),
- podman missing,
- the DNF5 assert,
- no NVIDIA GPU.

`error()` therefore skips `notify_users` for all of them, contradicting the header comment. A removed podman or a failed DNF5 assert fails silently every day.

### B6 (low-medium): policy restore
- **Backup clobbers later edits.** The backup branch is a plain `cp`. It is not atomic, despite the stated goal, and it discards any policy edits made after the first run or any `containers-common` update.
- **Legacy backups stay poisoned.** The old script overwrote the backup every run, so an existing install keeps a backup that already contains the sigstore entry. The new gate keeps that poisoned backup, and restore reinstates a policy pointing at the deleted key. Running the surgical-removal code on the result of the `cp`, or preferring surgical removal and using the backup only if parsing fails, would cover both.
- **File mode.** `open(tmp, "w")` plus `os.replace` takes its mode from root's umask, not from the original file. An umask of 077 would make `policy.json` unreadable to rootless podman. Setting the mode explicitly would avoid this.
- **Missing label step.** The removal branch has no `restorecon`.

### B7 (low): late and silent failure modes
- The pending-kernel message says "waits for a reboot" when the default D is healthy but is not P. A reboot then changes nothing.
- The initramfs check is `-f`, which only tests existence.

### B8 (low, theoretical): `rpm -q "$name" | grep -qFx … || continue` under pipefail
`grep -q` exits on first match. If `rpm` were still writing, it would get SIGPIPE, the pipeline would return 141, and the `|| continue` would silently skip the mirror. In practice rpm's stdout is fully buffered and the output is tiny, so this should not trigger. It is the same class as the `head -1` bug you already fixed elsewhere.

## Part 3: other material points

- **ERR trap and command substitutions.** Command substitutions don't inherit errexit, but `set -E` plus `exit "$rc"` in the trap makes them behave like `inherit_errexit`. I found no `$(…)` that depends on continuing after an unguarded failure, so this is fine today. It is a trap for future edits.
- **Cosign verification is unverifiable from the text.** Whether the `akmods-nvidia-open` images are signed with the pinned `ublue-os/main` key, and in the attachment format that `use-sigstore-attachments` reads, can't be confirmed here. If either is wrong, every pull fails.
- **`--from-repo` scoping in `dnf do`.** The comment "applies to every item after it" is not something I can verify.
- **`installonly_limit=0` in `--restore`.** I assumed it means unlimited.
- **kmod-nvidia replacement.** I could not verify whether the uBlue `kmod-nvidia` provides `installonlypkg`. If it does, the old kernel keeps its driver, and the closing messages "has no NVIDIA driver anymore" and the `grubby` hint become wrong. The pending-kernel loop handles either case.