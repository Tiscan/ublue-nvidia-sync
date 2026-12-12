# ublue-nvidia-sync — hardened rewrite: findings → changes

Rebuild of `https://deandark.me/FortniteOnLinux/script.sh` (original preserved as
`original-script.sh`). Reviews that drove it: `docs/reviews/neon-review.md` (Gemini 4 Neon), `docs/reviews/sonnet-review.md`
(Claude Sonnet 5.5 cross-examination). Red-team of the rewrite: `docs/reviews/redteam-neon.md`, `docs/reviews/redteam-sonnet.md`,
round 2: `docs/reviews/round2-neon.md`, `docs/reviews/round2-sonnet.md`.

## Name

Renamed from "Fortnite on Linux" to **ublue-nvidia-sync** (2026-12-12, Jason's call): the script
never touches Fortnite — it is a signed NVIDIA driver + kernel synchronizer for Secure Boot
Fedora, built on Universal Blue's pre-signed modules; the Easy Anti-Cheat compatibility is the
*reason* the uBlue signing path exists, not the function. Identity strings all renamed:
`/usr/local/sbin/ublue-nvidia-sync`, state `/var/lib/ublue-nvidia-sync`, systemd unit
`ublue-nvidia-sync-update.{service,timer}`, DNF override `80-ublue-nvidia-sync.repo`,
notification app "uBlue NVIDIA Sync". Deliberately kept: the two upstream deandark.me URLs
(citations), the two factual "like Fortnite" EAC explanations, and the original
`ublue-nvidia-update.lock` lock-file name so an old copy and this one cannot run concurrently
on a machine in transition.

## Verification performed (re-run 2026-12-12, after the red-team round)

- `bash -n` clean; `shellcheck --severity=warning` clean (SC1010/SC2054/SC1091 disabled with
  comments — dnf5 `do` subcommand and single-arg comma lists are false positives).
- `bash tests.sh` — 18/18 logic tests pass. Test blocks are EXTRACTED from the live script at
  run time (they cannot drift from the code they test), run against rpm/dnf/loginctl shims
  that model real rpm semantics (installonly multi-version output, name-vs-name-version
  matching, EPOCHNUM): module-name matcher (hyphen/underscore, 6-module tolerance, missing
  module rejected), epoch classifier (equal/newer/older + epoch-0-vs-3 both directions),
  kernel-subpackage mirror (all/none/devel-matched-only), prune keep-set (full, partial
  install, two-kernels), interactive-session seat detection (desktop yes, SSH-only no).
- `python3 tests_policy.py` — 13/13: podman policy.json merge lifecycle (entry added once,
  default policy preserved, backup taken on first run and NOT overwritten on later runs,
  idempotent across three runs, removal branch survives a policy without a docker transport,
  strips our entry, pops the emptied repo key, leaves unrelated transports and the default
  intact, no leftover temp files).
- Fedora 45 container smoke test (earlier round): non-root refusal, missing-podman error,
  missing-GPU error, guard ordering, DNF5 detection all behave.
- NOT verifiable from a sandbox (needs real hardware): MOK enrollment flow, live ghcr pull
  under the sigstore policy, the real dnf transaction with the negativo17 repo, akmods build,
  reboot behavior. First real-machine run should be interactive, not via the timer.

## Red-team round (Neon + Sonnet on the rewrite) → resolutions

Both red-team reports are preserved (`docs/reviews/redteam-neon.md`, `docs/reviews/redteam-sonnet.md`). All findings
were applied to the script and re-verified:

| Finding | Resolution |
|---|---|
| Neon C1 / Sonnet H1: `--restore` transaction never lifted the override excludes (dead escape hatch) | transaction now carries `disable_excludes='rpmfusion-nonfree*,fedora,updates*'`, auto-installs `fedora-repos-archive`, and enables `updates-archive` |
| Neon C2: dead-end check told the user to re-run into the same error forever; false negative on post-`set-default` failures | replaced with a repair path: verify default kernel has a working driver AND an initramfs; if broken, warn and continue into the update to repair instead of exiting |
| Neon H3: kernel-mirror loop broke on installonly multi-version output and overbroad `kernel-*` glob | explicit 3-name list (modules-extra, devel, devel-matched) with `rpm -q <name> \| grep -qFx <name>-<kernel>` exact-line matching |
| Neon H4 / Sonnet H2: `policy.json.bak` overwritten every run → `--restore` reinstated a policy pointing at the deleted key | backup gated on first run only; atomic replace for the live policy; removal branch made idempotent (13/13 lifecycle tests) |
| Neon M5: session check false-positives on SSH/linger (column math) | per-session `loginctl show-session -p Seat` lookup |
| Neon M6: self-install silently skipped under curl\|bash, then wrote a timer pointing at nothing | hard error before any timer/override is written if the script cannot be installed |
| Neon M7: epoch `(none)` vs `0` broke equality; uppercase `%{EPOCH}` in dnf5 | `%{EPOCHNUM}` (rpm) vs lowercase `%{epoch}` (dnf5), both print 0; verified on Fedora 45 |
| Neon M8: `set -E` double notifications from failing command substitutions | `$$` vs `BASHPID` guard: subshell exits silently, parent notifies once |
| Neon L10: cleanup trap message lied ("driver was already replaced") | differentiated honest messages (verified-new-kernel default vs safe-retry) |
| Neon L11: negativo key checksum only on first fetch; unlocal var; regex-unsafe signer grep | per-run checksum; `local` fix; `grep -vxF -e` fixed strings |
| Neon L9 / S7: flock fd 9 inherited by children | accepted residual (documented below) |

## Post-red-team hardening (found by the rebuilt test harness)

- `prune_kernels()` queues only packages that are actually installed: one missing name in a
  `dnf remove` set aborts the whole removal, so pruning would silently never run.
- `remove_automatic()`'s policy-cleanup branch (the no-backup path) KeyErrored on policies
  without a `docker` transport; inside `|| true` the entry silently survived pointing at the
  just-deleted cosign key, breaking all `ghcr.io/ublue-os` pulls. Now mutates in place, pops
  the repo key when its list empties (an empty transport list denies all pulls), and writes
  atomically. Both regressions are locked by `tests.sh` and `tests_policy.py`.

## Round-2 red-team (Neon + Sonnet re-audit of the fixed script) → resolutions

Reports: `docs/reviews/round2-neon.md`, `docs/reviews/round2-sonnet.md`. Both models verified every round-1 fix as
applied, then found issues introduced by the fixes themselves. All resolved and re-verified:

| Finding | Resolution |
|---|---|
| HIGH (both): a GDM greeter session sits on seat0 whenever nobody is logged in, so the timer defers on every idle login screen | `interactive_session()` requires `Class=user`; greeter, SSH and linger sessions no longer count (locked by a test) |
| HIGH (Neon): `cleanup()` promoted `$new_kernel` on signer-only verification, and `grubby --set-default` ran before `dracut` | `cleanup()` now requires signer + version + non-empty initramfs; `dracut` runs before the new kernel becomes the default |
| MED-HIGH (both): the repair path was short-circuited by both "Already up to date" exits | a `repair` flag gates both fast paths; when the pending kernel itself is intact, the repair is a single `grubby --set-default` with no network or transaction |
| MED-HIGH (Neon): `--restore` failed on Fedora Workstation's third-party `rpmfusion-nonfree-nvidia-driver` repo (`--from-repo` hard-coded two repo IDs that may not be enabled) | `--from-repo` list computed from the enabled repos at runtime |
| MEDIUM (both): the self-install failure fired at the END of the run, after the driver switch, leaving no DNF kernel exclusion | fail-fast precheck before any state change (also covers the stale-installed-copy case: the timer always runs the copy that was just executed) |
| Sonnet B3: an `updates-archive` outage would fail the daily timer | `skip_if_unavailable=1` on both transactions that enable it |
| Sonnet B5: timer-mode precondition failures (missing podman, DNF4, no GPU) never notified | options are parsed before all system checks; `error()` guards against `notify_users` not being defined yet |
| Sonnet B6: legacy poisoned policy backups, umask-dependent file mode, missing restorecon in the teardown branch | teardown always runs the surgical removal after restoring the backup; explicit `0o644` before `os.replace`; `restorecon` added |
| B8 (both, theoretical): `rpm -q \| grep -qFx` SIGPIPE hazard in the mirror loop | direct full-NEVRA `rpm -q` without the pipe |
| Neon L11 note: unlocal `name` / `self_source` | both `local` |
| Sonnet B7: initramfs checks tested existence only | `-s` (non-empty) everywhere |
| Sonnet B2 note: the uBlue-lag error never mentioned a broken default kernel | repair-aware error message |

Residual UNVERIFIED flags from round 2 (cannot be checked from the text, only from a real
Fedora machine): dnf5 glob semantics of `disable_excludes`, `--from-repo` scoping, whether
the cosign attachment format matches `use-sigstore-attachments`, `skip_if_unavailable`
defaults, and whether uBlue's `kmod-nvidia` carries `installonlypkg` (the pending-kernel loop
handles either case).

Verification after round 2: `bash tests.sh` 19/19 (greeter case added), `tests_policy.py`
13/13, `bash -n` + `shellcheck --severity=warning` clean.

## Findings → changes

| # | Finding (Neon / Sonnet) | Change |
|---|---|---|
| 1 | `/boot` exhaustion: `installonly_limit=0` + kernel exclusion, nothing prunes | `installonly_limit=2` (dnf's own pruning, `protect_running_kernel` keeps the running kernel); explicit `prune_kernels()` keeps running + newest; ≥400 MB pre-flight check with prune-before-fail |
| 2 | Fedora `updates` rotates kernels out before uBlue rebuilds | `fedora-repos-archive` auto-installed; `--enable-repo=updates-archive` on the install transaction |
| 3 | `-y --allowerasing` unattended contradicts its comment | `--allowerasing` only when replacing the RPM Fusion driver (interactive switch); steady state and `--auto` never erase to resolve conflicts — they fail and report |
| 4 | `sort -V` without epochs in `--restore` (main flow refuted by Sonnet) | `%{EPOCH}:%{VERSION}-%{RELEASE}` on both sides of the have/want comparison; `sed -n 1p` instead of `head -1` (pipefail/SIGPIPE on multilib output) |
| 5a | `--restore` deleted the script/units/override BEFORE the transaction | `remove_automatic()` moved after the akmods build verifies; restore transaction lifts `fedora,updates*` excludes (kernel-devel needs them) |
| 5b | Cleanup trap pointed the default at a driverless old kernel | Trap defaults to the NEW kernel once its module verifies (signer check), otherwise gives an honest "re-run by hand" message |
| 5c | `notify_users` only on success | `error()` notifies in `--auto`; `set -E` + ERR trap catches unexpected failures; the silent daily dead-end loop is now an error + notification |
| 6 | Userspace RPMs on registry TLS only; negativo17 key fetched live, unpinned | cosign key sha256-pinned and installed; podman `policy.json` `sigstoreSigned` merge (backup + `--restore` rollback) + `registries.d` `use-sigstore-attachments` → signature ENFORCED at pull (attachments verified to exist on ghcr arch manifests, 2026-12-12); negativo17 key pinned by sha256 AND fingerprint (`0C5D0F470484AE2FC40A9B6597F3008993E8909B`, cross-checked against the publisher + secureblue's pin); `gpgkey=file://` + `gpgcheck=1`; `nvidia-driver-selinux` `--action=upgrade` when installed so it stops rotting |
| 7a | `-eq 5` module count | assert the five documented module NAMES (hyphen or underscore separators); every module found still signer+vermagic checked; extra modules tolerated |
| 7b | `"ublue kernel"` hardcoded ~5 places | derived once from the pinned DER cert via openssl (fallback to the literal if openssl is absent); all checks use `$expected_signer` |
| 7c | `kernel-devel` excluded but never installed | all kernel subpackages installed for the running kernel are mirrored to the new kernel (devel, devel-matched, modules-extra, tools) |
| 7d | self-install copies bash under `curl \| sudo bash` | shebang + regular-file check before self-install; refuses with a clear message otherwise |
| 7e | i686 multilib silently broken | detected: if i686 libs installed but the new driver set has none → interactive confirm, `--auto` refuses with notification |
| 7f | DNF5-only features unasserted | `dnf --version` checked for 5.x |
| S1 | Pending-reboot dead end (Sonnet) | The pending check verifies the DEFAULT kernel has a working driver; a driverless default is an error + notification, not a silent exit-0 loop |
| S2 | Live-session breakage by the timer | `--auto` defers the entire run when a seat session is active |
| S3 | Security-staleness silence | uBlue lag errors flow through the notifying `error()` path |
| S4 | `pipefail` + `grep -q` races | both sites converted to variable-capture + pattern match |
| S6 | Unverified RPM scriptlets / `localpkg_gpgcheck` off | **Accepted residual risk** (documented): uBlue RPMs are CI-built and unsigned; the kernel modules are protected by the pinned MOK at load time, and the image is now signature-verified at pull. Vendoring `nvidia-driver-selinux` or dropping the negativo17 repo would remove the remaining third-party surface — upstream work, not done here. |
| S7 | flock fd 9 inherited by children | **Accepted**: children (dnf, podman) exit with the script; a lingering daemonized child would only delay the next run's lock acquisition. |

## Residual risks (known, deliberate)

- The uBlue cosign key and MOK pins are sha256-pinned; a key rotation upstream breaks the
  script loudly (by design). Rotation = update the pin(s).
- The podman `policy.json` merge scopes enforcement to `ghcr.io/ublue-os` only; if uBlue ever
  publishes an unsigned image under that namespace, pulls fail visibly instead of silently.
- RPM scriptlets inside the kmod/userspace RPMs still run as root on install; trust anchor is
  the image signature, which is now enforced.
- `--auto` defers while a seat session exists; a machine that is NEVER idle skips unattended
  updates entirely (visible in the journal). Interactive runs are unaffected.
