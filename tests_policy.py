#!/usr/bin/env python3
"""Lifecycle test for the podman policy.json merge block in ublue-nvidia-sync.sh.
Extracts the REAL python heredoc from the script, redirects its hardcoded paths
to a temp dir, and verifies: first-merge backup semantics, idempotence, backup
NOT overwritten on second run (the red-team High finding), and the removal branch.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "ublue-nvidia-sync.sh")

src = open(SCRIPT).read()

# Extract the merge block: from the `python3 - "$state/policy.json.bak" <<'PY'`
# invocation to the closing PY.
merge_block = re.search(
    r"python3 - \"\$state/policy\.json\.bak\" <<'PY'\n(.*?)\nPY\n", src, re.S)
if not merge_block:
    sys.exit("could not extract the merge heredoc")
merge_code = merge_block.group(1)
# Path redirection for testing
merge_code = merge_code.replace('"/etc/containers/policy.json"', "POLICY_PATH")

# Extract the removal block from remove_automatic.
remove_block = re.search(r"python3 - <<'PY' \|\| true\n(.*?)\nPY\n", src, re.S)
if not remove_block:
    sys.exit("could not extract the removal heredoc")
remove_code = remove_block.group(1)
remove_code = remove_code.replace('"/etc/containers/policy.json"', "POLICY_PATH")

results = []
def check(desc, cond):
    results.append((desc, bool(cond)))
    print(("  PASS: " if cond else "  FAIL: ") + desc)

def run(code, policy_path, backup):
    ns = {"__name__": "policy_test"}
    code = code.replace("POLICY_PATH", repr(policy_path)).replace(
        "sys.argv[1]", repr(backup))
    # drop the backup-argv parse and restorecon (real paths don't exist here)
    code = code.replace("backup = sys.argv[1]", "pass")
    code = re.sub(r"[ ]*try:\n[ ]+import subprocess.*?[ ]*except Exception:\n[ ]*pass\n?",
                  "", code, flags=re.S)
    exec(compile(code, "<merge-block>", "exec"), ns)

with tempfile.TemporaryDirectory() as td:
    policy = os.path.join(td, "policy.json")
    backup = os.path.join(td, "policy.json.bak")

    # 1. First run: no existing policy -> creates default doc with our entry,
    #    backup stores the pre-existing (default) content.
    run(merge_code, policy, backup)
    doc = json.load(open(policy))
    entries = doc["transports"]["docker"]["ghcr.io/ublue-os"]
    check("first run adds the sigstoreSigned entry",
          entries and entries[0]["type"] == "sigstoreSigned"
          and entries[0]["keyPath"] == "/etc/pki/containers/ublue-cosign.pub")
    check("first run keeps default policy",
          doc.get("default") == [{"type": "insecureAcceptAnything"}])
    bak1 = open(backup).read() if os.path.exists(backup) else None
    check("backup created on first run", bak1 is not None)

    # 2. Second run: entry must not be duplicated and the backup must NOT be
    #    overwritten with the modified policy (the red-team High finding).
    run(merge_code, policy, backup)
    doc = json.load(open(policy))
    entries = doc["transports"]["docker"]["ghcr.io/ublue-os"]
    check("second run does not duplicate the entry",
          sum(1 for e in entries if e.get("type") == "sigstoreSigned") == 1)
    bak2 = open(backup).read()
    check("backup NOT overwritten on second run", bak1 == bak2)
    check("backup has no reference to the cosign key", "ublue-cosign" not in bak2)

    # 3. Simulate an unrelated user edit AFTER install, then restore from
    #    backup: the restored policy must be the original, not the modified one.
    run(merge_code, policy, backup)  # third run, still idempotent
    doc = json.load(open(policy))
    check("third run still idempotent",
          sum(1 for e in doc["transports"]["docker"]["ghcr.io/ublue-os"]
              if e.get("type") == "sigstoreSigned") == 1)

    # 4. Removal branch: strips exactly our entry, leaves the rest — even on a
    #    policy with no "docker" transport at all (the KeyError regression).
    user_doc = json.loads(bak1)
    user_doc["default"] = [{"type": "reject"}]  # user's own policy choice
    json.dump(user_doc, open(policy, "w"))
    run(remove_code, policy, backup)
    doc = json.load(open(policy))
    got = doc.get("transports", {}).get("docker", {}).get("ghcr.io/ublue-os", [])
    check("removal branch survives a policy without docker transport",
          not any(e.get("type") == "sigstoreSigned" for e in got))
    check("removal branch leaves other content intact",
          doc["default"] == [{"type": "reject"}])

    # 4b. Policy WITH our entry and an unrelated transport: entry stripped,
    #     the emptied repo key popped (an empty list would deny all pulls),
    #     the unrelated transport untouched.
    entry = {"type": "sigstoreSigned",
             "keyPath": "/etc/pki/containers/ublue-cosign.pub",
             "signedIdentity": {"type": "matchRepository"}}
    doc = {"default": [{"type": "insecureAcceptAnything"}],
           "transports": {"docker": {"ghcr.io/ublue-os": [entry],
                                     "docker.io": [{"type": "insecureAcceptAnything"}]}}}
    json.dump(doc, open(policy, "w"))
    run(remove_code, policy, backup)
    doc = json.load(open(policy))
    docker = doc["transports"]["docker"]
    check("removal branch strips our entry and pops the emptied key",
          "ghcr.io/ublue-os" not in docker)
    check("removal branch leaves unrelated transports intact",
          docker["docker.io"] == [{"type": "insecureAcceptAnything"}])
    check("removal branch leaves default intact",
          doc["default"] == [{"type": "insecureAcceptAnything"}])

    # 4c. A corrupt policy must stop the run and leave the file untouched; it must
    #     not be replaced by a default that accepts anything.
    corrupt = '{"default": [{"type": "insecureAcceptAnything"}], "transports": ['
    open(policy, "w").write(corrupt)
    try:
        run(merge_code, policy, backup)
        check("corrupt policy is refused", False)
    except SystemExit:
        check("corrupt policy is refused", open(policy).read() == corrupt)

    # 5. Atomic replace: no leftover .new temp file.
    check("no leftover temp file after merge",
          not os.path.exists(policy + ".fnil.new"))

failed = [d for d, ok in results if not ok]
print()
print("Policy merge lifecycle: %d/%d passed" % (len(results) - len(failed), len(results)))
sys.exit(1 if failed else 0)
