#!/usr/bin/env python3
"""Prints the architectures in a Mach-O file, one per line: i386, ppc, x86_64,
arm, arm64, ppc64. Thin or fat, either byte order. lipo -archs does this for
the formats it knows, but it can't read a thin PowerPC binary any more. A
PowerPC PEF container (a CFM program) counts as ppc.

usage: macho-archs.py FILE   (prints nothing for a file that isn't Mach-O)
"""
import struct
import sys

NAMES = {7: "i386", 18: "ppc", 0x01000007: "x86_64", 12: "arm", 0x0100000C: "arm64", 0x01000012: "ppc64"}


def cfrg_ppc(path):
    """Whether the file's resource fork has a 'cfrg' 0 with a PowerPC member: a CFM program whose PEF the 'cfrg' places
    after something else in its data fork (a Director projector's fragments follow its own header: Sveerz)."""
    try:
        with open(path + "/..namedfork/rsrc", "rb") as f:
            fork = f.read()
    except OSError:
        return False
    if len(fork) < 16:
        return False
    data_at, map_at = struct.unpack(">II", fork[:8])
    try:
        type_list = map_at + struct.unpack(">H", fork[map_at + 24:map_at + 26])[0]
        types = struct.unpack(">H", fork[type_list:type_list + 2])[0] + 1
        for t in range(min(types, 1000)):
            entry = type_list + 2 + t * 8
            if fork[entry:entry + 4] != b"cfrg":
                continue
            refs = type_list + struct.unpack(">H", fork[entry + 6:entry + 8])[0]
            data = data_at + (struct.unpack(">I", fork[refs + 4:refs + 8])[0] & 0xFFFFFF) + 4
            count = struct.unpack(">I", fork[data + 28:data + 32])[0]
            member = data + 32
            for _ in range(min(count, 64)):
                if fork[member:member + 4] == b"pwpc":
                    return True
                size = struct.unpack(">H", fork[member + 40:member + 42])[0]
                if not size:
                    break
                member += size
    except struct.error:
        return False
    return False


def archs(path):
    with open(path, "rb") as f:
        head = f.read(12)
        if len(head) < 8:
            return []
        if head == b"Joy!peffpwpc":  # a PowerPC PEF container (a CFM program), which Bridge32's PowerPC guest loads
            return ["ppc"]
        if head[:4] not in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf",
                            b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe") and cfrg_ppc(path):
            return ["ppc"]
        head = head[:8]
        f.seek(8)  # the fat table follows the first eight bytes
        magic, = struct.unpack(">I", head[:4])
        if magic in (0xCAFEBABE, 0xCAFEBABF):  # fat (BE); a 32- or 64-bit table
            count, = struct.unpack(">I", head[4:8])
            if count > 32:  # Java class files share the 0xCAFEBABE magic
                return []
            entry = 32 if magic == 0xCAFEBABF else 20
            found = []
            for i in range(count):
                row = f.read(entry)
                if len(row) < 4:
                    break
                found.append(NAMES.get(struct.unpack(">I", row[:4])[0]))
            return [n for n in found if n]
        if magic in (0xFEEDFACE, 0xFEEDFACF):  # thin, big-endian
            cpu, = struct.unpack(">I", head[4:8])
        elif struct.unpack("<I", head[:4])[0] in (0xFEEDFACE, 0xFEEDFACF):  # thin, little-endian
            cpu, = struct.unpack("<I", head[4:8])
        else:
            return []
        return [NAMES[cpu]] if cpu in NAMES else []


if __name__ == "__main__":
    print("\n".join(archs(sys.argv[1])))
