# Red-team findings on the hardened rewrite

I worked from the script text only. Anything that depends on dnf5, rpm, systemd or podman behaviour is labelled as unverified. Findings are ranked by severity.

## High

### 1. `--restore` is broken: the excludes are never lifted in the real transaction (delta 5 is a no-op)

`rpmfusion_repos=(--repo=... --setopt=disable_excludes='rpmfusion-nonfree*,fedora,updates*')` is only expanded in the two `dnf repoquery` calls. The actual transaction is:

```
dnf --refresh --setopt=installonly_limit=0 -y do --allowerasing "${actions[@]}"
```

It carries no `disable_excludes`.

- `remove_automatic` now runs after the transaction, so `$repo_override` is still active.
- That override has `[rpmfusion-nonfree*] excludepkgs=*nvidia*`, which hides `akmod-nvidia`, `xorg-x11-drv-nvidia-cuda` and every `--from-repo` shared package.
- It also has `[fedora]` and `[updates*]` excluding `kernel-devel`, which hides `kernel-devel-$kernel`.
- The `repoquery` steps see the packages, so the plan is built and `confirm` is asked. Then the transaction should fail with "no match", unless an interactive operator happens to have no override file.
- Nothing is changed, because the failure is at resolution. But the documented escape hatch is dead. The old order (`remove_automatic` first) worked, and this rewrite regressed it.

### 2. The podman policy backup is overwritten on every run, so `--restore` can leave `policy.json` pointing at a deleted key

In the Python merge, `if os.path.exists(path): shutil.copy2(path, backup)` runs unconditionally. `setup_image_verification` runs on every invocation, including the daily "Already up to date" runs.

- From the second run on, `policy.json.bak` is a copy of