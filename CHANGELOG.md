# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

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

Hardened rewrite of the FortniteOnLinux script. The full findings-to-changes ledger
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
