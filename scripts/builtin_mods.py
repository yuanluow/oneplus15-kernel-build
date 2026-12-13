#!/usr/bin/env python3
"""Refuse to load the vendor modules in a block list (built-in sg_unblock).

usage: builtin_mods.py <kernel source root (common/)> [block,list]

Vendor modules named in the comma-separated block list (default:
oplus_secure_guard_new) are refused by load_module(), the same path as the
module_blacklist= boot parameter, so they never load.

UID hiding (getpriority/ioprio) is no longer built in: the HMA UID Fake
KernelSU module does it, with rules from the HMA config. find_user() and its
callers stay exactly as in stock so that module can hook them.

Only a function body changes: no exported symbol or struct, so the KMI CRCs
stay identical to stock. Idempotent: running it twice is fine.
"""
import os
import re
import sys

src = sys.argv[1]
block = sys.argv[2] if len(sys.argv) > 2 else "oplus_secure_guard_new"
MARK = "OP15_BUILTIN_MODS"


def die(msg):
    print(f"::error::builtin_mods: {msg}")
    sys.exit(1)


if not re.fullmatch(r"[A-Za-z0-9_,]*", block):
    die(f"bad block list {block!r}")
if not block:
    print("blocked vendor modules: (none)")
    sys.exit(0)

path = os.path.join(src, "kernel", "module", "main.c")
text = open(path, encoding="utf-8").read()
if MARK in text:
    print("kernel/module/main.c: already done")
    sys.exit(0)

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
open(path, "w", encoding="utf-8").write(text.replace(sig, sig + check, 1))
print(f"kernel/module/main.c: patched; blocked vendor modules: {block}")
