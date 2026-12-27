#!/usr/bin/env bash
# Logic tests for ublue-nvidia-sync.sh. Extracts the real code blocks from the
# script (so they cannot drift from the tests) and runs them against mocked
# rpm/dnf/loginctl shims.
# Usage: bash tests.sh   (from the directory containing ublue-nvidia-sync.sh)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
shims=$(mktemp -d)
work=$(mktemp -d)
trap 'rm -rf "$shims" "$work"' EXIT

pass=0 fail=0
ok()   { pass=$((pass + 1)); echo "  PASS: $1"; }
boom() { fail=$((fail + 1)); echo "  FAIL: $1"; }
check() { # check <description> <expected> <actual>
    [ "$2" = "$3" ] && ok "$1" || boom "$1 (expected [$2], got [$3])"
}

# ---------- extract the real code from the script ----------
python3 - "$here/ublue-nvidia-sync.sh" "$work" <<'PY'
import re, sys, os
src = open(sys.argv[1]).read()
out = sys.argv[2]

def block(start, end, end_count=1):
    lines, collecting, seen = [], False, 0
    for line in src.split('\n'):
        if not collecting and re.search(start, line):
            collecting = True
        if collecting:
            lines.append(line)
            if re.match(end, line):
                seen += 1
                if seen == end_count:
                    return '\n'.join(lines)
    raise SystemExit('extraction failed: %s' % start)

open(os.path.join(out, 'module_matcher.sh'), 'w').write(
    block(r'for expected_module in', r'^done$', 2))
open(os.path.join(out, 'epoch_classify.sh'), 'w').write(
    block(r'for name in "\$\{shared\[@\]\}"; do', r'^    done$', 1))
open(os.path.join(out, 'kernel_mirror.sh'), 'w').write(
    block(r'for name in kernel-modules-extra', r'^done$', 1))
open(os.path.join(out, 'prune_kernels.sh'), 'w').write(
    block(r'^prune_kernels\(\)', r'^\}$'))
open(os.path.join(out, 'interactive_session.sh'), 'w').write(
    block(r'^interactive_session\(\)', r'^\}$'))
open(os.path.join(out, 'deferral.sh'), 'w').write(
    block(r'^if \[ "\$auto" = yes \] && interactive_session; then$', r'^rm -f "\$state/deferrals"$'))
open(os.path.join(out, 'hide_gs_driver_metainfo.sh'), 'w').write(
    block(r'^hide_gs_driver_metainfo\(\)', r'^\}$'))
open(os.path.join(out, 'audit_newer_kernels.sh'), 'w').write(
    block(r'^audit_newer_kernels\(\)', r'^\}$'))
open(os.path.join(out, 'notify_users.sh'), 'w').write(
    block(r'^notify_users\(\)', r'^\}$'))
open(os.path.join(out, 'clear_failure_notice.sh'), 'w').write(
    block(r'^clear_failure_notice\(\)', r'^\}$'))
open(os.path.join(out, 'notice_reboot_done.sh'), 'w').write(
    block(r'^notice_reboot_done\(\)', r'^\}$'))
open(os.path.join(out, 'flush_notice.sh'), 'w').write(
    block(r'^flush_notice\(\)', r'^\}$'))
open(os.path.join(out, 'kmod_action.sh'), 'w').write(
    block(r'^kmod_action=--action=install$', r'^actions=\('))
open(os.path.join(out, 'module_guard.sh'), 'w').write(
    block(r'^modinfo -k "\$new_kernel" nvidia >/dev/null', r'^    \|\| error'))
PY

# ---------- shims ----------
# rpm-db format: "<name> <version-release.arch> [<epoch:version-release>]"
# The first field always carries the full name-version like real rpm output.
mkdir -p "$shims"
cat > "$shims/rpm" <<'EOF'
#!/usr/bin/env bash
db="${MOCK_RPM_DB:-/nonexistent}"
# Real rpm semantics: a name matches field 1 exactly, or field 1 being
# name-<version> (the remainder starts with a digit) — so `rpm -q kernel-devel`
# matches kernel-devel-6.12... but never kernel-devel-matched-6.12....
match_lines() { # match_lines <name> -> prints matching db lines
    awk -v n="$1" '$1 == n || $1 ~ "^" n "-[0-9]"' "$db"
}
if [ "$1" = "-qa" ]; then
    shift; qf=""; name=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --qf) qf="$2"; shift 2 ;;
            *) name="$1"; shift ;;
        esac
    done
    if printf '%s' "$qf" | grep -q EPOCHNUM; then
        match_lines "$name" | awk '{print $3}'
    else
        match_lines "$name" | awk '{print $2}'
    fi
    exit 0
fi
if [ "$1" = "-q" ]; then
    shift; qf=""; spec=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --qf) qf="$2"; shift 2 ;;
            *) spec="$1"; shift ;;
        esac
    done
    if [ -n "$qf" ]; then
        if printf '%s' "$qf" | grep -q VENDOR; then
            echo "${MOCK_RPM_VENDOR:-Fedora Project}"
            exit 0
        fi
        if printf '%s' "$qf" | grep -q EPOCHNUM; then
            match_lines "$spec" | awk '{print $3}' | sed -n 1p
            exit 0
        fi
        match_lines "$spec" | awk '{print $1}' | sed -n 1p
        exit 0
    fi
    # plain query on an installonly name: one full name-version line per
    # installed version, exactly like real `rpm -q <name>` output
    lines=$(match_lines "$spec" | awk '{print $1}')
    [ -n "$lines" ] && { printf '%s\n' "$lines"; exit 0; }
    exit 1
fi
# rpm -qp <file>: a local package file. MOCK_RPMFILE_EVR is its epoch:version-release.
if [ "$1" = "-qp" ]; then
    echo "${MOCK_RPMFILE_EVR:-}"
    exit 0
fi
exit 0
EOF
chmod +x "$shims/rpm"

cat > "$shims/dnf" <<EOF
#!/usr/bin/env bash
[ "\$1" = "repoquery" ] && { [ -z "\${MOCK_REPOQUERY_FAIL:-}" ] || exit 1; printf '%s\n' "\$MOCK_REPOQUERY" ; exit 0; }
echo "dnf \$*" >> "\$MOCK_DNF_LOG"
exit 0
EOF
chmod +x "$shims/dnf"

cat > "$shims/loginctl" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "list-users" ]; then
    # MOCK_USERS lines: "<uid> <user> ..." like `loginctl list-users`
    printf '%s\n' "${MOCK_USERS:-}" | sed '/^$/d'
    exit 0
fi
if [ "$1" = "list-sessions" ]; then
    cat "${MOCK_SESSIONS:-/dev/null}"
    exit 0
fi
if [ "$1" = "show-session" ]; then
    sid="$2"
    while [ $# -gt 0 ]; do [ "$1" = "-p" ] && prop="$2"; shift; done
    # MOCK_SESSION_META lines: "<sid> Prop=Value Prop=Value ..."
    awk -v s="$sid" -v p="$prop" '$1 == s {
        for (i = 2; i <= NF; i++)
            if ($i ~ "^" p "=") { sub("^" p "=", "", $i); print $i; exit }
    }' "${MOCK_SESSION_META:-/dev/null}"
    exit 0
fi
exit 0
EOF
chmod +x "$shims/loginctl"

export PATH="$shims:$PATH"
export MOCK_RPM_DB="$work/rpm-db"
export MOCK_DNF_LOG="$work/dnf.log"

echo "== module matcher =="
run_matcher() { # run_matcher <expect: pass|fail> <desc> <module-basenames...>
    local expect="$1" desc="$2"; shift 2
    local -a modules=() missing_list=()
    local m expected_module alt module base found
    for m in "$@"; do modules+=("$work/lib/modules/x/$m.ko.zst"); done
    for expected_module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
        alt=${expected_module//-/_}
        found=no
        for module in "${modules[@]}"; do
            base=$(basename "$module"); base=${base%%.ko*}
            if [ "$base" = "$expected_module" ] || [ "$base" = "$alt" ]; then found=yes; break; fi
        done
        [ "$found" = yes ] || missing_list+=("$expected_module")
    done
    if [ "$expect" = pass ]; then
        [ "${#missing_list[@]}" -eq 0 ] && ok "$desc" || boom "$desc (missing: ${missing_list[*]})"
    else
        [ "${#missing_list[@]}" -gt 0 ] && ok "$desc (correctly rejected)" || boom "$desc (should have been rejected)"
    fi
}
# The harness above must match the code actually in the script, or the tests are theater.
extracted=$(cat "$work/module_matcher.sh")
harness_core='for expected_module in nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem; do
    alt=${expected_module//-/_}
    found=no
    for module in "${modules[@]}"; do
        base=$(basename "$module"); base=${base%%.ko*}
        if [ "$base" = "$expected_module" ] || [ "$base" = "$alt" ]; then found=yes; break; fi
    done
    [ "$found" = yes ] || error "Kernel module'
printf '%s' "$extracted" | grep -qF "$harness_core" \
    && ok "extracted matcher matches harness" || boom "extracted matcher drifted from harness"

run_matcher pass "five hyphenated modules" nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem
run_matcher pass "five underscored modules" nvidia nvidia_modeset nvidia_drm nvidia_uvm nvidia_peermem
run_matcher pass "six modules tolerated" nvidia nvidia-modeset nvidia-drm nvidia-uvm nvidia-peermem nvidia-something
run_matcher fail "peermem missing" nvidia nvidia-modeset nvidia-drm nvidia-uvm

echo "== epoch classifier =="
run_classify() { # run_classify <desc> <have> <want> <expect: reinstall|upgrade|downgrade>
    local desc="$1" have="$2" want="$3" expect="$4"
    local -a shared=("somepkg") reinstall=() upgrade=() downgrade=()
    local name=somepkg rpmfusion_repos=()
    export MOCK_REPOQUERY="$want"
    printf 'somepkg %s %s\n' "$have" "$have" > "$work/rpm-db"
    # shellcheck disable=SC1090
    source "$work/epoch_classify.sh"
    local got=reinstall
    [ "${#upgrade[@]}" -gt 0 ] && got=upgrade
    [ "${#downgrade[@]}" -gt 0 ] && got=downgrade
    check "$desc" "$expect" "$got"
}
run_classify "equal versions -> reinstall"      "0:620.85.02-1.fc45" "0:620.85.02-1.fc45" reinstall
run_classify "newer want -> upgrade"             "0:620.85.02-1.fc45" "0:620.133.02-1.fc45" upgrade
run_classify "older want -> downgrade"           "0:620.133.02-1.fc45" "0:620.85.02-1.fc45" downgrade
run_classify "epoch 0 vs epoch 3 -> upgrade"    "0:620.85.02-1.fc45" "3:570.133.07-1.fc45" upgrade
run_classify "epoch 3 vs epoch 0 -> downgrade"  "3:570.133.07-1.fc45" "0:620.85.02-1.fc45" downgrade

echo "== kernel subpackage mirror =="
K1="6.12.10-200.fc45.x86_64"; K2="6.12.12-205.fc45.x86_64"
mirror_case() { # mirror_case <desc> <expected-csv> <installed-subpackage-names...>
    local desc="$1" expected_csv="$2"; shift 2
    local -a kernels=("kernel-$K2" "kernel-core-$K2" "kernel-modules-core-$K2" "kernel-modules-$K2")
    local p
    : > "$work/rpm-db"
    for p in "$@"; do printf '%s-%s %s 0:%s\n' "$p" "$K1" "$K1" "$K1" >> "$work/rpm-db"; done
    local old_kernel="$K1" new_kernel="$K2"
    # shellcheck disable=SC1090
    source "$work/kernel_mirror.sh"
    local got
    got=$(printf '%s\n' "${kernels[@]:4}" | sort | paste -sd,)
    check "$desc" "$expected_csv" "$got"
}
mirror_case "modules-extra+devel installed -> all mirrored" \
    "kernel-devel-6.12.12-205.fc45.x86_64,kernel-devel-matched-6.12.12-205.fc45.x86_64,kernel-modules-extra-6.12.12-205.fc45.x86_64" \
    kernel-modules-extra kernel-devel kernel-devel-matched
mirror_case "nothing extra installed -> nothing mirrored" "" kernel
mirror_case "devel-matched only" "kernel-devel-matched-6.12.12-205.fc45.x86_64" kernel-devel-matched

# The same modinfo shim, available early: with no MOCK_MODINFO it answers nothing.
cat > "$shims/modinfo" <<'EOF'
#!/usr/bin/env bash
# MOCK_MODINFO lines: "<kver> <signer>"; no line = no module for that kernel.
kver=""; while [ $# -gt 0 ]; do [ "$1" = "-k" ] && kver="$2"; shift; done
[ -n "$kver" ] || { echo "${MOCK_MODINFO_VERSION:-}"; exit 0; }
awk -v k="$kver" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "${MOCK_MODINFO:-/dev/null}"
EOF
chmod +x "$shims/modinfo"

echo "== prune kernels =="
expected_signer="ublue kernel"   # prune_kernels keeps the newest kernel signed by this
prune_case() { # prune_case <desc> <expected-csv> <oldk> <newk> <db-lines "name version"...>
    local desc="$1" expected="$2" oldk="$3" newk="$4"; shift 4
    : > "$work/rpm-db"; : > "$work/dnf.log"
    local line name ver
    for line in "$@"; do
        name=${line%% *}; ver=${line#* }
        printf '%s-%s %s 0:%s\n' "$name" "$ver" "$ver" "$ver" >> "$work/rpm-db"
    done
    local old_kernel="$oldk" new_kernel="$newk"
    # shellcheck disable=SC1090
    source "$work/prune_kernels.sh"
    prune_kernels
    local got
    got=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log" | tr ' ' '\n' | sed '/^$/d' | sort | paste -sd,)
    check "$desc" "$expected" "$got"
}
OLDK="6.12.10-200.fc45.x86_64"; NEWK="6.12.12-205.fc45.x86_64"; OLD2="6.11.1-100.fc45.x86_64"
prune_case "old kernel pruned, keep running+new" \
    "kernel-6.11.1-100.fc45.x86_64,kernel-core-6.11.1-100.fc45.x86_64,kernel-devel-6.11.1-100.fc45.x86_64,kernel-modules-6.11.1-100.fc45.x86_64,kernel-modules-core-6.11.1-100.fc45.x86_64,kernel-modules-extra-6.11.1-100.fc45.x86_64" \
    "$OLDK" "$NEWK" \
    "kernel $OLDK" "kernel-core $OLDK" "kernel-modules $OLDK" "kernel-modules-core $OLDK" "kernel-modules-extra $OLDK" "kernel-devel $OLDK" \
    "kernel $NEWK" "kernel-core $NEWK" "kernel-modules $NEWK" "kernel-modules-core $NEWK" "kernel-modules-extra $NEWK" "kernel-devel $NEWK" \
    "kernel $OLD2" "kernel-core $OLD2" "kernel-modules $OLD2" "kernel-modules-core $OLD2" "kernel-modules-extra $OLD2" "kernel-devel $OLD2"
prune_case "partial old install: missing subpackage not queued" \
    "kernel-6.11.1-100.fc45.x86_64,kernel-core-6.11.1-100.fc45.x86_64,kernel-modules-6.11.1-100.fc45.x86_64,kernel-modules-core-6.11.1-100.fc45.x86_64" \
    "$OLDK" "$NEWK" \
    "kernel $OLDK" "kernel-core $OLDK" "kernel-modules $OLDK" "kernel-modules-core $OLDK" \
    "kernel $NEWK" "kernel-core $NEWK" "kernel-modules $NEWK" "kernel-modules-core $NEWK" \
    "kernel $OLD2" "kernel-core $OLD2" "kernel-modules $OLD2" "kernel-modules-core $OLD2"
prune_case "only two kernels: nothing pruned" "" "$OLDK" "$NEWK" \
    "kernel $OLDK" "kernel-core $OLDK" \
    "kernel $NEWK" "kernel-core $NEWK"

echo "== interactive session =="
MOCK_SESSIONS="$work/sessions"; export MOCK_SESSIONS
MOCK_SESSION_META="$work/sessions-meta"; export MOCK_SESSION_META
# desktop user session on seat0
printf '2 1000 alice seat0\n' > "$work/sessions"
printf '2 Seat=seat0 Class=user\n' > "$work/sessions-meta"
# shellcheck disable=SC1090
source "$work/interactive_session.sh"
interactive_session && ok "desktop user session detected" || boom "desktop user session missed"
# GDM greeter on seat0 (nobody logged in): must NOT count as interactive,
# or the timer defers on every idle login screen
printf '1 42 gdm seat0\n' > "$work/sessions"
printf '1 Seat=seat0 Class=greeter\n' > "$work/sessions-meta"
interactive_session && boom "greeter session false positive (defers forever)" || ok "greeter session not interactive"
# ssh session: user class but no seat
printf '3 1000 bob\n' > "$work/sessions"
printf '3 Class=user\n' > "$work/sessions-meta"
interactive_session && boom "ssh-only session false positive" || ok "ssh-only session not interactive"

echo "== deferral counter =="
state="$work/state"; export state
# shellcheck disable=SC1090
source "$work/flush_notice.sh"
installed_script=/usr/local/sbin/ublue-nvidia-sync; export installed_script
# The block ends with exit 0 in the branch, so run it in a subshell and keep counting.
interactive_session() { return 0; }
notify_users() { [ "$persist_notice" = no ] || { echo "PERSISTED-UNSAFE"; return 1; }; echo "NOTIFY:$2"; }
( auto=yes; source "$work/deferral.sh" ) >/dev/null
( auto=yes; source "$work/deferral.sh" ) >/dev/null
[ "$(cat "$state/deferrals")" = 2 ] && ok "two deferrals counted, no nag" || boom "deferral count wrong after two"
out=$( auto=yes; source "$work/deferral.sh" )
echo "$out" | grep -q "^NOTIFY:" && ! echo "$out" | grep -q PERSISTED-UNSAFE && ok "third deferral notifies, live only" || boom "deferral nag wrong: $out"
# A run that gets past the check clears the counter.
( auto=no; source "$work/deferral.sh" ) >/dev/null
[ ! -f "$state/deferrals" ] && ok "counter cleared when the update proceeds" || boom "deferral counter not cleared"

echo "== newer kernels without a driver =="
cat > "$shims/modinfo" <<'EOF'
#!/usr/bin/env bash
# MOCK_MODINFO lines: "<kver> <signer>"; no line = no module for that kernel.
kver=""; while [ $# -gt 0 ]; do [ "$1" = "-k" ] && kver="$2"; shift; done
[ -n "$kver" ] || { echo "${MOCK_MODINFO_VERSION:-}"; exit 0; }
awk -v k="$kver" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "${MOCK_MODINFO:-/dev/null}"
EOF
chmod +x "$shims/modinfo"
cat > "$shims/grubby" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "--default-kernel" ]; then echo "${MOCK_DEFAULT:-/boot/vmlinuz-7.3.8-300.fc45.x86_64}"; exit 0; fi
[ "$1" = "--set-default" ] && { echo "set-default $2" >> "$MOCK_GRUBBY_LOG"; exit 0; }
exit 0
EOF
chmod +x "$shims/grubby"
# rpm db: field 1 = name-version, field 2 = version-release.arch, field 3 = NEVRA-ish
cat > "$work/rpm-db" <<'EOF'
kernel-core-7.3.8-300.fc45.x86_64 7.3.8-300.fc45.x86_64 0:7.3.8-1
kernel-core-7.3.9-100.fc45.x86_64 7.3.9-100.fc45.x86_64 0:7.3.9-1
kernel-modules-7.3.9-100.fc45.x86_64 7.3.9-100.fc45.x86_64 0:7.3.9-1
kernel-core-6.12.0-0.fc45.x86_64 6.12.0-0.fc45.x86_64 0:6.12-1
EOF
export MOCK_RPM_DB="$work/rpm-db" MOCK_DNF_LOG="$work/dnf.log" MOCK_GRUBBY_LOG="$work/grubby.log"
printf '7.3.8-300.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
export MOCK_MODINFO="$work/modinfo"
# The boot default points at the driverless newer kernel to prove it gets corrected.
MOCK_DEFAULT=/boot/vmlinuz-7.3.9-100.fc45.x86_64; export MOCK_DEFAULT
old_kernel=7.3.8-300.fc45.x86_64; old_driver=620.85.02; expected_signer="ublue kernel"
old_signer="ublue kernel"
MOCK_REPOQUERY=updates; export MOCK_REPOQUERY   # where the newer kernel came from
auto=no   # the real script always sets it; set -u is fatal on a bare read
# shellcheck disable=SC1090
source "$work/audit_newer_kernels.sh"
confirm() { :; }
notify_users() { echo "NOTIFY:$1"; }
: > "$work/dnf.log"; : > "$work/grubby.log"
# By hand, detached from any terminal so the prompt reads "no": nothing is removed
# and the run goes on.
declare -p old_kernel old_signer expected_signer auto state MOCK_RPM_DB MOCK_MODINFO MOCK_REPOQUERY MOCK_DNF_LOG MOCK_GRUBBY_LOG MOCK_DEFAULT > "$work/audit-env.sh"
setsid --wait bash -c 'source "$1"; source "$2"; audit_newer_kernels' _ "$work/audit-env.sh" "$work/audit_newer_kernels.sh" > "$work/audit.out" 2>&1 </dev/null
[ ! -s "$work/dnf.log" ] && grep -q "Keeping them" "$work/audit.out" && ok "declining keeps the kernel and the run continues" || boom "decline path wrong: $(tail -2 "$work/audit.out")"
: > "$work/grubby.log"
out=$( auto=yes; audit_newer_kernels )
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
echo "$rem" | grep -q 'kernel-core-7.3.9-100.fc45.x86_64' && echo "$rem" | grep -q 'kernel-modules-7.3.9' && ok "driverless newer kernel removed with its installed subpackages" || boom "stale kernel not removed: $rem"
echo "$rem" | grep -q '7.3.8' && boom "RUNNING kernel in remove list!" || ok "running kernel untouched"
echo "$rem" | grep -q '6.12' && boom "older kernel wrongly removed" || ok "older kernel not in scope"
echo "$rem" | grep -q 'kernel-devel-7.3.9' && boom "subpackage not installed was queued" || ok "only installed subpackages queued"
grep -q "set-default /boot/vmlinuz-$old_kernel" "$work/grubby.log" && ok "driverless default boot kernel corrected" || boom "default kernel not corrected"
# A newer kernel WITH a uBlue module is a pending update: no removal, default untouched.
printf '7.3.8-300.fc45.x86_64 ublue kernel\n7.3.9-100.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
: > "$work/dnf.log"; : > "$work/grubby.log"
audit_newer_kernels > /dev/null 2>&1 || boom "audit failed on pending kernel"
[ ! -s "$work/dnf.log" ] && [ ! -s "$work/grubby.log" ] && ok "pending update kernel left alone" || boom "pending kernel touched"
# A non-Fedora kernel is never removed, but a default pointing at it still gets corrected.
printf '7.3.8-300.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
MOCK_REPOQUERY=koji-build MOCK_DEFAULT=/boot/vmlinuz-7.3.9-100.fc45.x86_64
export MOCK_REPOQUERY MOCK_DEFAULT
: > "$work/dnf.log"; : > "$work/grubby.log"
audit_newer_kernels > /dev/null 2>&1 || boom "audit failed on non-Fedora kernel"
[ ! -s "$work/dnf.log" ] && grep -q "set-default /boot/vmlinuz-$old_kernel" "$work/grubby.log" && ok "non-Fedora kernel kept, boot default still corrected" || boom "non-Fedora kernel handled wrong"
MOCK_REPOQUERY=updates; export MOCK_REPOQUERY; unset MOCK_DEFAULT
# Timer mode removes without a prompt and notifies.
printf '7.3.8-300.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
: > "$work/dnf.log"
out=$( auto=yes; source "$work/audit_newer_kernels.sh"; audit_newer_kernels )
echo "$out" | grep -q "^NOTIFY:" && grep -q "remove" "$work/dnf.log" && ok "auto mode removes and notifies" || boom "auto mode did not remove/notify"

# Under a working RPM Fusion driver the default is NOT moved (M2).
old_signer="fedoraca"
MOCK_DEFAULT=/boot/vmlinuz-7.3.9-100.fc45.x86_64; export MOCK_DEFAULT
: > "$work/grubby.log"; : > "$work/dnf.log"
( source "$work/audit_newer_kernels.sh"; audit_newer_kernels ) >/dev/null 2>&1
[ ! -s "$work/grubby.log" ] && ok "RPM Fusion driver: default not moved (default was on the newer kernel)" || boom "default moved under an RPM Fusion driver"
# And the same data under uBlue: removal is offered only with the uBlue driver; under RPM
# Fusion nothing is removed.
( source "$work/audit_newer_kernels.sh"; audit_newer_kernels ) > "$work/audit.out" 2>&1
[ ! -s "$work/dnf.log" ] && grep -q "left in place" "$work/audit.out" && ok "RPM Fusion driver: newer kernel left in place" || boom "kernel removed under an RPM Fusion driver"
: > "$work/dnf.log"
unset MOCK_DEFAULT
old_signer="ublue kernel"
# The notices an unattended run leaves behind: one file per kind, shown once per user
# through --notice's stamp, retired only when really stale.
# shellcheck disable=SC1090
source "$work/notify_users.sh"   # the real function (no notify-send here: it stores, then returns)
# shellcheck disable=SC1090
source "$work/clear_failure_notice.sh"
# shellcheck disable=SC1090
source "$work/notice_reboot_done.sh"
persist_notice=yes
rm -f "$state"/notice "$state"/notice.*
( auto=yes; notify_users "NVIDIA driver updated" "Reboot before starting games." reboot )
[ -s "$state/notice.reboot" ] && ok "timer notification is stored under its kind" || boom "timer notification not persisted"
# A later failure cannot overwrite the pending reboot notice, and a success clears the
# failure only (the scenario from review round 4).
( auto=yes; notify_users "uBlue NVIDIA Sync update failed" "Run it by hand." failure )
[ -s "$state/notice.failure" ] && ok "a failure is written to its own file" || boom "failure notice file not written"
clear_failure_notice
[ ! -f "$state/notice.failure" ] && [ -s "$state/notice.reboot" ] && ok "failure kept apart; success clears only the failure" || boom "reboot notice lost or failure kept"
printf 'uBlue NVIDIA Sync update failed\nRun it by hand.\n' > "$state/notice.failure"
clear_failure_notice
[ ! -f "$state/notice.failure" ] && ok "a successful run clears a failure notice" || boom "failure notice not cleared"
clear_failure_notice && ok "clearing with no failure notice is harmless" || boom "clear crashed on missing file"
# Live messages (shown at the desk) are not stored and replayed.
( auto=yes; persist_notice=no notify_users "Updates are waiting" "skipped 4 days" )
ls "$state"/notice.info >/dev/null 2>&1 && boom "live message persisted" || ok "message shown live is not stored again"
# flush echoes every notice; the files stay, the per-user stamps decide who has seen them.
shown=$( auto=no; flush_notice )
n=$(echo "$shown" | grep -c "^Notice from the last unattended run")
[ "$n" -eq 1 ] && [ -s "$state/notice.reboot" ] && ok "flush echoes each notice once and leaves it to the stamps" || boom "flush wrong ($n lines): $shown"
# A reboot notice is stale once the loaded module is the one on disk: dropped, not echoed.
notice_reboot_done() { return 0; }
shown=$( auto=no; flush_notice )
[ -z "$shown" ] && [ ! -f "$state/notice.reboot" ] && ok "reboot notice dropped once the reboot happened" || boom "stale reboot notice echoed: $shown"
notice_reboot_done() { return 1; }
# An informational notice retires after a week.
printf 'Removed a kernel\nKernel 7.3.9.\n' > "$state/notice.info"
touch -d "10 days ago" "$state/notice.info"
shown=$( auto=no; flush_notice )
[ -z "$shown" ] && [ ! -f "$state/notice.info" ] && ok "info notice retires after a week" || boom "old info notice kept: $shown"
printf 'Removed a kernel\nKernel 7.3.9.\n' > "$state/notice.info"
shown=$( auto=no; flush_notice )
echo "$shown" | grep -q "Removed a kernel" && ok "fresh info notice is echoed" || boom "fresh info notice lost"
# The old single-file format (up to 0.2.4) is removed, never shown.
printf 'old\nold\n' > "$state/notice"
( auto=no; flush_notice ) >/dev/null
[ ! -f "$state/notice" ] && ok "legacy single-file notice removed" || boom "legacy notice kept"
rm -f "$state"/notice.*
# The reboot check itself: loaded version against the on-disk one.
real_cat() { command cat "$@"; }
MOCK_MODINFO_VERSION=620.85.02; export MOCK_MODINFO_VERSION   # the driver on disk
sysfs=$work/sys; mkdir -p "$sysfs/module/nvidia"
cat() { if [ "$1" = "/sys/module/nvidia/version" ]; then real_cat "$sysfs/module/nvidia/version"; else real_cat "$@"; fi; }
printf '620.85.02\n' > "$sysfs/module/nvidia/version"
# shellcheck disable=SC1090
source "$work/notice_reboot_done.sh"
notice_reboot_done && ok "reboot done: loaded version equals the driver on disk" || boom "reboot check false negative"
printf '620.85.03\n' > "$sysfs/module/nvidia/version"
notice_reboot_done && boom "reboot check false positive (versions differ)" || ok "reboot not done while versions differ"
: > "$sysfs/module/nvidia/version"
notice_reboot_done && boom "reboot check true with no module loaded" || ok "no module loaded: reboot not treated as done"
unset -f cat
# The hand-off loop: one user with a session bus gets --notice as that user, with their
# own home and no inherited XDG_CACHE_HOME; a failed lookup or no socket means no hand-off.
sed "s|/run/user/|$work/run/user/|g" "$work/flush_notice.sh" > "$work/flush-local.sh"
mkdir -p "$work/run/user/1000"
python3 -c "import socket,os,sys; p=sys.argv[1]; os.path.exists(p) and os.unlink(p); s=socket.socket(socket.AF_UNIX); s.bind(p)" "$work/run/user/1000/bus"
cat > "$shims/getent" <<'EOF'
#!/usr/bin/env bash
[ -z "${MOCK_GETHENT_FAIL:-}" ] || exit 2
printf '%s\n' "$MOCK_GETHENT"
EOF
chmod +x "$shims/getent"
cat > "$shims/runuser" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_RUNUSER_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$shims/runuser"
printf '#!/bin/sh\nexit 0\n' > "$work/fake-notice"; chmod +x "$work/fake-notice"
export MOCK_USERS="1000 alice" MOCK_RUNUSER_LOG="$work/runuser.log"
# Same columns as a real passwd entry: name, password, uid, gid, gecos, home, shell.
export MOCK_GETHENT="alice:x:1000:1000:Alice:$work/home-alice:/bin/bash"
printf 'NVIDIA driver updated\nReboot before starting games.\n' > "$state/notice.reboot"
: > "$work/runuser.log"
( set -eE; installed_script="$work/fake-notice"; source "$work/flush-local.sh"; flush_notice ) > "$work/flush.out" 2>&1
rc=$?
line=$(head -1 "$work/runuser.log")
[ "$rc" -eq 0 ] && echo "$line" | grep -q -- "HOME=$work/home-alice" && echo "$line" | grep -q -- "XDG_CACHE_HOME= " && echo "$line" | grep -q -- "$work/fake-notice --notice" \
    && ok "notice handed to the logged-in user as that user, cache path not inherited" || boom "hand-off wrong (rc=$rc): $line"
: > "$work/runuser.log"
( set -eE; installed_script=/nonexistent; source "$work/flush-local.sh"; flush_notice ) >/dev/null 2>&1
[ ! -s "$work/runuser.log" ] && ok "no hand-off while the installed script does not exist" || boom "hand-off to a missing script"
: > "$work/runuser.log"
( set -eE; MOCK_GETHENT_FAIL=1; export MOCK_GETHENT_FAIL; installed_script="$work/fake-notice"; source "$work/flush-local.sh"; flush_notice ) > "$work/flush.out" 2>&1
rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$work/runuser.log" ] && ok "a failed home lookup skips the user without aborting" || boom "failed getent aborted the flush (rc=$rc)"
rm -f "$work/run/user/1000/bus"
: > "$work/runuser.log"
( set -eE; installed_script="$work/fake-notice"; source "$work/flush-local.sh"; flush_notice ) >/dev/null 2>&1
[ ! -s "$work/runuser.log" ] && ok "no hand-off without a session bus" || boom "hand-off without a session bus"
unset MOCK_USERS MOCK_RUNUSER_LOG MOCK_GETHENT MOCK_GETHENT_FAIL
rm -f "$state/notice.reboot"
# A failing origin query leaves the kernel alone instead of aborting: the audit runs
# under the script's strict mode here, so a missing `|| true` would abort it.
: > "$work/dnf.log"
( set -eE; MOCK_REPOQUERY_FAIL=1; export MOCK_REPOQUERY_FAIL; source "$work/audit_newer_kernels.sh"; audit_newer_kernels ) > "$work/audit.out" 2>&1
rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$work/dnf.log" ] && ok "origin query failure: run continues, kernel kept" || boom "origin query failure aborted (rc=$rc)"
unset MOCK_REPOQUERY_FAIL

echo "== prune never leaves a single kernel =="
# Running a driverless newer kernel: the older kernel with the driver must survive.
# 7.3.8 has the driver; 7.3.9 is running without one; 7.3.10 is the pending new one.
cat > "$work/rpm-db" <<'EOF'
kernel-core-7.3.8-300.fc45.x86_64 7.3.8-300.fc45.x86_64 0:7.3.8-1
kernel-core-7.3.9-100.fc45.x86_64 7.3.9-100.fc45.x86_64 0:7.3.9-1
kernel-core-7.3.10-200.fc45.x86_64 7.3.10-200.fc45.x86_64 0:7.3.10-1
EOF
printf '7.3.8-300.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
: > "$work/dnf.log"
# shellcheck disable=SC1090
source "$work/prune_kernels.sh"
old_kernel=7.3.9-100.fc45.x86_64 new_kernel=7.3.10-200.fc45.x86_64
prune_kernels >/dev/null
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
echo "$rem" | grep -q '7.3.8' && boom "kernel with a working driver was pruned" || ok "newest kernel with a driver kept"
echo "$rem" | grep -q '7.3.9' && boom "running kernel pruned" || ok "running (driverless) kernel still kept"
[ -z "$rem" ] && ok "nothing else to prune" || boom "unexpected removal: $rem"
# When the running kernel itself has the driver, nothing extra is kept.
printf '7.3.9-100.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
: > "$work/dnf.log"
prune_kernels >/dev/null
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
echo "$rem" | grep -q '7.3.8' && ok "older driverless kernel pruned normally" || boom "expected prune did not happen: $rem"
# A newer kernel the audit left alone (Koji build, or the user declined) is never pruned
# as "old": pruning only looks below the running kernel.
cat > "$work/rpm-db" <<'KERNELS'
kernel-core-7.3.8-300.fc45.x86_64 7.3.8-300.fc45.x86_64 0:7.3.8-1
kernel-core-7.3.9-100.fc45.x86_64 7.3.9-100.fc45.x86_64 0:7.3.9-1
kernel-core-7.3.10-200.fc45.x86_64 7.3.10-200.fc45.x86_64 0:7.3.10-1
KERNELS
printf '7.3.9-100.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
: > "$work/dnf.log"
old_kernel=7.3.9-100.fc45.x86_64 new_kernel=7.3.11-100.fc45.x86_64
prune_kernels >/dev/null
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
echo "$rem" | grep -q '7.3.8' && ! echo "$rem" | grep -q '7.3.10' && ok "newer kernel left alone by the audit is not pruned" || boom "prune touched a newer kernel or kept the old one: $rem"
grep -q "clean_requirements_on_remove=False" "$work/dnf.log" && ok "kernel removal keeps dependencies that were pulled in" || boom "clean_requirements_on_remove not disabled"
# Pre-flight (/boot low, before the transaction): the new kernel is not installed yet.
# It counts as kept, so the old kernel IS pruned here (otherwise /boot never gets room).
cat > "$work/rpm-db" <<'KERNELS'
kernel-core-7.3.7-300.fc45.x86_64 7.3.7-300.fc45.x86_64 0:7.3.7-1
kernel-core-7.3.8-300.fc45.x86_64 7.3.8-300.fc45.x86_64 0:7.3.8-1
KERNELS
printf '7.3.8-300.fc45.x86_64 ublue kernel\n' > "$work/modinfo"
: > "$work/dnf.log"
old_kernel=7.3.8-300.fc45.x86_64 new_kernel=7.3.9-100.fc45.x86_64
prune_kernels >/dev/null
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
echo "$rem" | grep -q '7.3.7' && ok "pre-flight prunes the old kernel when the new one is incoming" || boom "pre-flight prune pruned nothing (regression)"
# Driver-only update: running kernel = new kernel, driver replaced and never booted. The
# older kernel must stay so the machine keeps two kernels.
cat > "$work/rpm-db" <<'KERNELS'
kernel-core-7.3.8-300.fc45.x86_64 7.3.8-300.fc45.x86_64 0:7.3.8-1
kernel-core-7.3.9-100.fc45.x86_64 7.3.9-100.fc45.x86_64 0:7.3.9-1
KERNELS
printf '7.3.9-100.fc45.x86_64 ublue kernel\n' > "$work/modinfo"   # running kernel = the one with the driver
old_kernel=7.3.9-100.fc45.x86_64 new_kernel=7.3.9-100.fc45.x86_64
: > "$work/dnf.log"
prune_kernels >/dev/null
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
[ -z "$rem" ] && ok "driver-only update keeps the older kernel (two kernels kept)" || boom "pruned down to one kernel: $rem"
cat >> "$work/rpm-db" <<'KERNELS'
kernel-core-7.3.5-300.fc45.x86_64 7.3.5-300.fc45.x86_64 0:7.3.5-1
KERNELS
: > "$work/dnf.log"
prune_kernels >/dev/null
rem=$(sed -n 's/^dnf -y --setopt=clean_requirements_on_remove=False remove //p' "$work/dnf.log")
echo "$rem" | grep -q '7.3.5' && ! echo "$rem" | grep -q '7.3.8' && ok "floor keeps only the newest other kernel" || boom "three-kernel floor wrong: $rem"

echo "== --notice (desktop login) =="
# The real script, run as a plain user with the state dir pointed at a temp dir.
sed -e "s|^state=/var/lib/ublue-nvidia-sync\$|state=$work/state|" -e "s|/sys/module/nvidia/version|$work/nvidia-version|g" \
    "$here/ublue-nvidia-sync.sh" > "$work/uns-notice.sh"
: > "$work/nvidia-version"   # no module loaded
mkdir -p "$work/state" "$work/home/.cache" "$work/notice-bin"
printf '%s\n' '#!/usr/bin/env bash' 'echo "notify-send: $*" >> "$0.calls"' > "$work/notice-bin/notify-send"
NOTICE_CALLS=$work/notice-bin/notify-send.calls
chmod +x "$work/notice-bin/notify-send"
: > "$NOTICE_CALLS"
# sysfs is not readable here, so the reboot comparison must be stubbed: the script reads
# /sys/module/nvidia/version; the "reboot done" cases are covered by notice_reboot_done above.
run_notice() { env -u XDG_CACHE_HOME HOME="$work/home" PATH="$work/notice-bin:$shims:/usr/bin:/bin" bash "$work/uns-notice.sh" --notice 2>&1; }
count() { real_cat "$NOTICE_CALLS" 2>/dev/null | wc -l | tr -d ' '; }
printf 'NVIDIA driver updated\nReboot before starting games.\n' > "$work/state/notice.reboot"
c=$(count); run_notice; [ "$(count)" -eq $((c + 1)) ] && ok "login notice shown" || boom "login notice not shown"
run_notice; [ "$(count)" -eq $((c + 1)) ] && ok "same notice not shown twice" || boom "notice repeated"
# A failure arriving the same night is a separate slot: it is shown too, and the reboot
# notice is not shown again (its stamp stands).
printf 'uBlue NVIDIA Sync update failed\nRun it by hand.\n' > "$work/state/notice.failure"
run_notice; [ "$(count)" -eq $((c + 2)) ] && ok "a second kind is shown; the first is not repeated" || boom "second notice wrong: $(count)"
# A new reboot notice (file rewritten, newer than the stamp) is shown.
sleep 1; printf 'NVIDIA driver updated\nReboot before starting games. Kernel 7.3.9.\n' > "$work/state/notice.reboot"
run_notice; [ "$(count)" -eq $((c + 3)) ] && ok "a new notice is shown" || boom "new notice not shown"
rm -f "$work/state"/notice.*; run_notice; [ "$(count)" -eq $((c + 3)) ] && ok "no notice files: silent" || boom "shown without a notice"
grep -q '^Exec=\$installed_script --notice$' "$here/ublue-nvidia-sync.sh" && ok "autostart Exec is a plain path and flag" || boom "autostart Exec is not plain"
# The reboot branch of --notice: shown while the loaded module is older than the driver on
# disk, skipped once they are equal.
c=$(count)
printf '620.85.01\n' > "$work/nvidia-version"   # loaded: the previous driver
MOCK_MODINFO_VERSION=620.85.02   # on disk: the new one
export MOCK_MODINFO_VERSION
printf 'NVIDIA driver updated\nReboot before starting games.\n' > "$work/state/notice.reboot"
run_notice; [ "$(count)" -eq $((c + 1)) ] && ok "reboot notice shown while the reboot is pending" || boom "pending reboot notice not shown"
rm -f "$work/home/.cache/ublue-nvidia-sync.seen.reboot"
printf '620.85.02\n' > "$work/nvidia-version"   # rebooted: loaded = on disk
run_notice; [ "$(count)" -eq $((c + 1)) ] && ok "reboot notice skipped once the reboot happened" || boom "reboot notice shown after the reboot"
rm -f "$work/state/notice.reboot"
# An info notice older than a week is skipped; a fresh one is shown.
c=$(count)
printf 'Removed a kernel\nKernel 7.3.10.\n' > "$work/state/notice.info"
touch -d "10 days ago" "$work/state/notice.info"
run_notice; [ "$(count)" -eq "$c" ] && ok "info notice older than a week is skipped" || boom "old info notice shown"
printf 'Removed a kernel\nKernel 7.3.10.\n' > "$work/state/notice.info"
run_notice; [ "$(count)" -eq $((c + 1)) ] && ok "fresh info notice shown" || boom "fresh info notice not shown"
rm -f "$work/state"/notice.* "$work/home/.cache"/ublue-nvidia-sync.seen.*
unset MOCK_MODINFO_VERSION

echo "== kmod reinstall on an unchanged NEVR =="
# uBlue's kmod-nvidia NEVR carries no kernel version: a kernel bump with the same driver
# version ships the same NEVR as the installed package, and a plain install is skipped
# by DNF as "already installed", leaving the new kernel without a module.
kmod_case() { # kmod_case <desc> <expected kmod action> <installed EVR or ""> <file EVR>
    local desc="$1" expect="$2" have="$3" want="$4"
    if [ -n "$have" ]; then
        printf 'kmod-nvidia 620.85.02-2.fc45.x86_64 %s\n' "$have" > "$work/rpm-db"
    else
        : > "$work/rpm-db"
    fi
    local kmod=/tmp/kmod-nvidia-7.3.9-300.fc45.x86_64-620.85.02-2.fc45.x86_64.rpm
    # shellcheck disable=SC2034  # read by the sourced block
    local -a kernels=("kernel-7.3.9-300.fc45.x86_64") drivers=("/tmp/nvidia-driver.rpm") actions=()
    # shellcheck disable=SC2034  # read by the sourced block
    local selinux_action=--action=upgrade updating=no kmod_action kmod_evr
    # shellcheck disable=SC1090
    MOCK_RPMFILE_EVR="$want" source "$work/kmod_action.sh" >/dev/null
    check "$desc" "$expect" "$kmod_action"
    # The kmod must sit under its own action, never under the kernel's --action=install.
    check "$desc: kmod placed under that action" "$expect $kmod" "${actions[0]} ${actions[1]}"
}
kmod_case "same NEVR (kernel bump, same driver) -> reinstall" --action=reinstall "3:620.85.02-2.fc45" "3:620.85.02-2.fc45"
kmod_case "newer driver -> install"                          --action=install   "3:620.85.02-2.fc45" "3:620.133.07-1.fc45"
kmod_case "same version, new release -> install"             --action=install   "3:620.85.02-2.fc45" "3:620.85.02-3.fc45"
kmod_case "no kmod installed yet (first switch) -> install"  --action=install   ""                   "3:620.85.02-2.fc45"

echo "== missing module for the new kernel =="
module_guard_case() { # module_guard_case <desc> <expect: ok|error> <modinfo exit code>
    local desc="$1" expect="$2" rc="$3" got
    got=$(
        # shellcheck disable=SC2034  # read by the sourced block
        new_kernel=7.3.9-300.fc45.x86_64 installed_script=/usr/local/sbin/ublue-nvidia-sync
        modinfo() { return "$rc"; }
        error() { echo "error: $*"; exit 1; }
        # shellcheck disable=SC1090
        source "$work/module_guard.sh"
        echo ok
    )
    case "$got" in
        ok) got=ok ;;
        *"No NVIDIA module is installed for kernel 7.3.9-300.fc45.x86_64"*) got=error ;;
        *) got="unexpected: $got" ;;
    esac
    check "$desc" "$expect" "$got"
}
module_guard_case "module present -> continues"               ok    0
module_guard_case "module missing -> names the missing module" error 1

echo "== hide_gs_driver_metainfo =="
# GNOME Software's "Enable…" MOK prompt is driven by this AppStream metadata file; the
# script must remove it after every driver transaction (the RPM restores it on update).
hf="$work/driver.metainfo.xml"; echo "<component/>" > "$hf"
got=$( ( driver_metainfo_file="$hf"; source "$work/hide_gs_driver_metainfo.sh"; hide_gs_driver_metainfo; [ -e "$hf" ] && echo present || echo gone ) )
check "metainfo file removed" "gone" "$got"
got=$( ( driver_metainfo_file="$work/missing.xml"; source "$work/hide_gs_driver_metainfo.sh"; hide_gs_driver_metainfo; echo ok ) )
check "missing metainfo file is not an error" "ok" "$got"

echo "== version =="
# The script's version must match the newest release in the changelog, and --version must
# answer without root and without touching anything else.
script_version=$(sed -nE 's/^version=([0-9][0-9.]*)$/\1/p' "$here/ublue-nvidia-sync.sh")
changelog_version=$(sed -nE 's/^## \[([0-9][0-9.]*)\].*/\1/p' "$here/CHANGELOG.md" | sed -n 1p)
check "script version matches the newest changelog release" "$changelog_version" "$script_version"
got=$(env -i PATH=/usr/bin:/bin bash "$here/ublue-nvidia-sync.sh" --version 2>&1); rc=$?
check "--version prints the version" "ublue-nvidia-sync $script_version" "$got"
check "--version exits 0 without root" 0 "$rc"

echo
echo "Passed: $pass  Failed: $fail"
[ "$fail" -eq 0 ]
