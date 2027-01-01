# Fulcrum beside the node (optional)

[Fulcrum](https://github.com/cculianu/Fulcrum) is an Electrum server. This folder runs it the way
the node runs: a hidden account of its own, a restricted RPC login of its own, its index on the same
volume in a folder of its own, and a sandbox profile that lets it connect to the node's RPC port (and
the node's block-hash feed when ZMQ is on) and to nothing else, on this Mac or off it.

It is query-only as shipped: its whitelist has no `sendrawtransaction`. Add it to
`FULCRUM_RPC_WHITELIST` if your wallets should broadcast through it.

## Steps

1. Build Fulcrum from its signed source, or verify a release, and put the result in a folder of
   your own with the program at `bin/Fulcrum` (and `Frameworks/` beside `bin/` if your build needs
   one). Record `shasum -a 256 bin/Fulcrum`.
2. In `node.conf.sh` set `FULCRUM_ENABLE=1`, `FULCRUM_STAGE`, `FULCRUM_SHA256`, and for the first
   sync a larger `FULCRUM_DB_MEM_MB`.
3. `bash render.sh --dry-run` and read Fulcrum's part.
4. With the node installed and running: `sudo bash services/fulcrum/install_fulcrum.sh install`.
   It restarts Bitcoin Core once, cleanly, so that the node reads the new login.
5. Give `<FULCRUM_PREFIX>/fulcrum/bin/Fulcrum` Full Disk Access. launchd retries every minute.
6. When the first sync is done, lower `FULCRUM_DB_MEM_MB` and run
   `sudo bash services/fulcrum/install_fulcrum.sh reconfigure`.
7. `python3 check_node.py --online --fulcrum` checks that its ports listen on `127.0.0.1` only.

`bash services/fulcrum/install_fulcrum.sh status` needs no sudo. `stop` is SIGTERM and a wait.

## Notes

- The profile cannot hold Fulcrum's listeners to the loopback address; that rests on the `tcp`,
  `admin` and `stats` lines of its config.
- The profile has parameters for a service that reads Bitcoin Core's block files directly. Fulcrum
  does not, and its wrapper passes an empty path for both.
- The Fulcrum steps have been dry-run only in this parameterized form. See the README's status.
