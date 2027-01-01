#!/bin/bash
# install.sh: install the guarded Bitcoin Core
#   sudo bash install.sh           install
#        bash install.sh --check   verify the download, the account ids and the login; change nothing
#        bash install.sh --dry-run print every step and every command; change nothing, test nothing
#
# What it does, in order
#   1. re-checks the downloaded tarball's SHA-256 and the programs' Developer ID signature
#   2. creates the hidden, unprivileged service account (no shell, no home, no password)
#   3. installs bitcoind + bitcoin-cli, root-owned, under PREFIX/<version>/
#   4. installs the config and the sandbox profile, root-owned, under ETC (readable by the account only)
#   5. installs the start-up wrapper and creates the log folder
# What it does NOT do: it starts nothing, installs no LaunchDaemon and creates no data directory.
# Those are the steps of nodectl.sh. It is safe to run again: it keeps the account, and it keeps
# every other login it finds in rpcauth.conf.
set -euo pipefail
MODE=install
case "${1:-}" in
  "") ;;
  --check) MODE=check ;;
  --dry-run) MODE=dry; export DRY_RUN=1 ;;
  *) /usr/bin/sed -n '2,16p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; exit 2 ;;
esac
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
load_settings
if [ "$MODE" = install ]; then need_root; fi

BIN=""
step "tarball hash"
if [ "$MODE" = dry ]; then
  echo "? requires: $CORE_TARBALL exists and its SHA-256 is $CORE_TARBALL_SHA256"
else
  [ -f "$CORE_TARBALL" ] || die "missing $CORE_TARBALL"
  got="$(sha256_of "$CORE_TARBALL")"
  [ "$got" = "$CORE_TARBALL_SHA256" ] || die "tarball SHA-256 is $got, expected $CORE_TARBALL_SHA256"
  note "ok $got"
fi

step "developer signature"
if [ "$MODE" = dry ]; then
  echo "? requires: bitcoind and bitcoin-cli in the tarball pass codesign --verify --strict and are signed by team $CORE_SIGNING_TEAM"
  BIN="<unpacked tarball>/bitcoin-$CORE_VERSION/bin"
else
  TMP="$(work_dir bitcoin-core-install)"
  # the unpacked copy is left in the scratch folder (cleared at reboot); nothing here deletes files
  /usr/bin/tar -xzf "$CORE_TARBALL" -C "$TMP"
  BIN="$TMP/bitcoin-$CORE_VERSION/bin"
  for b in bitcoind bitcoin-cli; do
    [ -f "$BIN/$b" ] || die "the tarball has no bitcoin-$CORE_VERSION/bin/$b"
    /usr/bin/codesign --verify --strict "$BIN/$b" || die "$b fails signature verification"
    team="$(/usr/bin/codesign -dv --verbose=2 "$BIN/$b" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=//p')"
    [ "$team" = "$CORE_SIGNING_TEAM" ] || die "$b is signed by team '$team', expected $CORE_SIGNING_TEAM"
    note "ok $b (team $team)"
  done
fi

step "service account"
have_user=0; if account_exists "$CORE_ACCOUNT"; then have_user=1; fi
have_group=0; if group_exists "$CORE_ACCOUNT"; then have_group=1; fi
if [ "$have_user" = 0 ] && user_id_taken "$CORE_ACCOUNT_ID"; then die "user id $CORE_ACCOUNT_ID is taken"; fi
if [ "$have_group" = 0 ] && group_id_taken "$CORE_ACCOUNT_ID"; then die "group id $CORE_ACCOUNT_ID is taken"; fi
note "user exists: $have_user, group exists: $have_group, id $CORE_ACCOUNT_ID"

step "rpcauth line"
rpcauth=""
if [ -f "$RPCAUTH_LINE_FILE" ]; then
  rpcauth="$(/usr/bin/head -1 "$RPCAUTH_LINE_FILE")"
  echo "$rpcauth" | /usr/bin/grep -qE "^rpcauth=$RPC_USER:[0-9a-f]{32}\\\$[0-9a-f]{64}\$" || die "$RPCAUTH_LINE_FILE is not a well-formed rpcauth line for the login $RPC_USER"
  note "ok (login $RPC_USER)"
else
  note "none yet ($RPCAUTH_LINE_FILE): the node will accept the cookie login only until make_rpc_login.sh has run"
fi

step "sandbox profile"
if [ "$MODE" = dry ]; then
  echo "? requires: the rendered bitcoind.sb loads (sandbox-exec -f bitcoind.sb ... /usr/bin/true)"
else
  PROFILE_CHECK="$(work_dir bitcoind-sb-check)/bitcoind.sb"
  render "$HERE/templates/bitcoind.sb.in" > "$PROFILE_CHECK"
  /usr/bin/sandbox-exec -f "$PROFILE_CHECK" -D DATADIR=/var/empty -D MOUNT=/var/empty -D BITCOIND=/usr/bin/true /usr/bin/true \
    || die "the sandbox profile does not load"
  note "ok"
fi

if [ "$MODE" = check ]; then echo "check only: nothing was changed"; exit 0; fi
if [ "$MODE" = install ]; then BUILD="$(work_dir bitcoin-node-build)"; fi

step "create the service account"
make_account "$CORE_ACCOUNT" "$CORE_ACCOUNT_ID" "Bitcoin Core daemon"
if [ "$MODE" = install ]; then /usr/bin/id "$CORE_ACCOUNT"; fi

step "install the programs (root-owned)"
run /usr/bin/install -d -o root -g wheel -m 755 "$PREFIX" "$PREFIX/$CORE_VERSION" "$PREFIX/$CORE_VERSION/bin"
run /usr/bin/install -o root -g wheel -m 755 "$BIN/bitcoind" "$BIN/bitcoin-cli" "$PREFIX/$CORE_VERSION/bin/"
run /bin/ln -sfn "$CORE_VERSION" "$PREFIX/current"
wrapper="$(rendered bitcoind-guarded)"
run /usr/bin/install -o root -g wheel -m 755 "$wrapper" "$PREFIX/bitcoind-guarded"
need "the installed bitcoind passes signature verification" /usr/bin/codesign --verify --strict "$PREFIX/$CORE_VERSION/bin/bitcoind"

step "install the config and the sandbox profile (root-owned, readable by $CORE_ACCOUNT)"
conf="$(rendered bitcoin.conf)"
profile="$(rendered bitcoind.sb)"
run /usr/bin/install -d -o root -g wheel -m 755 "$(dirname "$ETC")"
run /usr/bin/install -d -o root -g "$CORE_ACCOUNT" -m 750 "$ETC"
run /usr/bin/install -o root -g "$CORE_ACCOUNT" -m 640 "$conf" "$ETC/bitcoin.conf"
run /usr/bin/install -o root -g "$CORE_ACCOUNT" -m 640 "$profile" "$ETC/bitcoind.sb"
# rpcauth.conf: this login's line is replaced, every other line is kept (a service installed
# later appends a login of its own, and a second run of this script must not drop it)
{
  if [ -f "$ETC/rpcauth.conf" ]; then
    /usr/bin/grep -v -e "^rpcauth=$RPC_USER:" -e "^# RPC login of $RPC_USER:" -e "^# no login yet for $RPC_USER:" "$ETC/rpcauth.conf" || true
  fi
  if [ -n "$rpcauth" ]; then
    printf '# RPC login of %s: a salted hash, not the password\n%s\n' "$RPC_USER" "$rpcauth"
  else
    printf '# no login yet for %s: run make_rpc_login.sh, then install again\n' "$RPC_USER"
  fi
} | write_file "$ETC/rpcauth.conf" root "$CORE_ACCOUNT" 640 secret
if [ ! -e "$CORE_PLIST" ]; then
  printf 'While this file exists the node starts with its network switched off\n' | write_file "$ETC/OFFLINE" root "$CORE_ACCOUNT" 640
fi

step "log folder"
run /usr/bin/install -d -o "$CORE_ACCOUNT" -g "$CORE_ACCOUNT" -m 755 "$CORE_LOGDIR"

step "done"
if [ "$MODE" = dry ]; then echo "dry run: nothing was changed"; exit 0; fi
# no `bitcoind -version` here: without -datadir it creates the default data folder in the caller's home
/bin/ls -l "$PREFIX" "$PREFIX/current/bin" "$ETC"
if [ -e "$CORE_PLIST" ]; then
  # a second run, or a new version: the daemon exists and a running node keeps what it started with
  cat <<EOF
The daemon was already installed and was not touched. A running node keeps the programs and the
config it started with until its next start:
  sudo bash nodectl.sh stop
  sudo bash nodectl.sh start
A new version of the program needs Full Disk Access again, for this path:
    $PREFIX/$CORE_VERSION/bin/bitcoind
EOF
  exit 0
fi
cat <<EOF
Nothing was started and no LaunchDaemon is installed.
Next:
  1. Give this one program Full Disk Access (System Settings, Privacy & Security, Full Disk Access,
     add with "+", press Cmd-Shift-G and paste the path):
         $PREFIX/$CORE_VERSION/bin/bitcoind
     macOS ties the grant to the exact program, so a later version needs it again.
  2. Prepare the data directory:  sudo bash nodectl.sh prepare
EOF
