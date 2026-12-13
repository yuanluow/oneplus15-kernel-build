#!/usr/bin/env python3
"""Build userspace KernelSU modules into the kernel source tree.

usage: builtin_mods.py <kernel source root (common/)> <repo dir> <block,list> <fgetpriority 0|1>

1. Vendor module block list (built-in sg_unblock): modules named in the
   comma-separated list (default: oplus_secure_guard_new) are refused by
   load_module(), the same path as the module_blacklist= boot parameter.
2. UID hiding (when enabled): copy patches/fgetpriority.h to include/linux/,
   compute the same-app check at the entry of getpriority/setpriority
   (kernel/sys.c) and ioprio_get/ioprio_set (block/ioprio.c), before they take
   rcu_read_lock(), and make their find_user(uid) calls fgp_find_user(uid, peer):
   fgetpriority v0.0.4 decides what to hide, the HMA-UID-Fake-style origin check
   decides which isolated processes belong to which app. find_user() stays stock.

Only function bodies change: no exported symbol or struct, so the KMI CRCs
stay identical to stock. Idempotent: running it twice is fine.
"""
import os
import re
import shutil
import sys

src, repo, block, fgp = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
MARK = "OP15_BUILTIN_MODS"


def die(msg):
    print(f"::error::builtin_mods: {msg}")
    sys.exit(1)


def edit(rel, fn):
    path = os.path.join(src, rel)
    text = open(path, encoding="utf-8").read()
    if MARK in text:
        print(f"{rel}: already done")
        return
    open(path, "w", encoding="utf-8").write(fn(text))
    print(f"{rel}: patched")


# ---------------------------------------------------------------- vendor module block list
if not re.fullmatch(r"[A-Za-z0-9_,]*", block):
    die(f"bad block list {block!r}")


def block_mods(text):
    sig = "static bool blacklisted(const char *module_name)\n{\n\tconst char *p;\n\tsize_t len;\n"
    if sig not in text:
        die("kernel/module/main.c: blacklisted() not in the expected form")
    check = (
        f"\n\t/* {MARK}: vendor modules that must never load */\n"
        f"\tfor (p = \"{block}\"; *p; p += len) {{\n"
        "\t\tlen = strcspn(p, \",\");\n"
        "\t\tif (len && strlen(module_name) == len && !memcmp(module_name, p, len))\n"
        "\t\t\treturn true;\n"
        "\t\tif (p[len] == ',')\n"
        "\t\t\tlen++;\n"
        "\t}\n"
    )
    return text.replace(sig, sig + check, 1)


if block:
    edit("kernel/module/main.c", block_mods)

# ---------------------------------------------------------------- fgetpriority
if fgp == "1":
    shutil.copyfile(os.path.join(repo, "patches", "fgetpriority.h"),
                    os.path.join(src, "include", "linux", "fgetpriority.h"))

    # syscall -> how it spells a PRIO_USER query
    WHICH = {"setpriority": "PRIO_USER", "getpriority": "PRIO_USER",
             "ioprio_set": "IOPRIO_WHO_USER", "ioprio_get": "IOPRIO_WHO_USER"}

    def use_fgp(text, rel, names):
        call = re.compile(r"\bfind_user\(\s*uid\s*\)")
        for name in names:
            head = re.search(r"^SYSCALL_DEFINE\d\(" + name + r",[^)]*\)\n\{\n", text, re.M)
            if not head:
                die(f"{rel}: SYSCALL_DEFINE({name}) not found")
            end = text.index("\n}\n", head.end())
            body = text[head.end():end]
            # Upstream has 1-2 per syscall; SUSFS's PRIORITY_UID_FILTER and vendor trees
            # add more copies of the same branch. Every one is a PRIO_USER lookup.
            n = len(call.findall(body))
            if n < 1:
                die(f"{rel}: no find_user(uid) in {name}()")
            # Same-app check at entry: the lookups below run under rcu_read_lock().
            body = (f"\tbool fgp_peer = fgp_peer_allowed(which == {WHICH[name]}, who); /* {MARK} */\n"
                    + call.sub("fgp_find_user(uid, fgp_peer)", body))
            text = text[:head.end()] + body + text[end:]
            print(f"{rel}: {name}(): {n} find_user(uid) -> fgp_find_user(uid, fgp_peer)")
        if call.search(text):
            die(f"{rel}: find_user(uid) left outside the patched syscalls")
        anchor = "#include <linux/cred.h>\n"
        if anchor not in text:
            die(f"{rel}: no '#include <linux/cred.h>' to anchor the include")
        return text.replace(anchor, anchor + f"#include <linux/fgetpriority.h> /* {MARK} */\n", 1)

    def edit_fgp(rel, names):
        path = os.path.join(src, rel)
        text = open(path, encoding="utf-8").read()
        if "fgp_peer_allowed" in text:
            print(f"{rel}: already done")
            return
        if MARK in text:
            # a reused work dir patched by the older fgetpriority-only version: undo it first
            text = text.replace("fgp_find_user(uid)", "find_user(uid)")
            text = "".join(l for l in text.splitlines(True) if MARK not in l)
            print(f"{rel}: replacing the older fgetpriority patch")
        open(path, "w", encoding="utf-8").write(use_fgp(text, rel, names))
        print(f"{rel}: patched")

    edit_fgp("kernel/sys.c", ["setpriority", "getpriority"])
    edit_fgp("block/ioprio.c", ["ioprio_set", "ioprio_get"])

print(f"blocked vendor modules: {block or '(none)'}; UID hiding: {'built in (fgetpriority v0.0.4 + same-app origin check)' if fgp == '1' else 'off'}")
