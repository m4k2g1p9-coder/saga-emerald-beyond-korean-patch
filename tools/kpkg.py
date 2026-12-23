"""Build a game-data-free Korean patch package: B4K1 deltas + manifest in data.zip.

usage: kpkg.py --orig ORIG_ROOT --patched PATCHED_ROOT --out OUT_DIR --name NAME --title TITLE
               --detect REL_PATH [--files LIST.txt] [--base-map OLD=NEW ...]
Every patched file is stored as a delta against its original (or, for new files, against
an optional base file found by --base-map prefix replacement). Nothing from the original
game is copied into the package.
"""
import argparse, hashlib, json, struct, zipfile, sys, time
from pathlib import Path
from concurrent.futures import ProcessPoolExecutor

B = 64

def sha(b): return hashlib.sha256(b).hexdigest()

def delta(src, tgt):
    idx = {}
    for off in range(0, len(src) - B + 1, B):
        idx.setdefault(src[off:off+B], off)
    out = bytearray(b"B4K1" + struct.pack("<I", len(tgt)))
    def lit(a, b):
        if b > a: out.extend(b"L" + struct.pack("<I", b - a) + tgt[a:b])
    pend = cur = 0
    n = len(tgt); get = idx.get
    while cur + B <= n:
        off = get(tgt[cur:cur+B])
        if off is None:
            cur += 1; continue
        # extend backwards into pending literal
        s, t = off, cur
        while s > 0 and t > pend and src[s-1] == tgt[t-1]: s -= 1; t -= 1
        length = cur - t + B; limit = min(len(src) - s, n - t)
        step = 4096
        while length + step <= limit and src[s+length:s+length+step] == tgt[t+length:t+length+step]: length += step
        while length < limit and src[s+length] == tgt[t+length]: length += 1
        lit(pend, t)
        out.extend(b"C" + struct.pack("<II", s, length))
        pend = cur = t + length
    lit(pend, n)
    return bytes(out)

def apply(src, d):
    assert d[:4] == b"B4K1"
    size, = struct.unpack_from("<I", d, 4); p = 8; r = bytearray()
    while p < len(d):
        c = d[p:p+1]; p += 1
        if c == b"C":
            s, l = struct.unpack_from("<II", d, p); p += 8; r += src[s:s+l]
        elif c == b"L":
            l, = struct.unpack_from("<I", d, p); p += 4; r += d[p:p+l]; p += l
        else: raise ValueError("bad op")
    assert len(r) == size
    return bytes(r)


def lz4_block(data, size):
    try:
        import lz4.block
        return lz4.block.decompress(data, uncompressed_size=size)
    except ImportError: pass
    out = bytearray(); p = 0; n = len(data)
    while p < n:
        tok = data[p]; p += 1
        l = tok >> 4
        if l == 15:
            while True:
                b = data[p]; p += 1; l += b
                if b != 255: break
        out += data[p:p+l]; p += l
        if p >= n: break
        dist = data[p] | (data[p+1] << 8); p += 2
        m = tok & 15
        if m == 15:
            while True:
                b = data[p]; p += 1; m += b
                if b != 255: break
        m += 4
        start = len(out) - dist
        if dist <= 0 or start < 0: raise ValueError("bad lz4")
        if dist >= m: out += out[start:start+m]
        else:
            for k in range(m): out.append(out[start+k])
    if len(out) != size: raise ValueError("lz4 size")
    return bytes(out)

def unity_decompress(data, size, codec):
    if codec == 0: return bytes(data)
    if codec in (2, 3): return lz4_block(data, size)
    raise ValueError("unsupported UnityFS codec %d" % codec)

def unityfs_raw(data):
    """Concatenated decompressed data blocks of a compressed UnityFS bundle (None if not applicable)."""
    if not data.startswith(b"UnityFS\0"): return None
    p = 8
    ver, = struct.unpack_from(">I", data, p); p += 4
    p = data.index(b"\0", p) + 1; p = data.index(b"\0", p) + 1
    size, csz, usz, flags = struct.unpack_from(">QIII", data, p); p += 20
    if ver >= 7: p += (-p) % 16
    if flags & 0x80: info = data[-csz:]
    else: info = data[p:p+csz]; p += csz
    if flags & 0x200: p += (-p) % 16
    table = unity_decompress(info, usz, flags & 63)
    count, = struct.unpack_from(">I", table, 16); t = 20
    blocks = [struct.unpack_from(">IIH", table, t + 10*i) for i in range(count)]
    if all((f & 63) == 0 for _, _, f in blocks): return None
    out = bytearray()
    for u, c, f in blocks:
        out += unity_decompress(data[p:p+c], u, f & 63); p += c
    return bytes(out)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--orig", type=Path, required=True)
    ap.add_argument("--patched", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--title", required=True)
    ap.add_argument("--detect", required=True, help="relative path that must exist in the game folder")
    ap.add_argument("--steam-dir", default="", help="folder name under steamapps/common")
    ap.add_argument("--process", default="", help="game process name to refuse while running")
    ap.add_argument("--files", type=Path)
    ap.add_argument("--base-map", action="append", default=[])
    ap.add_argument("--current", type=Path, help="current game folder; files equal to patched are fine")
    ap.add_argument("--blocks", type=Path, help="JSON {rel: [[offset, csize, usize, codec], ...]}: compressed blocks of the original to append, decompressed, to the delta base")
    a = ap.parse_args()
    extra = json.loads(a.blocks.read_text("utf-8")) if a.blocks else {}
    if a.files:
        rels = [l.strip().replace("\\", "/") for l in a.files.read_text("utf-8-sig").splitlines() if l.strip()]
    else:
        rels = sorted(p.relative_to(a.patched).as_posix() for p in a.patched.rglob("*") if p.is_file())
    a.out.mkdir(parents=True, exist_ok=True)
    rows = []; total = 0
    with zipfile.ZipFile(a.out / "data.zip", "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for i, rel in enumerate(rels):
            t0 = time.time()
            new = (a.patched / rel).read_bytes()
            o = a.orig / rel
            base_rel = None; base_sha = None
            transform = None; raw_sha = None; blocks = None
            if o.is_file():
                src = o.read_bytes(); base_rel = rel; kind = "replace"
                base_sha = sha(src)
                raw = unityfs_raw(src) if rel.endswith(".bundle") else None
                if raw is not None:
                    src = raw; transform = "unityfs_raw"; raw_sha = sha(raw)
                elif rel in extra:
                    t = extra[rel]; transform = "append_blocks"; blocks = f"b/{i:05d}.bin"
                    z.writestr(blocks, struct.pack("<I", len(t)) + b"".join(struct.pack("<4I", *x) for x in t))
                    with ProcessPoolExecutor(8) as ex:
                        src = b"".join([src] + list(ex.map(unity_decompress, [src[x[0]:x[0]+x[1]] for x in t], [x[2] for x in t], [x[3] for x in t], chunksize=8)))
            else:
                kind = "add"; src = b""
                for m in a.base_map:
                    old, newp = m.split("=", 1)
                    if rel.startswith(old):
                        cand = newp + rel[len(old):]
                        base_path = (a.current or a.orig) / cand
                        if base_path.is_file():
                            src = base_path.read_bytes(); base_rel = cand; base_sha = sha(src)
                        break
            d = delta(src, new)
            assert apply(src, d) == new
            entry = f"d/{i:05d}.bin"
            z.writestr(entry, d)
            rows.append({**({"blocks": blocks} if blocks else {}), "file": rel, "kind": kind, "base": base_rel, "base_sha256": base_sha if base_rel else None, "transform": transform, "base_raw_sha256": raw_sha,
                         "patched_sha256": sha(new), "patched_size": len(new), "delta": entry})
            total += len(d)
            print(f"[{i+1}/{len(rels)}] {kind} {rel} {len(new)} -> delta {len(d)} ({time.time()-t0:.1f}s)", flush=True)
        manifest = {"name": a.name, "title": a.title, "detect": a.detect, "steam_dir": a.steam_dir,
                    "process": a.process, "format": "B4K1", "files": rows}
        z.writestr("manifest.json", json.dumps(manifest, ensure_ascii=False, indent=1))
    print("files", len(rows), "delta bytes", total, "data.zip", (a.out / "data.zip").stat().st_size)

if __name__ == "__main__":
    main()
