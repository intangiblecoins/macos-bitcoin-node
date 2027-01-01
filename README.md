# Guarded Bitcoin Core on macOS

Scripts that run Bitcoin Core on a Mac as a locked-down background service: its own hidden account, a
sandbox profile, no inbound connections, RPC on the loopback address only, and a start-up wrapper that
refuses to run unless the data volume and the data directory are the ones you prepared. Optionally the
same for Fulcrum, an Electrum server, beside it.

It is for people who keep a full node on a Mac that also does other work, with the chain on an
external volume, and who want the node to be able to reach as little of that Mac as possible.

## Status

This kit was extracted from a setup that runs in production on macOS 26 with Bitcoin Core 32.1 on
Apple silicon. The production scripts carried one machine's names and paths. Here every such value
comes from one settings file, and that step changed code, so read this list before you trust it.

Exercised on this parameterized version:

- **One full install as root, start to finish**, on a Mac that was already running another node:
  `install.sh`, every `nodectl.sh` step (`prepare`, `start-offline`, `go-online`, `stop`, `start`,
  `install-config`, `remove-sandbox`, `install-sandbox`, `go-offline`), `install_fulcrum.sh`
  (`install`, `refresh`, `stop`, `start`, `reconfigure`), `install.sh` a second time, and
  `uninstall.sh`. The node ran in download mode (`SEED_MODE="download"`) on a test volume. It went
  from the genesis block to block 7,953 inside the sandbox, `check_node.py` was all `[ok]` in each
  state (network off, network on, sandbox removed, sandbox back), Fulcrum indexed those blocks
  through the node's RPC port from inside its own sandbox, and the second `install.sh` kept both
  logins in `rpcauth.conf`.
- Every template renders, and with the production values put back the rendered `bitcoin.conf`, both
  sandbox profiles, both LaunchDaemon files and both wrappers were compared with the production
  files. The differences are the ones listed at the end of [docs/DESIGN.md](docs/DESIGN.md), nothing else.
- `bash tests/run_tests.sh`, without sudo: the wrapper's refusals (volume absent, folder absent,
  marker absent, profile absent), the OFFLINE and NO_SANDBOX markers, what the two profiles really
  allow and deny (files, starting programs, loopback connections), the login maker, and
  `seed_datadir.py` (full copy, killed and resumed copy, a flipped byte, the seal).
- `bash install.sh --check` against a real Bitcoin Core 32.1 release tarball: hash, Developer ID
  signature, team identifier, account ids, login line, profile load.
- `bash render.sh --dry-run`: prints every file and every privileged command, and changes nothing.

Not exercised yet on this version:

- **The copy route as root** (`SEED_MODE="copy"`): `seed_datadir.py` is covered by the tests, and
  production was seeded that way, but the root steps of this tree have only run in download mode.
- **A full sync.** The test stopped at block 7,953. Fulcrum opens its Electrum port only on a synced
  chain, so Fulcrum answering wallet queries was not reached here (it is what production does).
- **The Full Disk Access step.** The test volume was a disk image, and Fulcrum reached it before
  any grant was given, so the test says nothing about the grant. On a real external volume,
  production needed it for each program.
- **A Mac restart** with the daemons installed.

So: read the dry run first, and on a Mac that matters, start with a volume you can afford to lose.

## What you get

| Piece | What it does |
|---|---|
| `node.conf.sh` | The one settings file: volume UUID, folders, account names and ids, launchd labels, Core version and hash, RPC login and whitelist, ports. |
| `render.sh` | Renders the templates. `--dry-run` prints every rendered file and every privileged command of a first setup. |
| `install.sh` | Checks the release tarball's SHA-256 and code signature, creates the service account, installs programs, config and sandbox profile root-owned. Starts nothing. |
| `nodectl.sh` | The steps that take the data directory live: `prepare`, `start-offline`, `go-online`, `go-offline`, `install-config`, `install-sandbox`, `remove-sandbox`, `stop`, `start`, `status`. |
| `bitcoind-guarded` | The wrapper launchd runs. Finds the volume by UUID, checks the markers, applies the sandbox, starts `bitcoind`. |
| `bitcoind.sb` | The sandbox profile. |
| `make_rpc_login.sh` | A random password for a login that may call only the read-only methods you list. |
| `seed_datadir.py` | Copies another node's data directory with a SHA-256 of every file, resumes after an interruption, and seals the copy only when the hashes agree. |
| `check_node.py` | A read-only check: version, height, no inbound peers, loopback-only listeners, the whitelist refuses what it should, the process is sandboxed. |
| `uninstall.sh` | Stops and unloads the daemons. Deletes nothing, and prints the commands that would. |
| `services/fulcrum/` | The same treatment for Fulcrum: own account, own login, own sandbox profile that lets it reach the node's RPC port and nothing else. |

## What the sandbox does

`bitcoind` runs under `sandbox-exec` with the profile in `templates/bitcoind.sb.in`:

- **Files.** It cannot read or write anything under `/Volumes` or the home folders except its own
  data directory, and it cannot write anywhere else at all.
- **Programs.** It cannot fork and cannot start any other program.
- **Local network.** It cannot connect to this Mac itself: not to the loopback address, not to the
  Mac's own LAN address, not to a local socket under `/tmp`. Many local services trust any local
  connection. A node that is taken over cannot use that trust.

Around the sandbox: the account has no shell, no home and no password; programs and config are owned
by root; the config sets `listen=0` and binds RPC, REST and ZMQ to `127.0.0.1`; there is no wallet;
your own software gets a login that may call only read-only methods.

## What it does not do

- **It does not limit listening.** A profile rule that allows listening on the loopback address only
  does not work: the sandbox treats a listener on every address as local. Loopback-only listening
  rests on `bitcoin.conf`, and `check_node.py` checks it.
- **It is an allow-by-default profile with specific denials**, not a deny-by-default one. The node can
  still read system files and anything outside the two denied trees that its account's permissions
  allow.
- **It does not limit outbound connections to the rest of the world.** The node has to reach its peers.
- **It is not a defense against a kernel or sandbox bug**, nor against someone who is root or an
  administrator on the Mac.
- **`sandbox-exec` is marked deprecated by Apple.** It still ships, and the system's own services use
  the same mechanism. If a future macOS removes it, the wrapper fails to start the node instead of
  running it without a sandbox.
- **Full Disk Access.** macOS cannot grant a background service one folder on an external volume, so
  `bitcoind` needs Full Disk Access, granted by you in System Settings. The profile then takes back
  more than that grant gave. The grant is tied to the exact program file: every new version needs it
  again.

## Requirements

- macOS on Apple silicon (written and run on macOS 26; the tarball name in the example is the arm64 one).
- An external volume for the chain, and its volume UUID.
- A Bitcoin Core release tarball that you downloaded and verified yourself.
- An administrator account for the `sudo` steps.
- `python3` for `seed_datadir.py` and `check_node.py` (standard library only), and Apple's command
  line tools (`cc`) for the tests.

## Quick start

```sh
cp node.conf.sh.example node.conf.sh      # then edit it: every value is explained there
bash render.sh --dry-run | less           # read every file and every command first
bash tests/run_tests.sh                   # no sudo, nothing outside /private/tmp

bash make_rpc_login.sh                    # as yourself: the restricted login
bash install.sh --check                   # as yourself: tarball, signature, account ids
sudo bash install.sh                      # account, programs, config, profile; starts nothing
```

Give the program Full Disk Access. `install.sh` prints the exact path to add.

Then the data directory. With `SEED_MODE="copy"`, from another node that is **stopped**:

```sh
sudo bash nodectl.sh prepare                                  # an empty folder on the volume, owned by you
python3 seed_datadir.py manifest /path/to/source src.manifest
python3 seed_datadir.py copy     /path/to/source /Volumes/<volume>/<folder> copy.manifest
python3 seed_datadir.py manifest /Volumes/<volume>/<folder> dst.manifest
python3 seed_datadir.py seal     /Volumes/<volume>/<folder> src.manifest copy.manifest dst.manifest
```

With `SEED_MODE="download"`, `sudo bash nodectl.sh prepare` is all: the node downloads the chain.
Leave it online until the headers are in: Bitcoin Core begins the header download again after a
restart. While the chain is downloading, `check_node.py` prints the transaction index and the block
read as information instead of judging them.

If this Mac already runs another `bitcoind` on purpose, set `ALLOW_OTHER_BITCOIND=1` first: the
first start refuses otherwise.

Then start it, first with the network off:

```sh
sudo bash nodectl.sh start-offline        # hands the folder to the service account, installs the daemon
python3 check_node.py                     # everything [ok] with the network off
sudo bash nodectl.sh go-online
python3 check_node.py --online
```

## Day to day

```sh
bash nodectl.sh status                    # no sudo
sudo bash nodectl.sh stop                 # SIGTERM and a wait of up to 15 minutes; never a kill
sudo bash nodectl.sh start
sudo bash nodectl.sh install-config       # after a settings change; keeps the old config beside the new
```

A new Bitcoin Core version: put the new version, tarball path and hash in `node.conf.sh`, run
`sudo bash install.sh`, grant Full Disk Access to the new program path, then `stop` and `start`.

The log is `<LOG_ROOT>/<label>/bitcoind.log`. It is rotated once at start when it is over 256 MB.

## Layout

```
node.conf.sh.example        settings, with every value explained
render.sh  install.sh  nodectl.sh  uninstall.sh  make_rpc_login.sh
seed_datadir.py  check_node.py
lib/common.sh               settings, validation, rendering, shared helpers
templates/                  bitcoin.conf, sandbox profile, wrapper, LaunchDaemon file
services/fulcrum/           the optional Electrum server
tests/                      run_tests.sh, test_seed_datadir.py
docs/DESIGN.md              why each guard exists
docs/LESSONS.md             what running it taught
```

## License

MIT. See [LICENSE](LICENSE). Bitcoin Core and Fulcrum are their authors' work under their own
licenses. Nothing of theirs is included here.
