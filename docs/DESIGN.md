# Design: why each guard exists

The aim is a node that can reach as little of the Mac as possible, that cannot be reached from
outside, and that fails closed: when something is not as expected it does not start.

## The service account

`bitcoind` runs as a hidden account with no shell, no home folder and no password. It owns its data
directory and its log folder, nothing else. A flaw in the node is then a flaw inside that account,
not inside yours.

## Root-owned programs and config

Programs live under `PREFIX`, config under `ETC`, both owned by root. The service account can read
the config and cannot change it. A node that is taken over cannot rewrite its own start-up wrapper,
its own sandbox profile or its own `bitcoin.conf` to give itself more on the next start.

## A verified download

`install.sh` checks the tarball against the SHA-256 in the settings and checks Apple's code
signature and the signing team on `bitcoind` and `bitcoin-cli`, before and after copying them into
place. The hash in the settings is only as good as your own check of `SHA256SUMS.asc` against
builder keys you trust. That check is yours to do; the script cannot do it for you.

## The volume is found by UUID

After an unclean shutdown macOS can leave a stale folder at the old mount point and mount the volume
at "Name 1". A path in a config file would then point at an empty folder on the boot disk. The
wrapper asks for the volume by UUID at every start and builds the data directory path from the
answer. It waits ten minutes for the volume, then exits; launchd tries again every minute.

## Markers in the data directory

A node pointed at an empty folder starts downloading the whole chain into it. The wrapper therefore
starts only when the folder carries its markers:

- copy mode: `SEEDED` (written by `seed_datadir.py seal` over identical manifests) and the files a
  real data directory has (`chainstate/CURRENT`, `blocks/index/CURRENT`, `blocks/xor.dat`);
- download mode: `PREPARED` (written by `nodectl.sh prepare`), which says the empty folder is the one
  you meant.

The wrapper also tells "cannot look inside the folder" (wrong owner, or macOS blocking the service)
apart from "marker missing", because the two need different fixes.

## The sandbox, and failing closed

The profile denies, in this order of importance:

1. connecting to this Mac itself (`localhost`, any port) and to local sockets under `/tmp`;
2. reading or writing under `/Volumes` and the home folders, except the data directory;
3. writing anywhere else;
4. forking and starting any other program.

The wrapper passes the data directory, the mount point and the real path of `bitcoind` as profile
parameters, so the profile names no path of its own.

If the profile file is missing the wrapper does not start the node, unless a `NO_SANDBOX` marker
exists in the config folder. `nodectl.sh remove-sandbox` writes that marker and `install-sandbox`
sets it aside. A profile that disappears by accident must not turn into an unsandboxed node that
nobody notices.

## No way in

`listen=0`, no Tor or I2P listener, no port mapping, no address discovery: the node dials out and
nobody can dial in. RPC and REST bind to `127.0.0.1`, and so does ZMQ. The sandbox cannot enforce
loopback-only listening (see the README), so `check_node.py` reads the listening sockets and fails
when a node port is open on any other address or when anything listens on the peer port.

## A login that can only read

Your own software uses the login from `make_rpc_login.sh`. `rpcwhitelist` limits it to the methods
in the settings; anything else answers HTTP 403. The config holds a salted hash, never the password.
The cookie login stays unrestricted and is readable only by the service account. There is no wallet.

## First start with the network off

`start-offline` starts the node with `-networkactive=0` while an `OFFLINE` marker exists. The first
start on copied data then only checks that data. You look at the log and at `check_node.py` before
the node talks to anyone, and `go-online` sets the marker aside.

## Clean stops only

Bitcoin Core flushes its databases when it stops. `nodectl.sh stop` sends SIGTERM through launchd and
waits up to 15 minutes; the LaunchDaemon's `ExitTimeOut` is 900 seconds for the same reason. Nothing
in the kit sends SIGKILL. Do not use `launchctl kickstart -k` on this job.

## A copy you can prove

`seed_datadir.py` hashes the source, hashes the bytes as it copies them, and hashes the destination
again in a separate read. `seal` writes `SEEDED` only when all the manifests list the same paths,
sizes and SHA-256 values, the destination holds every file at its listed size, and no half-copied
file is left. A copy can be interrupted and resumed; a file is skipped on resume only when its
journal entry, its size on both sides and the source's modification time all agree. Reads and writes
bypass the file cache, so a pass over a terabyte does not push other programs out of memory.

## Nothing is deleted

No script here removes a file. A replaced config is kept beside the new one with a time suffix, a
marker is renamed and not removed, and `uninstall.sh` moves the LaunchDaemon files aside and prints
the removal commands for you to run by hand.

## Every privileged command is printed

Every command that changes the machine goes through one function that prints it first. With
`--dry-run` it only prints. `render.sh --dry-run` shows the whole first setup that way. The scripts
are run with `sudo` from your own checkout, so anything that can write to that folder can change
what runs as root: keep the checkout where only you can write, and read the dry run.

## What rests on the config, not on the sandbox

- Listening on the loopback address only.
- Which RPC methods a login may call.
- That the node has no wallet.

`check_node.py` checks the first two from outside. Run it after every change.

## Differences from the setup this was extracted from

With the original values put back into the settings, the rendered files were compared with the
original ones. Apart from comments, these are all the differences:

- `bitcoin.conf`: the whitelist line of a second, experimental service is gone, and the mempool
  policy lines moved to the end of the file (they now come from `EXTRA_CONF`; without it the node
  runs on Bitcoin Core's defaults). The set of directives is otherwise the same.
- `bitcoind-guarded`: the required files are a list from the settings; it exits when it cannot open
  its log; it refuses to start without a profile unless `NO_SANDBOX` exists (the original started
  unsandboxed and said so in the log).
- `bitcoind.sb` and the LaunchDaemon file: no difference.
- Fulcrum: the wrapper serves one service and takes no argument, it refuses to start without its
  profile, and the profile's one allow rule for the RPC and ZMQ ports is two rules.
- `install.sh` installs the sandbox profile at once, and on a second run keeps the other logins in
  `rpcauth.conf` (the original rewrote the file with one login).
- `seed_datadir.py`: the indexes to carry are an option, the free-space check counts only what is
  left to copy, and `seal` is new (the original marker was written by hand after `compare`).
- `check_node.py` compares with nothing but the settings, and its whitelist probes are methods that
  only read. While the chain is still downloading it prints the transaction index and the block
  read instead of judging them.
- `nodectl.sh start-offline` and `check_node.py` accept another `bitcoind` on the same Mac when the
  settings say `ALLOW_OTHER_BITCOIND=1` (the original refused while any `bitcoind` was running, and
  the default still does).
