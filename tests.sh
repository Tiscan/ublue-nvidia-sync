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
exit 0
EOF
chmod +x "$shims/rpm"

cat > "$shims/dnf" <<EOF
#!/usr/bin/env bash
[ "\$1" = "repoquery" ] && { printf '%s\n' "\$MOCK_REPOQUERY" ; exit 0; }
echo "dnf \$*" >> "\$MOCK_DNF_LOG"
exit 0
EOF
chmod +x "$shims/dnf"

cat > "$shims/loginctl" <<'EOF'
#!/usr/bin/env bash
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

echo "== prune kernels =="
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
    got=$(sed -n 's/^dnf -y remove //p' "$work/dnf.log" | tr ' ' '\n' | sed '/^$/d' | sort | paste -sd,)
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
installed_script=/usr/local/sbin/ublue-nvidia-sync; export installed_script
# The block ends with exit 0 in the branch, so run it in a subshell and keep counting.
interactive_session() { return 0; }
notify_users() { echo "NOTIFY:$2"; }
( auto=yes; source "$work/deferral.sh" ) >/dev/null
( auto=yes; source "$work/deferral.sh" ) >/dev/null
[ "$(cat "$state/deferrals")" = 2 ] && ok "two deferrals counted, no nag" || boom "deferral count wrong after two"
out=$( auto=yes; source "$work/deferral.sh" )
echo "$out" | grep -q "^NOTIFY:" && ok "third deferral notifies" || boom "no notification on the third deferral"
# A run that gets past the check clears the counter.
( auto=no; source "$work/deferral.sh" ) >/dev/null
[ ! -f "$state/deferrals" ] && ok "counter cleared when the update proceeds" || boom "deferral counter not cleared"

echo
echo "Passed: $pass  Failed: $fail"
[ "$fail" -eq 0 ]
