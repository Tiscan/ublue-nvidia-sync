# ublue-nvidia-sync

Kernel and signed NVIDIA driver, updated together — Secure Boot stays on, Easy Anti-Cheat stays happy.

`ublue-nvidia-sync.sh` keeps the Fedora kernel and the NVIDIA driver in sync using
[Universal Blue](https://github.com/ublue-os/akmods)'s pre-built, pre-signed kernel modules,
so that:

- Secure Boot can stay **on**, with no self-signing, no akmods builds, no broken driver after
  a kernel update, and
- games using Easy Anti-Cheat for Linux (Fortnite, and other EAC v2 titles) accept the driver —
  they trust Universal Blue's signing key and reject the per-machine key that RPM Fusion's
  `akmod-nvidia` generates.

One script installs everything, then keeps itself and the whole stack updated once a day.

## Requirements

- Fedora Workstation (or a spin) with **DNF5** (Fedora 41+), x86_64
- Secure Boot **enabled** in the BIOS/UEFI
- NVIDIA GTX 16xx, RTX 20xx or newer (open kernel modules)
- `podman` (default on Fedora Workstation)

AMD/Intel GPUs and other distros: this script is not for you — see the
[original guide](https://deandark.me/FortniteOnLinux/) for alternatives.

## Install

```bash
curl -fLO https://raw.githubusercontent.com/Tiscan/ublue-nvidia-sync/main/ublue-nvidia-sync.sh
chmod +x ublue-nvidia-sync.sh
sudo ./ublue-nvidia-sync.sh
```

1. **Reboot** when told. A blue MOK Manager screen appears once: `Enroll MOK` → `Continue` →
   `Yes` → password `universalblue` → `Reboot`.
2. **Run it again**: `sudo ./ublue-nvidia-sync.sh` — answer `y` if asked to remove the
   current driver.
3. Wait for `Update finished!`, then reboot. Done.

Don't pipe it to bash — save the file first; the script installs itself and refuses to run
from a pipe.

## Later

Nothing. A systemd timer runs daily (`journalctl -u ublue-nvidia-sync-update`), updating
Fedora, the kernel and the driver together. You get a desktop notification when a reboot is
needed, or if anything fails. `dnf upgrade` and the software store (Discover, GNOME Software)
stay safe to use: this script excludes kernel updates from them, so kernels only arrive
through the script, together with their matching driver.

To go back to the RPM Fusion driver: `sudo ./ublue-nvidia-sync.sh --restore`.

To see which version is installed: `ublue-nvidia-sync --version`. Every run also prints
its version as the first line, in the terminal and in the journal.

## How this differs from the original

This is a hardened rewrite of the
[FortniteOnLinux script](https://deandark.me/FortniteOnLinux/script.sh) (originally by
AmilieFOSS, tuned by deandark). The full findings-to-changes ledger is in
[FIXES.md](FIXES.md); the short version:

- **`/boot` can no longer fill up**: old kernels are pruned, free space is pre-flighted, and
  `updates-archive` keeps kernel installs working while uBlue lags behind Fedora.
- **Unattended updates cannot silently erase packages**: `--allowerasing` only runs during
  the interactive RPM Fusion switch; timer failures notify instead of hiding in the journal.
- **Failed updates repair themselves** instead of dead-ending: a broken boot default is
  detected and fixed (or reported with instructions), never left in a silent
  "waits for a reboot" loop.
- **Supply chain hardened**: the Universal Blue container image is **signature-verified at
  pull** (pinned cosign key + podman sigstore policy), and the negativo17 signing key is
  fingerprint-verified and pinned locally instead of fetched and trusted on every run.
- **The module signer is derived from the pinned MOK key**, not hardcoded; the five expected
  kernel modules are asserted by name, tolerating additions.
- `kernel-devel` and friends are mirrored to the new kernel instead of staying frozen;
  self-install refuses `curl | sudo bash` instead of installing a broken timer; the timer
  defers while someone is actually using the desktop (but not merely at the login screen),
  and after three skipped days it sends a notification instead of staying silent;
  image-signature enforcement fails closed (the RPMs in the image are unsigned).
- `--restore` tears down only **after** its transaction succeeds, with epoch-aware version
  comparisons.

Every logic block is covered by a test harness that extracts the code from the script at
runtime ([tests.sh](tests.sh), [tests_policy.py](tests_policy.py)); see
[docs/reviews/](docs/reviews/) for the two rounds of independent model red-team reviews that
drove the fixes, and [docs/keys/](docs/keys/) for the pinned key material. Changes are
listed in [CHANGELOG.md](CHANGELOG.md).

## AI disclosure

This project was created and tested with substantial AI assistance. To be specific:

- **The hardened rewrite was written by an AI agent**, from the original script and a set of
  human-approved review findings.
- **Two rounds of independent adversarial review were performed by different frontier models**
  (Google Gemini 4 Neon and Claude Sonnet 5.5), each auditing the other's findings and the
  fixes that followed them. Their unedited reports are published in
  [docs/reviews/](docs/reviews/), and every finding-to-change is traceable in
  [FIXES.md](FIXES.md).
- **The test harnesses** ([tests.sh](tests.sh), [tests_policy.py](tests_policy.py)) **were
  AI-written**, including the design that extracts the code under test from the script at
  runtime.
- **The human role**: scoping, review decisions and go/no-go at every step (Tiscan), plus
  real-hardware deployment and verification on Fedora 45 with Secure Boot — including the
  sigstore-enforced image pulls and the daily-update timer, which ran live before this
  repository was published.

Treat it like any community script: read it before running it as root.

## Credits & license

- Original script by [AmilieFOSS](https://fixupx.com/AmilieFOSS); this version builds on
  deandark's [FortniteOnLinux](https://deandark.me/FortniteOnLinux/) tuning of it. Neither
  upstream carries an explicit license; this repo licenses its own version under
  [MIT](LICENSE) with full attribution.
- Unofficial. Not made by, or supported by, Fedora, Universal Blue, NVIDIA or Epic Games.
  Read it before running it as root.
