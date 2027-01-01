#!/bin/bash
# tests/run_tests.sh: exercise the kit without sudo, without a node and without touching the system
#   bash tests/run_tests.sh
#
# Everything happens in temporary folders under /private/tmp (or under $NODE_KIT_TMP, which must not
# be inside a home folder or /Volumes: the profiles deny those). Nothing is deleted afterwards;
# /private/tmp is cleared at reboot. It tests
#   1. the start-up wrapper's guards (volume absent, folder absent, marker absent, profile absent,
#      OFFLINE and NO_SANDBOX markers), with a stand-in for diskutil and a stand-in program
#   2. what the two sandbox profiles really allow and deny (files, programs, loopback connections)
#   3. that the login maker writes a line Bitcoin Core accepts (the HMAC is recomputed in Python)
#   4. seed_datadir.py (tests/test_seed_datadir.py)
# The stand-in for bitcoind and Fulcrum is a five-line C program that prints its arguments, compiled
# here with cc (Apple's command line tools). macOS kills copies of its own programs, so the profile
# tests name /bin/cat, /usr/bin/touch, /usr/bin/env and /usr/bin/nc themselves as the one program allowed.
set -u
KIT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(/usr/bin/mktemp -d "${NODE_KIT_TMP:-/private/tmp}/node-kit-test.XXXXXX")"
PY="${PYTHON:-python3}"
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok    $*"; }
no() { fail=$((fail + 1)); echo "FAIL  $*"; }
expect() {   # "name" wanted-exit-code actual-exit-code [text the log must end with]
  if [ "$2" = "$3" ]; then ok "$1 (exit $3)"; else no "$1: exit $3, expected $2"; fi
}
last_log() { /usr/bin/tail -n 1 "$LOG" 2>/dev/null; }
free_port() { "$PY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

RPC=$(free_port); OTHER=$(free_port)
/bin/mkdir -p "$T/prefix/1.0/bin" "$T/etc" "$T/logs" "$T/volume" "$T/stub" "$T/login" "$T/svc/prefix/fulcrum/bin" "$T/svc/etc"
/bin/ln -s 1.0 "$T/prefix/current"
printf '#include <stdio.h>\nint main(int c, char **v) { for (int i = 1; i < c; i++) printf("%%s%%s", i > 1 ? " " : "", v[i]); printf("\\n"); return 0; }\n' > "$T/args.c"
/usr/bin/cc -o "$T/prefix/1.0/bin/bitcoind" "$T/args.c" || { echo "cannot compile the stand-in program (cc is needed: xcode-select --install)"; exit 1; }

# Settings for the test: the example with every site value pointed into the temporary folder
/usr/bin/sed \
  -e "s|^VOLUME_UUID=.*|VOLUME_UUID=\"$(/usr/bin/uuidgen)\"|" \
  -e 's|^DATADIR_NAME=.*|DATADIR_NAME="chain"|' \
  -e 's|^LABEL_PREFIX=.*|LABEL_PREFIX="test.node-kit"|' \
  -e "s|^LOG_ROOT=.*|LOG_ROOT=\"$T/logs\"|" \
  -e 's|^CORE_VERSION=.*|CORE_VERSION="1.0"|' \
  -e "s|^CORE_TARBALL=.*|CORE_TARBALL=\"$T/none.tar.gz\"|" \
  -e "s|^CORE_TARBALL_SHA256=.*|CORE_TARBALL_SHA256=\"$(printf '%064d' 0)\"|" \
  -e "s|^PREFIX=.*|PREFIX=\"$T/prefix\"|" \
  -e "s|^ETC=.*|ETC=\"$T/etc\"|" \
  -e "s|^RPC_PORT=.*|RPC_PORT=$RPC|" \
  -e "s|^LOGIN_DIR=.*|LOGIN_DIR=\"$T/login\"|" \
  -e 's|^ZMQ_ENABLE=.*|ZMQ_ENABLE=0|' \
  -e 's|^FULCRUM_ENABLE=.*|FULCRUM_ENABLE=1|' \
  -e "s|^FULCRUM_PREFIX=.*|FULCRUM_PREFIX=\"$T/svc/prefix\"|" \
  -e "s|^FULCRUM_ETC=.*|FULCRUM_ETC=\"$T/svc/etc\"|" \
  -e "s|^FULCRUM_STAGE=.*|FULCRUM_STAGE=\"$T/svc/stage\"|" \
  -e "s|^FULCRUM_SHA256=.*|FULCRUM_SHA256=\"$(printf '%064d' 0)\"|" \
  "$KIT/node.conf.sh.example" > "$T/node.conf.sh"
export NODE_CONF="$T/node.conf.sh"
# shellcheck source=../lib/common.sh
. "$KIT/lib/common.sh"
load_settings || exit 1
LOG="$CORE_LOG"
/bin/mkdir -p "$CORE_LOGDIR" "$FULCRUM_LOGDIR"

# The wrapper as it would be installed, with diskutil replaced by a stand-in and no waiting
/bin/cat > "$T/stub/diskutil" <<EOF
#!/bin/bash
[ -s "$T/stub/mount" ] || exit 1
printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>MountPoint</key><string>%s</string></dict></plist>\n' "\$(/bin/cat "$T/stub/mount")"
EOF
/bin/chmod 755 "$T/stub/diskutil"
standin() { /usr/bin/sed -e "s|/usr/sbin/diskutil|$T/stub/diskutil|" -e 's|^WAIT_SECS=600$|WAIT_SECS=0|'; }
render "$KIT/templates/bitcoind-guarded.in" | standin > "$T/prefix/bitcoind-guarded"
render "$KIT/services/fulcrum/fulcrum-guarded.in" | standin > "$T/svc/prefix/fulcrum-guarded"
render "$KIT/templates/bitcoind.sb.in" > "$T/bitcoind.sb"
render "$KIT/services/fulcrum/service.sb.in" > "$T/svc/prefix/service.sb"
for w in "$T/prefix/bitcoind-guarded" "$T/svc/prefix/fulcrum-guarded"; do
  if /usr/bin/grep -q "$T/stub/diskutil" "$w" && /usr/bin/grep -q '^WAIT_SECS=0$' "$w"; then :; else no "the stand-ins did not go into $w"; fi
done
W="$T/prefix/bitcoind-guarded"
DATA="$T/volume/chain"

echo "--- 1. the wrapper's guards"
/bin/bash "$W"; expect "volume not mounted: refuses" 75 $?
echo "$T/volume" > "$T/stub/mount"
/bin/bash "$W"; expect "data folder absent: refuses" 77 $?
/bin/mkdir -p "$DATA"
/bin/bash "$W"; expect "folder without markers: refuses" 78 $?
for f in $REQUIRED_FILES; do /bin/mkdir -p "$(dirname "$DATA/$f")"; /usr/bin/touch "$DATA/$f"; done
/bin/bash "$W"; expect "prepared folder but no profile and no NO_SANDBOX marker: refuses" 78 $?
case "$(last_log)" in *"no NO_SANDBOX marker"*) ok "the refusal names the missing profile" ;; *) no "unexpected log line: $(last_log)" ;; esac
/usr/bin/touch "$T/etc/NO_SANDBOX"
/bin/bash "$W"; expect "NO_SANDBOX marker: starts without the sandbox" 0 $?
case "$(last_log)" in "-conf=$T/etc/bitcoin.conf -datadir=$DATA") ok "the program got -conf and -datadir" ;; *) no "unexpected arguments: $(last_log)" ;; esac
/bin/cp "$T/bitcoind.sb" "$T/etc/bitcoind.sb"
/bin/bash "$W"; expect "profile installed: starts inside the sandbox" 0 $?
/usr/bin/tail -n 2 "$LOG" | /usr/bin/grep -q "inside the sandbox" && ok "the log says it runs inside the sandbox" || no "no sandbox line in the log"
/usr/bin/touch "$T/etc/OFFLINE"
/bin/bash "$W"; expect "OFFLINE marker: starts" 0 $?
case "$(last_log)" in *"-networkactive=0") ok "OFFLINE adds -networkactive=0" ;; *) no "unexpected arguments: $(last_log)" ;; esac
/bin/mv "$CORE_LOGDIR" "$CORE_LOGDIR.away"
/bin/bash "$W" 2>/dev/null; rc=$?
if [ "$rc" != 0 ]; then ok "log folder absent: refuses (exit $rc)"; else no "started without a log folder"; fi
/bin/mv "$CORE_LOGDIR.away" "$CORE_LOGDIR"

echo "--- 1b. Fulcrum's wrapper"
FW="$T/svc/prefix/fulcrum-guarded"; LOG="$FULCRUM_LOG"
/bin/cp "$T/prefix/1.0/bin/bitcoind" "$T/svc/prefix/fulcrum/bin/Fulcrum"
/bin/bash "$FW"; expect "service data folder without its marker: refuses" 78 $?
/bin/mkdir -p "$T/volume/$FULCRUM_DATADIR_NAME/db"; /usr/bin/touch "$T/volume/$FULCRUM_DATADIR_NAME/SERVICE_DATA"
/bin/bash "$FW"; expect "marked data folder: starts inside the sandbox" 0 $?
case "$(last_log)" in "-D $T/volume/$FULCRUM_DATADIR_NAME/db $T/svc/etc/fulcrum.conf") ok "the program got its data folder and config" ;; *) no "unexpected arguments: $(last_log)" ;; esac

echo "--- 2. what the profiles allow and deny"
core_sb() { local prog="$1"; shift; /usr/bin/sandbox-exec -f "$T/bitcoind.sb" -D "DATADIR=$DATA" -D "MOUNT=$T/volume" -D "BITCOIND=$prog" "$prog" "$@"; }
svc_sb() { local prog="$1"; shift; /usr/bin/sandbox-exec -f "$T/svc/prefix/service.sb" -D "DATADIR=$T/volume/$FULCRUM_DATADIR_NAME" -D "MOUNT=$T/volume" \
  -D "PROGRAM=$prog" -D "ETCDIR=$T/svc/etc" -D BLOCKS=/var/empty/none -D COREDIR=/var/empty/none "$prog" "$@"; }
HOMEFILE=""
for f in "$HOME"/.[!.]* "$HOME"/*; do if [ -f "$f" ] && [ -r "$f" ]; then HOMEFILE="$f"; break; fi; done
echo data > "$DATA/readable"
core_sb /bin/cat "$DATA/readable" >/dev/null 2>&1; expect "node: reads its data folder" 0 $?
if [ -n "$HOMEFILE" ]; then
  core_sb /bin/cat "$HOMEFILE" >/dev/null 2>&1; rc=$?
  if [ "$rc" != 0 ]; then ok "node: cannot read a file in the home folder (exit $rc)"; else no "node: READ a file in the home folder"; fi
else echo "skip  no readable file in the home folder to probe"; fi
core_sb /usr/bin/touch "$DATA/written"; expect "node: writes inside its data folder" 0 $?
core_sb /usr/bin/touch "$T/outside" 2>/dev/null; rc=$?
if [ "$rc" != 0 ] && [ ! -e "$T/outside" ]; then ok "node: cannot write outside its data folder (exit $rc)"; else no "node: WROTE outside its data folder"; fi
core_sb /usr/bin/env /usr/bin/true 2>/dev/null; rc=$?
if [ "$rc" != 0 ]; then ok "node: cannot start another program (exit $rc)"; else no "node: STARTED another program"; fi
# two listeners on the loopback address, outside any sandbox
"$PY" - "$RPC" "$OTHER" <<'PYEOF' &
import socket, sys, time
socks = []
for p in sys.argv[1:]:
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(p))); s.listen(8); socks.append(s)
time.sleep(20)
PYEOF
LISTENER=$!
sleep 1
/usr/bin/nc -z -w 2 127.0.0.1 "$RPC" >/dev/null 2>&1; expect "control: outside the sandbox the listener answers" 0 $?
core_sb /usr/bin/nc -z -w 2 127.0.0.1 "$RPC" >/dev/null 2>&1; rc=$?
if [ "$rc" != 0 ]; then ok "node: cannot connect to a port on this machine (exit $rc)"; else no "node: CONNECTED to a local port"; fi
svc_sb /usr/bin/nc -z -w 2 127.0.0.1 "$RPC" >/dev/null 2>&1; expect "service: connects to the node's RPC port" 0 $?
svc_sb /usr/bin/nc -z -w 2 127.0.0.1 "$OTHER" >/dev/null 2>&1; rc=$?
if [ "$rc" != 0 ]; then ok "service: cannot connect to any other local port (exit $rc)"; else no "service: CONNECTED to another local port"; fi
if [ -n "$HOMEFILE" ]; then
  svc_sb /bin/cat "$HOMEFILE" >/dev/null 2>&1; rc=$?
  if [ "$rc" != 0 ]; then ok "service: cannot read a file in the home folder (exit $rc)"; else no "service: READ a file in the home folder"; fi
fi
# Not tested here: that the service cannot read the node's data folder. On a real volume that
# rests on the /Volumes rule (the same rule as the home folder one) and on the folder's owner
# and mode 750; this temporary "volume" is under /private/tmp, which no rule covers
svc_sb /usr/bin/touch "$T/volume/$FULCRUM_DATADIR_NAME/db/written"; expect "service: writes inside its own data folder" 0 $?
kill "$LISTENER" 2>/dev/null; wait "$LISTENER" 2>/dev/null

echo "--- 3. the login maker"
/bin/bash "$KIT/make_rpc_login.sh" >/dev/null; expect "make_rpc_login.sh writes a login" 0 $?
/bin/bash "$KIT/make_rpc_login.sh" >/dev/null 2>&1; expect "a second run refuses" 1 $?
"$PY" - "$RPC_PASSWORD_FILE" "$RPCAUTH_LINE_FILE" "$RPC_USER" <<'PYEOF'
import hashlib, hmac, os, re, stat, sys
pw = open(sys.argv[1]).read().strip()
line = open(sys.argv[2]).read().strip()
m = re.fullmatch(r"rpcauth=%s:([0-9a-f]{32})\$([0-9a-f]{64})" % re.escape(sys.argv[3]), line)
assert m, "the line is not in rpcauth form"
assert hmac.new(m.group(1).encode(), pw.encode(), hashlib.sha256).hexdigest() == m.group(2), "the hash does not match the password"
for p in sys.argv[1:3]:
    assert stat.S_IMODE(os.stat(p).st_mode) == 0o600, f"{p} is not mode 600"
PYEOF
expect "the rpcauth line is the HMAC-SHA256 of the password under its salt, both files mode 600" 0 $?

echo "--- 4. seed_datadir.py"
"$PY" "$KIT/tests/test_seed_datadir.py"; expect "tests/test_seed_datadir.py" 0 $?

echo
echo "$pass passed, $fail failed (temporary folder: $T)"
[ "$fail" = 0 ]
