#!/usr/bin/env python3
# A stub shared library's source from a bionic .map.txt, for one API level on
# arm64: <out>.S with every public symbol, <out>.ver, the linker's version
# script. Used by toolchain.sh. The rules are AOSP's
# build/soong/cc/ndkstubgen (symbolfile): a tag naming architectures limits a
# symbol to them, introduced= is the first API level that has it, and
# *_PRIVATE and *_PLATFORM versions are not for apps.
#   stubs.py <map.txt> <api> <out>
import re
import sys

ARCHES = {"arm", "arm64", "x86", "x86_64", "riscv64", "mips", "mips64"}


def wanted(tags, api):
    names = {t for t in tags if t in ARCHES}
    if names and "arm64" not in names:
        return False
    if {"platform-only", "apex", "llndk", "systemapi", "future"} & set(tags):
        return False
    since = None
    for t in tags:
        if t.startswith("introduced="):
            since = since or t.split("=")[1]
    for t in tags:
        if t.startswith("introduced-arm64="):
            since = t.split("=")[1]
    if since is None:
        return True
    return since.isdigit() and int(since) <= api


def main():
    path, api, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    versions = []  # (name, parent, [symbols])
    asm = []
    ver = None
    for line in open(path):
        code, _, note = line.partition("#")
        code, tags = code.strip(), note.split()
        m = re.match(r"(\w+)\s*\{", code)
        if m:
            name = m[1]
            public = not re.search(r"_(PRIVATE|PLATFORM|DEPRECATED)$", name)
            ver = [name, "", [], public and wanted(tags, api), True]
            continue
        m = re.match(r"\}\s*(\w*)\s*;", code)
        if m:
            if ver is None:  # the end of an extern "C++" block
                continue
            ver[1] = m[1]
            if ver[3]:
                versions.append(ver)
            ver = None
            continue
        if ver is None or not code:
            continue
        if code in ("global:", "local:"):
            ver[4] = code == "global:"
            continue
        m = re.match(r"([\w.]+);", code)
        if not m or not ver[4] or not ver[3] or not wanted(tags, api):
            continue
        ver[2].append(m[1])
        if "var" in tags:
            asm.append(f".data\n.globl {m[1]}\n.type {m[1]},%object\n.size {m[1]},8\n{m[1]}: .xword 0")
        else:
            asm.append(f".text\n.globl {m[1]}\n.type {m[1]},%function\n{m[1]}: ret")
    open(out + ".S", "w").write("\n".join(asm) + "\n")
    names = {v[0] for v in versions}
    with open(out + ".ver", "w") as f:
        for i, (name, parent, symbols, _, _) in enumerate(versions):
            f.write(name + " {\n")
            if symbols:
                f.write("  global:\n" + "".join(f"    {s};\n" for s in symbols))
            if i == 0:
                f.write("  local: *;\n")
            f.write("}" + (" " + parent if parent in names else "") + ";\n")


main()
