# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.1] - 2026-12-27

### Fixed

- Stop GNOME Software showing a bogus "Enable…" MOK-enrollment button on the NVIDIA
  driver page: the nvidia-driver RPM's AppStream metadata asks for an enrolled
  /etc/pki/akmods key, which this setup never uses (the uBlue MOK signs the module).
  The script now deletes that metadata file after every driver transaction.

## [0.3.0] - 2026-12-18

### Added

- `--version` prints the version and exits, without sudo.
- Every run prints its version as the first line, so the terminal and
  `journalctl -u ublue-nvidia-sync-update` show which version did the work.

## [0.2.9] - 2026-12-18

### Added

- Tests for the v0.2.7 fix: the kmod package is reinstalled when its NEVR matches the
  installed one, installed otherwise, and always sits under its own action in the
  transaction. A missing module for the new kernel is reported as such. Checked by
  reverting the fix, which fails the new tests (81 tests in total).

## [0.2.8] - 2026-12-17

### Changed

- The notice that kernels are excluded from dnf and the software store is printed once,
  on the run that creates the exclusion, instead of on every run. It names Discover as
  well as GNOME Software.

## [0.2.7] - 2026-12-17

### Fixed

- **A kernel update with an unchanged driver version left the new kernel without a
  module.** The kmod package has no kernel version in its NEVR, so uBlue's build for the
  new kernel carries the same name-version-release as the one installed for the old
  kernel. DNF reported it as already installed and skipped it, and the run ended with
  "Installed driver has the wrong signer" and the boot default left on the old kernel.
  The kmod package is now reinstalled when its NEVR is unchanged.
- A missing module for the new kernel now reports that, instead of "wrong signer".

## [0.2.6] - 2026-12-13

Follow-up to the Fable review's fifth pass (`docs/reviews/fable-round5.md`), which also
re-examined the kernel handling: every scenario it constructed ends with the machine booting
on a kernel with a working driver.

### Fixed

- **Pruning only removes kernels older than the running one.** Newer ones are the
  newer-kernel audit's decision, so a kernel that audit left alone on purpose (a Koji
  build, or one the user declined to remove) is no longer pruned minutes later as "old".
- Kernel removal no longer also removes packages that were pulled in as dependencies
  (`clean_requirements_on_remove=False`).
- The image-unchanged fast path also checks that a Universal Blue driver is still
  installed, so a driver removed by something else is not reported as "up to date".
- A full successful update clears a failure notice from an earlier night.
- A notice stamp that cannot be written no longer stops the other notices from being shown.
- No hand-off to a logged-in user while the installed script does not exist yet.
- Two messages were inaccurate: the final advice to boot the driverless old kernel by
  default, and "nothing was changed" when cancelling after the run had already acted.

## [0.2.5] - 2026-12-13

Follow-up to the Fable review's fourth pass (`docs/reviews/fable-round4.md`).

### Changed

- **Notices are kept one per kind** (`notice.failure`, `notice.reboot`, `notice.info`
  under the state directory), each with its own per-user stamp. Before, all kinds shared
  one file, so a failure on the night after an update overwrote the still-pending reboot
  notice and the following successful run then cleared it.

### Fixed

- A by-hand run that succeeds now retires a failure notice too, not only an unattended run.
- An informational notice retires after a week instead of being shown to whoever logs in
  months later.
- A failing home-directory lookup for a logged-in user no longer aborts the run.
- The notice hand-off to a logged-in user no longer inherits root's `XDG_CACHE_HOME`, so
  the stamp always lands in that user's cache and the notice is not shown twice.
- Notices left by versions up to 0.2.4 (a single file without a kind) are removed and
  not shown.

## [0.2.4] - 2026-12-13

Follow-up to the Fable review's third pass (`docs/reviews/fable-round3.md`).

### Fixed

- **A "reboot needed" notice is no longer deleted by the next night's run.** Notices now
  carry a kind; a successful run clears only failure notices. A reboot notice stays until
  the loaded NVIDIA module is the one on disk, then it is dropped instead of shown.
- **A notice is shown once per user, however it is delivered.** The desktop-login entry
  and the timer-run flush both go through the same per-user stamp, so the flush no longer
  repeats what the login already showed, and a notice is no longer deleted while other
  users have not seen it yet.
- The kernel-pruning floor keeps the newest other kernel only, not every kernel.
- The autostart directory is created before the autostart entry is written.
- The stored notice is made readable for the users it will be shown to, whatever the root
  umask is.

## [0.2.3] - 2026-12-13

### Fixed

- **The login notice from 0.2.2 was not a valid autostart entry.** `desktop-file-validate`
  rejected its `Exec` line (a desktop entry only accepts double-quoted strings, not a shell
  one-liner). The entry now runs `ublue-nvidia-sync --notice`, a mode that needs no root
  and shows the stored notice once per user. 0.2.2's entry is replaced on the next run.

## [0.2.2] - 2026-12-13

Follow-up to the Fable review's second pass (`docs/reviews/fable-round2.md`), which found
one regression and an incomplete fix in 0.2.1.

### Fixed

- **Regression from 0.2.1: the `/boot` pre-flight prune pruned nothing.** The two-kernel
  floor counted only installed kernels, and the pre-flight runs before the new kernel is
  installed. The incoming kernel now counts as kept.
- **The kept notification is shown at desktop login.** An autostart entry shows it once per
  user, through `ublue-nvidia-sync --notice`; the timer-run flush only worked for people who are logged in when the timer fires.
  It is removed by `--restore`. A by-hand run also prints it to the terminal.
- **Live messages are no longer stored and replayed.** The "still logged in" nag was saved
  and shown again later, including after the update had applied.
- **A successful unattended run clears a stale failure notice.**
- **A failing kernel-origin query no longer aborts the run**; the kernel is left alone.
- **Under a working RPM Fusion driver, newer kernels are never removed** and the boot
  default is not moved. Declining the removal prompt keeps the kernel and continues the
  update instead of aborting it.

## [0.2.1] - 2026-12-13

Fixes from a third independent review (Claude Fable 5.2, `docs/reviews/fable-review.md`).

### Fixed

- **Notifications from the timer reach the desk.** An unattended run only happens with
  nobody logged in, so its "reboot needed" / "kernel removed" notifications went to an
  empty room. The last one is now kept on disk and shown at the next run that happens
  while someone is logged in.
- **Pruning never leaves a single kernel.** After a driver-only update the keep list was
  one kernel whose driver had just been replaced and never booted; the older kernel is
  now kept as well.
- **The boot default is only moved when the running driver is Universal Blue's.** Under
  a working RPM Fusion driver a kernel with an akmods module is fine.
- **Only kernels from the Fedora repos are removed as driverless.** The RPM vendor does
  not distinguish a Koji build someone installed on purpose; the repository a kernel
  came from does.
- A corrupt `/etc/containers/policy.json` stops the run instead of being replaced by a
  default that accepts anything.
- An unexpected early failure no longer calls the notification function before it exists.

### Tests

- Persisted-notice flush, driver-only-update pruning, RPM Fusion default guard and
  repository-origin check in `tests.sh` (38 tests); corrupt-policy refusal in
  `tests_policy.py` (14 tests).

Not adopted, documented as residuals: re-checking the login session right before the
DNF transaction, deferring the newer-kernel removal until the image has been pulled,
and a shutdown inhibitor around transactions. See the review file for the scenarios.

## [0.2.0] - 2026-12-13

### Added

- **Newer kernels without a Universal Blue driver are handled.** A Fedora kernel newer
  than the running one that has no uBlue-built module is unusable on this GPU until
  uBlue catches up. The script now moves the boot default off any such kernel, then
  removes it (only version-tied subpackages, never the running kernel, never a kernel
  with a working module, never a non-Fedora build). Interactive runs confirm; the timer
  removes and sends a notification.
- **Pruning keeps a usable fallback kernel.** `prune_kernels` now also keeps the newest
  installed kernel with a uBlue-signed module. Before, a machine running a driverless
  newer kernel could lose the one kernel able to run the GPU to pruning.

### Fixed

- **Image-signature verification fails closed.** The RPMs inside the Universal Blue
  image carry no GPG signature of their own, so the sigstore policy entry is the only
  check on the userspace packages (including the setuid `nvidia-modprobe`). A failed
  policy merge now stops the run before the pull instead of continuing without
  enforcement.
- **Self-install guard on linked `/usr/local`.** On layouts where `/usr/local/sbin`
  resolves to `/usr/local/bin`, every interactive run ended with
  `install: ... are the same file` (exit 1) after the update had succeeded. The
  installed path is now compared in its resolved form. Found on a live run.
- A failed `systemctl enable --now` of the timer is no longer hidden behind
  `2>/dev/null`.

### Changed

- The daily timer defers while a desktop session is active. It now counts consecutive
  deferrals and sends a desktop notification from the third one on, instead of
  skipping silently for as long as someone stays logged in.

### Tests

- Deferral counter, newer-kernel audit and fallback-aware pruning coverage in `tests.sh`
  (34 tests, up from 19).

## [0.1.0] - 2026-12-12

Initial release: hardened rewrite of the FortniteOnLinux script. The full findings-to-changes ledger
is in [FIXES.md](FIXES.md); the short version:

- `/boot` can no longer fill up: old kernels are pruned, free space is pre-flighted,
  and `updates-archive` keeps kernel installs working while uBlue lags behind Fedora.
- Unattended updates cannot silently erase packages; timer failures notify.
- Failed updates repair themselves instead of dead-ending on a pending reboot.
- Supply chain: the Universal Blue image is signature-verified at pull (pinned cosign
  key), and the negativo17 signing key is fingerprint-verified and pinned locally.
- The module signer is derived from the pinned MOK key; the five expected kernel
  modules are asserted by name.
- `--restore` tears down only after its transaction succeeds.
