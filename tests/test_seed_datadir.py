#!/usr/bin/env python3
"""tests/test_seed_datadir.py: seed_datadir.py on a made-up data directory in a temporary folder

A full copy, a copy killed part way and resumed, a destination file that is silently corrupted
(same size, one byte changed) and must be caught by the verification read, a truncated file that a
resume must copy again, and the SEEDED seal that is written only over identical manifests.
"""
import os
import signal
import subprocess
import sys
import tempfile
import time

KIT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SEED = os.path.join(KIT, "seed_datadir.py")
N_BLOCK_FILES, BLOCK_FILE_BYTES = 300, 2 << 20
checks = 0


def check(cond, what):
    global checks
    if not cond:
        sys.exit(f"FAIL  {what}")
    checks += 1
    print(f"ok    {what}")


def seed(*args, expect=0):
    r = subprocess.run([sys.executable, SEED, *args], capture_output=True, text=True)
    if expect is not None and r.returncode != expect:
        sys.exit(f"FAIL  seed_datadir.py {' '.join(args)}: exit {r.returncode}, expected {expect}\n{r.stdout}{r.stderr}")
    return r


def put(root, rel, data):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def make_source(src):
    put(src, "chainstate/CURRENT", b"MANIFEST-000001\n")
    put(src, "chainstate/000005.ldb", os.urandom(3 << 20))
    put(src, "chainstate/.lock", b"")                                  # a dot file: skipped
    put(src, "blocks/xor.dat", os.urandom(8))
    put(src, "blocks/index/CURRENT", b"MANIFEST-000002\n")
    put(src, "blocks/index/000010.ldb", os.urandom(1 << 20))
    for i in range(N_BLOCK_FILES):
        put(src, f"blocks/blk{i:05d}.dat", os.urandom(BLOCK_FILE_BYTES))
    put(src, "blocks/empty.dat", b"")                                  # a zero-length file
    put(src, "indexes/txindex/CURRENT", b"MANIFEST-000003\n")
    put(src, "indexes/txindex/000020.ldb", os.urandom(2 << 20))
    put(src, "indexes/blockfilter/basic/fltr00000.dat", os.urandom(1 << 20))   # not named: stays behind
    put(src, "debug.log", b"not part of the copy\n")


def journal_lines(path):
    try:
        with open(path) as f:
            return sum(1 for _ in f)
    except FileNotFoundError:
        return 0


def main():
    top = tempfile.mkdtemp(prefix="seed-test.", dir=os.environ.get("NODE_KIT_TMP", "/private/tmp"))
    src, dst = os.path.join(top, "src"), os.path.join(top, "dst")
    m = lambda name: os.path.join(top, name)  # noqa: E731
    make_source(src)
    n_files = N_BLOCK_FILES + 8        # everything carried: chainstate 2, blocks 3 + N + 1, txindex 2
    os.makedirs(dst)

    seed("manifest", src, m("src.manifest"))
    rows = open(m("src.manifest")).read().splitlines()
    check(len(rows) == n_files, f"the source manifest lists the {n_files} files to carry")
    check(not any("blockfilter" in r or ".lock" in r or "debug.log" in r for r in rows),
          "the unnamed index, the dot file and files outside the three folders are not listed")

    # a copy killed part way
    p = subprocess.Popen([sys.executable, SEED, "--reserve-gb", "1", "copy", src, dst, m("copy.manifest")],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    deadline = time.time() + 60
    while journal_lines(m("copy.manifest.journal")) < 30 and p.poll() is None and time.time() < deadline:
        time.sleep(0.002)
    if p.poll() is None:
        p.send_signal(signal.SIGKILL)
    p.wait()
    done_before = journal_lines(m("copy.manifest.journal"))
    check(p.returncode == -signal.SIGKILL and 30 <= done_before < n_files,
          f"the first copy was killed part way ({done_before} of {n_files} files in its journal)")
    check(not os.path.exists(m("copy.manifest")), "a killed copy leaves no manifest")
    r = seed("seal", dst, m("src.manifest"), m("src.manifest"), expect=None)
    check(r.returncode != 0 and not os.path.exists(os.path.join(dst, "SEEDED")),
          "a half-copied destination cannot be sealed")

    # truncate one file the journal calls finished: the resume must copy it again
    cut = "blocks/blk00003.dat"
    with open(os.path.join(dst, cut), "r+b") as f:
        f.truncate(1000)

    r = seed("--reserve-gb", "1", "copy", src, dst, m("copy.manifest"))
    resumed = [ln for ln in r.stdout.splitlines() if ln.startswith("resuming:")]
    check(len(resumed) == 1, f"the second run resumes ({resumed[0] if resumed else r.stdout})")
    kept = int(resumed[0].split()[1].replace(",", ""))
    check(0 < kept < done_before, f"it kept {kept} finished files and copied the truncated one again")
    check(os.path.getsize(os.path.join(dst, cut)) == BLOCK_FILE_BYTES, "the truncated file is whole again")
    check(not os.path.exists(os.path.join(dst, "indexes", "blockfilter")), "the unnamed index was left behind")

    seed("manifest", dst, m("dst.manifest"))
    r = seed("compare", m("src.manifest"), m("copy.manifest"), m("dst.manifest"))
    check("IDENTICAL: 3 manifests" in r.stdout, r.stdout.strip().splitlines()[-1])

    # silent corruption on the destination: same size, one byte different
    bad = os.path.join(dst, "blocks/blk00100.dat")
    st = os.stat(bad)
    with open(bad, "r+b") as f:
        f.seek(12345)
        b = f.read(1)
        f.seek(12345)
        f.write(bytes([b[0] ^ 0x01]))
    os.utime(bad, ns=(st.st_atime_ns, st.st_mtime_ns))
    seed("manifest", dst, m("dst_corrupt.manifest"))
    r = seed("compare", m("src.manifest"), m("copy.manifest"), m("dst_corrupt.manifest"), expect=1)
    check("DIFFERENT blocks/blk00100.dat" in r.stdout and "FAILED: 1 differences" in r.stdout,
          "the verification read catches one flipped byte in a file of unchanged size and date")
    r = seed("seal", dst, m("src.manifest"), m("copy.manifest"), m("dst_corrupt.manifest"), expect=1)
    check(not os.path.exists(os.path.join(dst, "SEEDED")), "a destination with a differing manifest is not sealed")

    # put the byte back; a left-over part file must still block the seal
    with open(bad, "r+b") as f:
        f.seek(12345)
        f.write(b)
    put(dst, "blocks/blk00007.dat.seedpart", b"left over")
    r = seed("seal", dst, m("src.manifest"), m("copy.manifest"), m("dst.manifest"), expect=None)
    check(r.returncode != 0 and not os.path.exists(os.path.join(dst, "SEEDED")), "a left-over part file blocks the seal")
    os.replace(os.path.join(dst, "blocks/blk00007.dat.seedpart"), os.path.join(top, "set-aside.seedpart"))

    seed("manifest", dst, m("dst_final.manifest"))
    r = seed("seal", dst, m("src.manifest"), m("copy.manifest"), m("dst_final.manifest"))
    check(os.path.exists(os.path.join(dst, "SEEDED")), r.stdout.strip().splitlines()[-1])
    r = seed("--reserve-gb", "1", "copy", src, dst, m("again.manifest"), expect=None)
    check(r.returncode != 0 and "already marked SEEDED" in (r.stdout + r.stderr), "a sealed folder is never copied into again")

    # --indexes none carries no index; asking for free space that is not there refuses before writing
    dst2 = os.path.join(top, "dst2")
    os.makedirs(dst2)
    r = seed("--indexes", "none", "--reserve-gb", "100000000", "copy", src, dst2, m("copy2.manifest"), expect=None)
    check(r.returncode != 0 and "not enough free space" in (r.stdout + r.stderr)
          and not os.path.exists(os.path.join(dst2, "blocks", "xor.dat")), "too little free space refuses before any file is written")
    seed("--indexes", "none", "--reserve-gb", "1", "copy", src, dst2, m("copy2.manifest"))
    check(not os.path.exists(os.path.join(dst2, "indexes")) and len(open(m("copy2.manifest")).read().splitlines()) == n_files - 2,
          "--indexes none carries chainstate and blocks only")
    print(f"{checks} checks passed (temporary folder: {top})")


if __name__ == "__main__":
    main()
