#!/usr/bin/env python3
"""seed_datadir.py: copy a cleanly stopped Bitcoin Core data directory and prove the copy

  manifest SRC OUT          hash every file under SRC's chainstate, blocks and chosen indexes
  copy     SRC DST OUT      copy the same set into DST, hashing the bytes as they are read (resumable)
  compare  A B [C ...]      the manifests must list the same paths, sizes and SHA-256 values
  seal     DST A B [C ...]  compare, and only if every manifest is identical write DST/SEEDED

Options (before the command's arguments):
  --indexes LIST   comma-separated folders under indexes/ to carry (default: txindex if SRC has it;
                   "none" for no index). Folders that are not named stay behind.
  --reserve-gb N   free space that must remain on the destination after the copy (default 100)

The usual order, with the source node STOPPED:
  manifest SRC src.manifest          what the source holds
  copy     SRC DST copy.manifest     the bytes as they were read during the copy
  manifest DST dst.manifest          the verification read of what landed on the destination
  seal     DST src.manifest copy.manifest dst.manifest

Dot files (.lock, macOS ._ files) are skipped and listed. Every read and write bypasses the file
cache (F_NOCACHE), so a pass over a terabyte does not push other programs' data out of memory.
Standard library only. macOS.
"""
import fcntl
import hashlib
import json
import os
import stat
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor

BASE_SUBDIRS = ("chainstate", "blocks")
CHUNK = 8 << 20
WORKERS = 4
MARKER = "SEEDED"

_lock = threading.Lock()
_done = 0


def _add(n):
    global _done
    with _lock:
        _done += n


def subdirs_of(root, indexes):
    """the folders to carry: chainstate, blocks, and the chosen indexes"""
    if indexes is None:
        chosen = ["txindex"] if os.path.isdir(os.path.join(root, "indexes", "txindex")) else []
    else:
        chosen = [x for x in indexes if x]
    for name in chosen:
        if name.startswith(("/", ".")) or ".." in name.split("/"):
            sys.exit(f"STOP: --indexes takes folder names under indexes/, not {name!r}")
    return BASE_SUBDIRS + tuple("indexes/" + name for name in chosen)


def listing(root, subdirs):
    """[(relpath, size, mtime_ns)] for the regular files to carry, in copy order."""
    files, skipped = [], []
    for sub in subdirs:
        base = os.path.join(root, sub)
        if not os.path.isdir(base):
            sys.exit(f"STOP: {base} is missing")
        for dirpath, dirnames, filenames in os.walk(base):
            for d in list(dirnames):
                if d.startswith("."):
                    skipped.append(os.path.relpath(os.path.join(dirpath, d), root) + "/")
                    dirnames.remove(d)
            dirnames.sort()
            for name in sorted(filenames):
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, root)
                if name.startswith("."):
                    skipped.append(rel)
                    continue
                st = os.lstat(full)
                if not stat.S_ISREG(st.st_mode):
                    sys.exit(f"STOP: {full} is not a regular file")
                files.append((rel, st.st_size, st.st_mtime_ns))
    return files, skipped


def _open_nocache(path, flags, mode=0o644):
    fd = os.open(path, flags, mode)
    fcntl.fcntl(fd, fcntl.F_NOCACHE, 1)
    return fd


def hash_one(root, rel, size):
    h = hashlib.sha256()
    n = 0
    fd = _open_nocache(os.path.join(root, rel), os.O_RDONLY)
    try:
        while True:
            buf = os.read(fd, CHUNK)
            if not buf:
                break
            h.update(buf)
            n += len(buf)
            _add(len(buf))
    finally:
        os.close(fd)
    if n != size:
        raise RuntimeError(f"{rel}: read {n} bytes, expected {size}")
    return rel, n, h.hexdigest()


def copy_one(src, dst, rel, size, mtime_ns):
    final = os.path.join(dst, rel)
    part = final + ".seedpart"
    h = hashlib.sha256()
    n = 0
    fin = _open_nocache(os.path.join(src, rel), os.O_RDONLY)
    try:
        fout = _open_nocache(part, os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
        try:
            while True:
                buf = os.read(fin, CHUNK)
                if not buf:
                    break
                h.update(buf)
                view = memoryview(buf)
                while view:
                    view = view[os.write(fout, view):]
                n += len(buf)
                _add(len(buf))
            os.fsync(fout)
        finally:
            os.close(fout)
    finally:
        os.close(fin)
    if n != size:
        raise RuntimeError(f"{rel}: copied {n} bytes, expected {size}")
    os.utime(part, ns=(mtime_ns, mtime_ns))
    os.rename(part, final)
    return rel, n, h.hexdigest()


def _run(jobs, total, label, on_result):
    """jobs: list of zero-argument callables returning (rel, size, sha256)."""
    start = time.time()
    stop = threading.Event()

    def report():
        while not stop.wait(60):
            with _lock:
                done = _done
            el = time.time() - start
            rate = done / el if el else 0
            eta = (total - done) / rate / 60 if rate else 0
            print(f"{time.strftime('%H:%M:%S')} {label}: {done / 1e9:,.1f} of {total / 1e9:,.1f} GB "
                  f"({100 * done / total if total else 100:.1f}%), {rate / 1e6:,.0f} MB/s, about {eta:,.0f} min left",
                  flush=True)

    t = threading.Thread(target=report, daemon=True)
    t.start()
    try:
        with ThreadPoolExecutor(WORKERS) as pool:
            for res in pool.map(lambda j: j(), jobs):
                on_result(res)
    finally:
        stop.set()
    el = time.time() - start
    print(f"{time.strftime('%H:%M:%S')} {label}: finished {len(jobs):,} files, {total / 1e9:,.1f} GB in {el / 60:.1f} min",
          flush=True)


def write_manifest(out, rows):
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        for rel in sorted(rows):
            size, digest = rows[rel]
            f.write(f"{digest}  {size}  {rel}\n")
    os.replace(tmp, out)


def read_manifest(path):
    rows = {}
    with open(path) as f:
        for line in f:
            digest, size, rel = line.rstrip("\n").split("  ", 2)
            rows[rel] = (int(size), digest)
    return rows


def cmd_manifest(root, out, indexes):
    files, skipped = listing(root, subdirs_of(root, indexes))
    total = sum(s for _, s, _ in files)
    print(f"{len(files):,} files, {total:,} bytes under {root}; skipped {len(skipped)}: {skipped}", flush=True)
    rows = {}
    jobs = [lambda r=rel, s=size: hash_one(root, r, s) for rel, size, _ in files]
    _run(jobs, total, "hash", lambda res: rows.__setitem__(res[0], (res[1], res[2])))
    write_manifest(out, rows)
    print(f"manifest: {out} ({len(rows):,} files, {total:,} bytes)")


def cmd_copy(src, dst, out, indexes, reserve_gb):
    if not os.path.isdir(dst):
        sys.exit(f"STOP: {dst} does not exist (the prepare step creates it)")
    if os.path.exists(os.path.join(dst, MARKER)):
        sys.exit(f"STOP: {dst} is already marked {MARKER}; not touching it")
    files, skipped = listing(src, subdirs_of(src, indexes))
    total = sum(s for _, s, _ in files)
    print(f"{len(files):,} files, {total:,} bytes to copy; skipped {len(skipped)}: {skipped}", flush=True)

    journal = out + ".journal"          # one JSON line per finished file, so a re-run resumes
    done = {}
    if os.path.exists(journal):
        with open(journal) as f:
            for line in f:
                try:
                    rel, size, digest, mtime_ns = json.loads(line)
                except ValueError:
                    continue            # a torn last line from an interrupted run
                done[rel] = (size, digest, mtime_ns)
    rows, jobs, todo = {}, [], 0
    for rel, size, mtime_ns in files:
        os.makedirs(os.path.dirname(os.path.join(dst, rel)), exist_ok=True)
        prev = done.get(rel)
        try:
            dst_size = os.stat(os.path.join(dst, rel)).st_size
        except FileNotFoundError:
            dst_size = None
        if prev and prev[0] == size == dst_size and prev[2] == mtime_ns:
            rows[rel] = (size, prev[1])
            continue
        todo += size
        jobs.append(lambda r=rel, s=size, m=mtime_ns: copy_one(src, dst, r, s, m) + (m,))
    vfs = os.statvfs(dst)
    if vfs.f_bavail * vfs.f_frsize < todo + reserve_gb * 10**9:
        sys.exit(f"STOP: not enough free space on the destination ({todo:,} bytes to write, {reserve_gb} GB to keep free)")
    if rows:
        print(f"resuming: {len(rows):,} files already copied", flush=True)
    jf = open(journal, "a")

    def on_result(res):
        rel, size, digest, mtime_ns = res
        rows[rel] = (size, digest)
        jf.write(json.dumps([rel, size, digest, mtime_ns]) + "\n")
        jf.flush()

    try:
        _run(jobs, todo, "copy", on_result)
    finally:
        jf.close()
    write_manifest(out, rows)
    print(f"manifest of the bytes read during the copy: {out} ({len(rows):,} files)")


def compare(paths):
    """(differences, files, bytes): every manifest against the first"""
    base = read_manifest(paths[0])
    bad = 0
    for other in paths[1:]:
        rows = read_manifest(other)
        for rel in sorted(set(base) | set(rows)):
            if base.get(rel) != rows.get(rel):
                bad += 1
                if bad <= 40:
                    print(f"DIFFERENT {rel}: {paths[0]}={base.get(rel)} {other}={rows.get(rel)}")
    return bad, len(base), sum(s for s, _ in base.values())


def cmd_compare(paths):
    bad, n, total = compare(paths)
    if bad:
        print(f"FAILED: {bad} differences")
        sys.exit(1)
    print(f"IDENTICAL: {len(paths)} manifests, {n:,} files, {total:,} bytes each")


def cmd_seal(dst, paths):
    marker = os.path.join(dst, MARKER)
    if os.path.exists(marker):
        sys.exit(f"STOP: {dst} is already marked {MARKER}")
    if len(paths) < 2:
        sys.exit("STOP: seal needs at least two manifests (the source's and the destination's)")
    bad, n, total = compare(paths)
    if bad or not n:
        print(f"FAILED: {bad} differences, {n} files; {MARKER} was NOT written")
        sys.exit(1)
    # the manifests must describe DST as it is now: same paths and sizes on disk, nothing left half copied
    rows = read_manifest(paths[0])
    for rel, (size, _digest) in rows.items():
        try:
            have = os.stat(os.path.join(dst, rel)).st_size
        except FileNotFoundError:
            sys.exit(f"STOP: {rel} is in the manifests but not in {dst}; {MARKER} was NOT written")
        if have != size:
            sys.exit(f"STOP: {rel} is {have} bytes in {dst}, {size} in the manifests; {MARKER} was NOT written")
    for dirpath, _dirnames, filenames in os.walk(dst):
        for name in filenames:
            if name.endswith(".seedpart"):
                sys.exit(f"STOP: a half-copied file is left: {os.path.join(dirpath, name)}; {MARKER} was NOT written")
    digests = {p: hashlib.sha256(open(p, "rb").read()).hexdigest() for p in paths}
    tmp = marker + ".tmp"
    with open(tmp, "w") as f:
        f.write(f"seeded {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}: {len(paths)} identical manifests, "
                f"{n} files, {total} bytes\n")
        for p in paths:
            f.write(f"{digests[p]}  {os.path.basename(p)}\n")
    os.replace(tmp, marker)
    print(f"IDENTICAL: {len(paths)} manifests, {n:,} files, {total:,} bytes each; wrote {marker}")


def main(argv):
    args = list(argv[1:])
    indexes, reserve_gb = None, 100
    while args and args[0].startswith("--"):
        opt = args.pop(0)
        if opt == "--indexes" and args:
            v = args.pop(0)
            indexes = [] if v == "none" else v.split(",")
        elif opt == "--reserve-gb" and args:
            reserve_gb = float(args.pop(0))
        else:
            sys.exit(__doc__)
    if len(args) == 3 and args[0] == "manifest":
        cmd_manifest(args[1].rstrip("/"), args[2], indexes)
    elif len(args) == 4 and args[0] == "copy":
        cmd_copy(args[1].rstrip("/"), args[2].rstrip("/"), args[3], indexes, reserve_gb)
    elif len(args) >= 3 and args[0] == "compare":
        cmd_compare(args[1:])
    elif len(args) >= 3 and args[0] == "seal":
        cmd_seal(args[1].rstrip("/"), args[2:])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
