#!/usr/bin/env python3
"""check_node.py: read-only health and exposure check of the guarded Bitcoin Core

    python3 check_node.py --online        the network is expected ON (the usual state)
    python3 check_node.py                 the network is expected OFF (after start-offline)
    python3 check_node.py --no-sandbox    the node is expected to run without its sandbox profile
    python3 check_node.py --fulcrum       also check Fulcrum's listeners

It uses the restricted login (RPC_USER, the password file make_rpc_login.sh wrote) and calls only
methods that read. It prints no credential. Exit 0 when every line is [ok], 1 otherwise.
Standard library only. Run it as the person who ran make_rpc_login.sh, without sudo.
"""
import base64
import ctypes
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
# Methods that only read, used to prove the whitelist refuses what it does not list
PROBES = (("listbanned", []), ("getaddednodeinfo", []), ("getnodeaddresses", [1]))
FIRST_PAYMENT = "f4184fc596403b9d638783cf57adfe4c75c605f6356fbc91338530e9831e9e16"   # block 170
bad = 0


def settings():
    """the values of node.conf.sh this check needs, through lib/common.sh"""
    out = subprocess.run(["/bin/bash", "-c", '. "$1/lib/common.sh" && load_settings >&2 && dump_settings', "-", HERE],
                         capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(out.stderr.strip() or "could not read the settings")
    return dict(ln.split("=", 1) for ln in out.stdout.splitlines() if "=" in ln)


def rpc(node, method, *params, timeout=60):
    host, port, user, pw = node
    req = urllib.request.Request(
        f"http://{host}:{port}/",
        data=json.dumps({"jsonrpc": "1.0", "id": "check", "method": method, "params": list(params)}).encode(),
        headers={"Authorization": "Basic " + base64.b64encode(f"{user}:{pw}".encode()).decode(),
                 "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.load(r)["result"]
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        try:
            raise RuntimeError(f"{method}: {json.loads(body)['error']}") from None
        except (ValueError, KeyError, TypeError):
            raise RuntimeError(f"{method}: HTTP {e.code}") from None


def line(ok, text):
    global bad
    if not ok:
        bad += 1
    print(f"[{'ok' if ok else 'XX'}] {text}")


def listeners(ports):
    """the listening TCP sockets on any of `ports`, as netstat prints them (address.port)"""
    out = subprocess.run(["/usr/sbin/netstat", "-an", "-p", "tcp"], capture_output=True, text=True).stdout
    listen = {ln.split()[3] for ln in out.splitlines() if ln.split()[-1:] == ["LISTEN"]}
    return {a for a in listen if a.rsplit(".", 1)[-1] in ports}


def main():
    s = settings()
    want_online = "--online" in sys.argv
    try:
        with open(s["RPC_PASSWORD_FILE"]) as f:
            password = f.read().strip()
    except OSError as e:
        sys.exit(f"cannot read the password file ({e}); run make_rpc_login.sh first")
    node = ("127.0.0.1", int(s["RPC_PORT"]), s["RPC_USER"], password)
    allowed = set(s["RPC_WHITELIST"].split(","))

    try:
        info = rpc(node, "getblockchaininfo")
    except Exception as e:  # noqa: BLE001
        line(False, f"RPC not answering: {e}")
        return
    net = rpc(node, "getnetworkinfo")
    want_version = s["CORE_VERSION"]
    line(net["subversion"].startswith(f"/Satoshi:{want_version}"), f"version {net['subversion']} (settings: {want_version})")
    line(info["chain"] == "main", f"chain {info['chain']}")
    print(f"     blocks {info['blocks']:,}  headers {info['headers']:,}  "
          f"size on disk {info['size_on_disk'] / 1e9:,.1f} GB  pruned {info['pruned']}  "
          f"initial download flag {info['initialblockdownload']}")
    for w in ([info["warnings"]] if isinstance(info.get("warnings"), str) else info.get("warnings", [])):
        if w:
            line(False, f"node warning: {w}")

    # While the chain is still downloading, the transaction index runs behind the tip. That is not
    # a fault, so it is printed and not judged; an index that is absent is a fault at any time
    downloading = bool(info["initialblockdownload"])
    tx_synced = True
    if s["TXINDEX"] == "1" and "getindexinfo" in allowed:
        idx = rpc(node, "getindexinfo")
        tx = idx.get("txindex")
        tx_synced = bool(tx) and tx["synced"] and tx["best_block_height"] == info["blocks"]
        if tx and downloading and not tx_synced:
            print(f"     txindex is behind the tip during the initial download: {tx}")
        else:
            line(tx_synced, f"txindex {tx}")

    line(net["networkactive"] == want_online, f"network active: {net['networkactive']} (expected {want_online})")
    line(net["connections_in"] == 0, f"inbound connections: {net['connections_in']}")
    print(f"     outbound connections: {net['connections_out']}")
    if not want_online:
        line(net["connections"] == 0, f"total connections: {net['connections']}")
    line(not net["localaddresses"], f"advertised local addresses: {net['localaddresses']}")
    reach = sorted(n["name"] for n in net["networks"] if n["reachable"])
    line(reach == ["ipv4"], f"reachable networks: {reach}")

    # Every node port must listen on the loopback address only, and nothing may listen for peers
    ports = [s["RPC_PORT"]]
    if s["ZMQ_ENABLE"] == "1":
        ports += [s["ZMQ_RAWBLOCK_PORT"], s["ZMQ_RAWTX_PORT"], s["ZMQ_HASHBLOCK_PORT"]]
    expected = {f"127.0.0.1.{p}" for p in ports}
    found = listeners(set(ports) | {"8333"})
    line(found == expected, f"listeners: {sorted(found)} (expected {sorted(expected)})")

    for method, params in PROBES:
        if method in allowed:
            continue
        try:
            rpc(node, method, *params)
            line(False, f"restricted login was ALLOWED to call {method}")
        except RuntimeError as e:
            line("403" in str(e), f"restricted login refused {method} ({e})")

    if info["blocks"] < 170 or not tx_synced:
        print(f"     block and transaction read skipped: the chain is at block {info['blocks']:,}"
              + ("" if tx_synced else " and the txindex is behind it"))
    elif s["TXINDEX"] == "1" and {"getblockhash", "getblock", "getrawtransaction"} <= allowed:
        try:
            h = rpc(node, "getblockhash", 170)
            blk = rpc(node, "getblock", h, 1)
            raw = rpc(node, "getrawtransaction", blk["tx"][1], 1)
            line(raw["txid"] == FIRST_PAYMENT, "old block read from disk and transaction index lookup (block 170, first payment)")
            tiph = rpc(node, "getblock", info["bestblockhash"], 1)
            raw = rpc(node, "getrawtransaction", tiph["tx"][-1], 1)
            line(raw["blockhash"] == info["bestblockhash"],
                 f"tip block read and its last transaction found by index ({tiph['nTx']:,} txs)")
        except Exception as e:  # noqa: BLE001
            line(False, f"block / transaction read failed: {e}")

    account = s["CORE_ACCOUNT"]
    pids = subprocess.run(["/usr/bin/pgrep", "-x", "-u", account, "bitcoind"], capture_output=True, text=True).stdout.split()
    if len(pids) == 1:
        lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        lib.sandbox_check.restype = ctypes.c_int
        state = lib.sandbox_check(int(pids[0]), None, 0)
        want = "--no-sandbox" not in sys.argv
        line((state == 1) == want, f"bitcoind pid {pids[0]} (account {account}) sandboxed: "
             + {1: "yes", 0: "no"}.get(state, f"unknown ({state})"))
    else:
        line(False, f"expected one bitcoind process of the account {account}, found {len(pids)}")
    others = set(subprocess.run(["/usr/bin/pgrep", "-x", "bitcoind"], capture_output=True, text=True).stdout.split()) - set(pids)
    if others and s.get("ALLOW_OTHER_BITCOIND") == "1":
        print(f"     bitcoind processes of other accounts: {sorted(others)} (allowed by ALLOW_OTHER_BITCOIND=1)")
    else:
        line(not others, f"bitcoind processes of other accounts: {sorted(others) or 'none'}")

    if "--fulcrum" in sys.argv:
        fs = settings_fulcrum()
        fports = [fs[k] for k in ("FULCRUM_TCP_PORT", "FULCRUM_ADMIN_PORT", "FULCRUM_STATS_PORT")]
        found = listeners(set(fports))
        line(bool(found) and all(a.startswith("127.0.0.1.") for a in found),
             f"Fulcrum listeners: {sorted(found)} (every one must be on 127.0.0.1)")

    if "getmempoolinfo" in allowed:
        mp = rpc(node, "getmempoolinfo")
        print(f"     mempool: loaded {mp['loaded']}, {mp['size']:,} txs, min relay fee {mp['minrelaytxfee']}")


def settings_fulcrum():
    out = subprocess.run(["/bin/bash", "-c",
                          '. "$1/lib/common.sh" && load_settings >&2 && '
                          'for k in FULCRUM_TCP_PORT FULCRUM_ADMIN_PORT FULCRUM_STATS_PORT; do printf "%s=%s\\n" "$k" "${!k:-}"; done',
                          "-", HERE], capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(out.stderr.strip() or "could not read the settings")
    return dict(ln.split("=", 1) for ln in out.stdout.splitlines() if "=" in ln)


main()
print("ALL OK" if not bad else f"{bad} PROBLEM(S)")
sys.exit(1 if bad else 0)
