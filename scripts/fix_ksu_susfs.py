#!/usr/bin/env python3
"""Port the SUSFS KernelSU patch hunk that no longer applies on newer KernelSU.

usage: fix_ksu_susfs.py <KernelSU dir>

SUSFS's 10_enable_susfs_for_ksu.patch removes the "we should not umount on
manager!" early return from ksu_uid_should_umount() in kernel/policy/allowlist.c:
SUSFS's setuid hook handles the manager itself before asking, and expects
ksu_uid_should_umount(manager_uid) to answer from the profile like for any app.
KernelSU 3.3.2 (UID policy snapshots, 825a389) restructured that function, so the
hunk's context no longer matches although the code to remove is still there.
This makes the same change on the new layout and deletes the .rej file.
Idempotent.
"""
import os
import re
import sys

ksu = sys.argv[1]
path = os.path.join(ksu, "kernel", "policy", "allowlist.c")
rej = path + ".rej"
text = open(path, encoding="utf-8").read()

func = re.search(r"^bool ksu_uid_should_umount\(uid_t uid\)\n\{\n.*?^\}\n", text, re.S | re.M)
if not func:
    sys.exit("::error::fix_ksu_susfs: ksu_uid_should_umount() not found")
body = func.group(0)
guard = re.compile(
    r"[ \t]*if \(likely\(ksu_is_manager_appid_valid\(\)\) && unlikely\(ksu_get_manager_appid\(\) == uid % PER_USER_RANGE\)\) \{\n"
    r"[ \t]*// we should not umount on manager!\n"
    r"[ \t]*return false;\n"
    r"[ \t]*\}\n")
if guard.search(body):
    text = text.replace(body, guard.sub("", body, count=1), 1)
    open(path, "w", encoding="utf-8").write(text)
    print("kernel/policy/allowlist.c: removed the manager early return from ksu_uid_should_umount()")
else:
    print("kernel/policy/allowlist.c: ksu_uid_should_umount() has no manager early return (already ported)")
if os.path.exists(rej):
    os.remove(rej)
