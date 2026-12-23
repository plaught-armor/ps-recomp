"""Writes small PS1 disc images: an ISO9660 volume over Mode 2 sectors.

build(path, files) writes <path>.bin and <path>.cue; files maps names in the
root ("MAIN.EXE") or one directory down ("DATA/A.TIM") to bytes. A value may
also be Raw(sectors): 2336-byte bodies (subheader, data, EDC room) for XA
audio and other Form 2 sectors. audio is a list of tracks, each 44100 Hz
stereo 16-bit little-endian PCM.
"""
import struct

SECTOR, DATA, PREGAP = 2352, 2048, 150


class Raw:
    """A file given as whole 2336-byte sector bodies, subheader first."""

    def __init__(self, sectors):
        self.sectors = sectors


def _edc_table():
    t = []
    for i in range(256):
        e = i
        for _ in range(8):
            e = (e >> 1) ^ (0xD8018001 if e & 1 else 0)
        t.append(e)
    return t


EDC = _edc_table()


def edc(data):
    e = 0
    for b in data:
        e = (e >> 8) ^ EDC[(e ^ b) & 255]
    return e


def bcd(v):
    return v // 10 << 4 | v % 10


def msf(lba):
    a = lba + PREGAP
    return bytes((bcd(a // 4500), bcd(a // 75 % 60), bcd(a % 75)))


def sector(lba, body):
    """The raw sector at lba holding a 2336-byte body, its EDC filled in.
    The ECC is left 0: no emulator checks it."""
    form2 = body[2] & 0x20
    n = 8 + (2324 if form2 else DATA)
    body = body[:n] + struct.pack("<I", edc(body[:n])) + bytes(2336 - n - 4)
    return b"\0" + b"\xff" * 10 + b"\0" + msf(lba) + b"\2" + body


def form1(data, submode=0x08):
    return bytes((0, 0, submode, 0)) * 2 + data.ljust(DATA, b"\0") + bytes(280)


def both(v, size):
    f = "H" if size == 2 else "I"
    return struct.pack("<" + f, v) + struct.pack(">" + f, v)


def record(name, lba, size, is_dir):
    n = name if isinstance(name, bytes) else name.encode()
    pad = b"\0" if len(n) % 2 == 0 else b""
    xa = bytes((0, 0, 0, 0)) + struct.pack(">H", 0x8D55 if is_dir else 0x0D55) + b"XA" + bytes(6)
    body = both(lba, 4) + both(size, 4) + bytes((99, 1, 1, 0, 0, 0, 0)) + bytes((2 if is_dir else 0, 0, 0))
    body += both(1, 2) + bytes((len(n),)) + n + pad + xa
    return bytes((len(body) + 2, 0)) + body


def directory(own, parent, entries):
    out = record(b"\0", *own, True) + record(b"\1", *parent, True)
    for e in entries:
        r = record(*e)
        if len(out) % DATA + len(r) > DATA:
            out += bytes(-len(out) % DATA)
        out += r
    return out.ljust(DATA, b"\0")


def layout(files, volume="PS1SUITE"):
    """The volume's sector bodies and where each file starts."""
    dirs = sorted({n.split("/")[0] for n in files if "/" in n})
    lba = 22
    root = lba
    dir_lba = {d: lba + 1 + i for i, d in enumerate(dirs)}
    lba += 1 + len(dirs)
    at, bodies = {}, []
    for name, data in files.items():
        at[name] = lba + len(bodies)
        if isinstance(data, Raw):
            bodies += [s.ljust(2336, b"\0") for s in data.sectors]
        else:
            chunks = [data[i:i + DATA] for i in range(0, len(data), DATA)] or [b""]
            bodies += [form1(c, 0x08 if c is not chunks[-1] else 0x89) for c in chunks]

    def size(name):
        d = files[name]
        return len(d.sectors) * DATA if isinstance(d, Raw) else len(d)

    def listing(prefix):
        return [(n[len(prefix):] + ";1", at[n], size(n), False)
                for n in sorted(files) if n.startswith(prefix) and "/" not in n[len(prefix):]]

    total = lba + len(bodies)
    top = [(d, dir_lba[d], DATA, True) for d in dirs] + listing("")
    head = [bytes(DATA)] * 16
    pvd = b"\1CD001\1\0" + b"PLAYSTATION".ljust(32) + volume.encode().ljust(32) + bytes(8) + both(total, 4)
    pvd += bytes(32) + both(1, 2) * 2 + both(DATA, 2) + both(10 + sum(8 + len(d) + len(d) % 2 for d in dirs), 4)
    pvd += struct.pack("<II", 18, 0) + struct.pack(">II", 20, 0) + record(b"\0", root, DATA, True)[:34]
    pvd = pvd.ljust(881, b" ") + b"\1\0"
    pvd = bytearray(pvd.ljust(DATA, b"\0"))
    pvd[156] = 34
    pvd[1024:1032] = b"CD-XA001"
    head += [bytes(pvd), b"\xffCD001\1".ljust(DATA, b"\0")]
    for order in "<>":
        t = b"\1\0" + struct.pack(order + "IH", root, 1) + b"\0\0"
        for d in dirs:
            t += bytes((len(d), 0)) + struct.pack(order + "IH", dir_lba[d], 1) + d.encode() + b"\0" * (len(d) % 2)
        head += [t.ljust(DATA, b"\0")] * 2
    head.append(directory((root, DATA), (root, DATA), sorted(top)))
    for d in dirs:
        head.append(directory((dir_lba[d], DATA), (root, DATA), listing(d + "/")))
    return [form1(h) for h in head] + bodies


def build(path, files, audio=(), pad=PREGAP, name="PS1SUITE"):
    bodies = layout(files, name) + [form1(b"")] * pad
    with open(path + ".bin", "wb") as f:
        for lba, b in enumerate(bodies):
            f.write(sector(lba, b))
        lba, cue = len(bodies), ['FILE "%s.bin" BINARY' % path.split("/")[-1], "  TRACK 01 MODE2/2352", "    INDEX 01 00:00:00"]
        for i, pcm in enumerate(audio):
            t = lambda n: "%02d:%02d:%02d" % (n // 4500, n // 75 % 60, n % 75)
            cue += ["  TRACK %02d AUDIO" % (i + 2), "    INDEX 00 " + t(lba), "    INDEX 01 " + t(lba + PREGAP)]
            f.write(bytes(PREGAP * SECTOR))
            pcm += bytes(-len(pcm) % SECTOR)
            f.write(pcm)
            lba += PREGAP + len(pcm) // SECTOR
    with open(path + ".cue", "w") as f:
        f.write("\n".join(cue) + "\n")
    return path + ".cue"


def game(path, exe, files=None, stack="801FFF00", **kw):
    """A bootable disc: SYSTEM.CNF and the PS-X EXE, then files."""
    cnf = "BOOT = cdrom:\\MAIN.EXE;1\r\nTCB = 4\r\nEVENT = 10\r\nSTACK = %s\r\n" % stack
    return build(path, {"SYSTEM.CNF": cnf.encode(), "MAIN.EXE": exe, **(files or {})}, **kw)
