#!/usr/bin/env python3
"""Check that an out-of-tree module (e.g. hma_uidfake.ko) can load on the built kernel.

usage: check_ko.py <module.ko> <vmlinux.symvers>

Every symbol the module imports must be exported by the kernel, and with modversions
the CRC recorded in the module must equal the kernel's. A mismatch means
"disagrees about version of symbol" and the module does not load.
Reads both the classic __versions table and the extended one
(__version_ext_crcs / __version_ext_names) that Android 16 kernels use.
Exit 0 = loadable as far as symbols go, 1 = not.
"""
import struct
import sys


def sections(data):
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        sys.exit(f"::error::{sys.argv[1]}: not a 64-bit little-endian ELF")
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
    hdrs = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize) for i in range(shnum)]
    strtab = hdrs[shstrndx]

    def name(off, tab=strtab):
        o = tab[4] + off
        return data[o:data.index(b"\0", o)].decode()

    return {name(h[0]): h for h in hdrs}, hdrs, name


def module_imports(path):
    data = open(path, "rb").read()
    secs, hdrs, name = sections(data)

    def body(n):
        h = secs.get(n)
        return data[h[4]:h[4] + h[5]] if h else b""

    crcs = {}
    v = body("__versions")
    for off in range(0, len(v) - len(v) % 64, 64):
        crc, = struct.unpack_from("<Q", v, off)
        crcs[v[off + 8:off + 64].split(b"\0")[0].decode()] = crc & 0xFFFFFFFF
    ext_crcs, ext_names = body("__version_ext_crcs"), body("__version_ext_names")
    if ext_crcs:
        names = [n.decode() for n in ext_names.split(b"\0") if n]
        values = struct.unpack_from(f"<{len(ext_crcs) // 4}I", ext_crcs)
        if len(names) != len(values):
            sys.exit(f"::error::{path}: {len(names)} ext names but {len(values)} ext CRCs")
        crcs.update(zip(names, values))

    undefined = set()
    symtab = secs.get(".symtab")
    if symtab:
        strs = hdrs[symtab[6]]
        for off in range(0, symtab[5], 24):
            st_name, _info, _other, shndx, _value, _size = struct.unpack_from("<IBBHQQ", data, symtab[4] + off)
            if shndx == 0 and st_name:
                undefined.add(name(st_name, strs))
    return undefined, crcs


def kernel_exports(path):
    exports = {}
    for line in open(path, encoding="utf-8"):
        f = line.rstrip("\n").split("\t")
        if len(f) >= 2:
            exports[f[1]] = int(f[0], 16)
    return exports


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    ko, symvers = sys.argv[1], sys.argv[2]
    undefined, crcs = module_imports(ko)
    exports = kernel_exports(symvers)
    missing = sorted(s for s in undefined if s not in exports)
    bad = sorted(s for s, c in crcs.items() if s in exports and exports[s] != c)
    for s in missing:
        print(f"::error::{ko}: imports {s}, which the kernel does not export")
    for s in bad:
        print(f"::error::{ko}: CRC of {s} is {crcs[s]:#010x}, kernel has {exports[s]:#010x}")
    print(f"{ko}: {len(undefined)} imported symbols, {len(crcs)} with CRCs; "
          f"missing {len(missing)}, CRC mismatches {len(bad)}")
    sys.exit(1 if missing or bad else 0)


if __name__ == "__main__":
    main()
