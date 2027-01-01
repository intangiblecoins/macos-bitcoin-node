#!/bin/bash
# nodectl.sh: the root-only steps that take the data directory live and run the node
#
#   sudo bash nodectl.sh <step>              (add --dry-run before the step to only print it)
#
#   prepare        create the data folder on the volume, owned by you. In copy mode it is empty and
#                  ready for seed_datadir.py; in download mode it gets its PREPARED marker
#   start-offline  hand the folder to the service account, install the LaunchDaemon and start the
#                  node with its network OFF (first start: Core checks the data, nothing is downloaded)
#   go-online      clean stop, set the OFFLINE marker aside, start with the network on
#   go-offline     clean stop, put the OFFLINE marker back, start with the network off
#   install-config install the rendered bitcoin.conf (keeps the old one as .bak-<time>), clean restart
#   install-sandbox  install the sandbox profile and the current wrapper, clean stop, start again
#                  (the network setting is left as it is)
#   remove-sandbox set the sandbox profile aside, leave a NO_SANDBOX marker, clean stop, start again
#   stop           clean stop (the daemon stays installed; it starts again at boot or with "start")
#   start          start a stopped daemon
#   status         what is installed and running (no sudo needed)
#
# It never deletes anything, never creates block data and never starts a node on a folder that is
# not prepared: the wrapper bitcoind-guarded enforces that again at every start
set -euo pipefail
if [ "${1:-}" = "--dry-run" ]; then export DRY_RUN=1; shift; fi
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
load_settings
STEP="${1:-}"
case "$STEP" in
  prepare|start-offline|go-online|go-offline|install-config|install-sandbox|remove-sandbox|stop|start)
    need_root; require_volume
    if [ "$DRY_RUN" != 1 ]; then BUILD="$(work_dir bitcoin-node-build)"; fi ;;
  status) require_volume ;;
  *) /usr/bin/sed -n '2,21p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; exit 2 ;;
esac

node_pid() { /usr/bin/pgrep -x -u "$CORE_ACCOUNT" bitcoind 2>/dev/null || true; }
any_bitcoind() { /usr/bin/pgrep -x bitcoind 2>/dev/null || true; }
is_seeded() { local f; for f in $REQUIRED_FILES; do [ -e "$DATADIR/$f" ] || return 1; done; }
as_account() { /usr/bin/sudo -u "$CORE_ACCOUNT" "$@"; }
restart_note() { if [ "$DRY_RUN" != 1 ]; then sleep 20; show_status; fi; }

show_status() {
  echo "data folder : $DATADIR  ($(/usr/bin/stat -f '%Su:%Sg %Sp' "$DATADIR" 2>/dev/null || echo absent))"
  if is_seeded 2>/dev/null; then echo "prepared    : yes ($REQUIRED_FILES)"; else echo "prepared    : no, or not readable by $(/usr/bin/id -un)"; fi
  if [ -e "$CORE_PLIST" ]; then echo "daemon file : installed"; else echo "daemon file : not installed"; fi
  if daemon_loaded "$CORE_LABEL"; then
    /bin/launchctl print "system/$CORE_LABEL" | /usr/bin/grep -E $'^\t(state|pid|last exit code|runs) =' | /usr/bin/sed 's/^[[:space:]]*/launchd     : /' || true
  else
    echo "launchd     : not loaded"
  fi
  local pid; pid="$(node_pid)"
  if [ -n "$pid" ]; then echo "bitcoind    : running, pid $pid"; else echo "bitcoind    : not running"; fi
  echo "listeners   :"
  /usr/sbin/netstat -an -p tcp | /usr/bin/awk -v ports="$RPC_PORT 8333 ${ZMQ_RAWBLOCK_PORT:-} ${ZMQ_RAWTX_PORT:-} ${ZMQ_HASHBLOCK_PORT:-}" \
    'BEGIN {n = split(ports, p, " "); for (i = 1; i <= n; i++) want[p[i]] = 1}
     $NF == "LISTEN" {k = split($4, a, "."); if (a[k] in want) print "   " $4}'
  if [ "$(/usr/bin/id -u)" = "0" ]; then
    if [ -e "$ETC/OFFLINE" ]; then echo "network     : OFF at next start (OFFLINE marker present)"; else echo "network     : ON at next start"; fi
    if [ -e "$ETC/bitcoind.sb" ]; then echo "sandbox     : profile installed"; else echo "sandbox     : NO profile ($( [ -e "$ETC/NO_SANDBOX" ] && echo 'NO_SANDBOX marker present' || echo 'and no marker: the node will refuse to start'))"; fi
  fi
  if [ -r "$CORE_LOG" ]; then echo "--- last log lines"; /usr/bin/tail -n 12 "$CORE_LOG"; fi
}

case "$STEP" in
  prepare)
    owner="${SUDO_USER:-}"
    if [ "$DRY_RUN" = 1 ]; then owner="${owner:-$(/usr/bin/id -un)}"; fi
    [ -n "$owner" ] && [ "$owner" != "root" ] || die "run with sudo from your own account, not as root"
    need "$DATADIR does not exist yet" /bin/test ! -e "$DATADIR"
    run /usr/bin/install -d -o "$owner" -g staff -m 755 "$DATADIR"
    run /usr/bin/touch "$DATADIR/.metadata_never_index"
    run /usr/sbin/chown "$owner":staff "$DATADIR/.metadata_never_index"
    if [ "$SEED_MODE" = download ]; then
      printf 'Data folder of the Bitcoin Core service; the node downloads the chain into it\n' | write_file "$DATADIR/PREPARED" "$owner" staff 644
      echo "created $DATADIR with its PREPARED marker. Next: sudo bash nodectl.sh start-offline"
    else
      echo "created $DATADIR, owned by $owner, empty and ready for the seeding copy (seed_datadir.py)"
    fi
    ;;

  start-offline)
    need "the $CORE_ACCOUNT account exists (run install.sh first)" account_exists "$CORE_ACCOUNT"
    if [ "$ALLOW_OTHER_BITCOIND" = 1 ]; then
      need "no bitcoind of the account $CORE_ACCOUNT is running" /bin/test -z "$(node_pid)"
      if [ "$DRY_RUN" != 1 ] && [ -n "$(any_bitcoind)" ]; then
        note "another bitcoind is running (pid $(any_bitcoind | /usr/bin/tr '\n' ' ')); allowed by ALLOW_OTHER_BITCOIND=1"
      fi
    else
      need "no bitcoind is running (ALLOW_OTHER_BITCOIND=1 in the settings allows a second node on this Mac)" /bin/test -z "$(any_bitcoind)"
    fi
    if daemon_loaded "$CORE_LABEL"; then die "the daemon is already loaded; use start / go-online / status"; fi
    need "the data folder is prepared: $DATADIR holds $REQUIRED_FILES" is_seeded
    if [ "$DRY_RUN" != 1 ] && [ "$SEED_MODE" = copy ] && [ "$TXINDEX" = 1 ] && [ ! -e "$DATADIR/indexes/txindex/CURRENT" ]; then
      echo "note: no indexes/txindex in the data folder; the node will build the transaction index itself (hours)"
    fi
    need "bitcoind is installed under $PREFIX" /bin/test -x "$PREFIX/current/bin/bitcoind"
    need "the config in $ETC is complete" /bin/test -f "$ETC/bitcoin.conf" -a -f "$ETC/rpcauth.conf"
    need "the sandbox profile or the NO_SANDBOX marker is in $ETC" /bin/test -f "$ETC/bitcoind.sb" -o -e "$ETC/NO_SANDBOX"
    plist="$(rendered "$CORE_LABEL.plist")"
    wrapper="$(rendered bitcoind-guarded)"
    need "the rendered plist parses" /usr/bin/plutil -lint "$plist"

    if [ "$DRY_RUN" = 1 ] || [ ! -e "$ETC/OFFLINE" ]; then
      printf 'While this file exists the node starts with its network switched off\n' | write_file "$ETC/OFFLINE" root "$CORE_ACCOUNT" 640
    fi
    echo "handing $DATADIR to $CORE_ACCOUNT"
    run /usr/sbin/chown -R "$CORE_ACCOUNT":"$CORE_ACCOUNT" "$DATADIR"
    run /bin/chmod 750 "$DATADIR"
    need "$CORE_ACCOUNT can read the data folder" as_account /bin/test -r "$DATADIR/$(echo "$REQUIRED_FILES" | /usr/bin/awk '{print $1}')"
    need "$CORE_ACCOUNT can write the data folder" as_account /bin/test -w "$DATADIR"

    run /usr/bin/install -o root -g wheel -m 755 "$wrapper" "$PREFIX/bitcoind-guarded"
    run /usr/bin/install -o root -g wheel -m 644 "$plist" "$CORE_PLIST"
    run /bin/launchctl bootstrap system "$CORE_PLIST"
    echo "daemon installed and started with the network OFF; give it a minute to load the block index"
    restart_note
    ;;

  go-online)
    need "the daemon is installed (run start-offline first)" daemon_loaded "$CORE_LABEL"
    stop_clean "$CORE_LABEL" "$(node_pid)"
    if [ "$DRY_RUN" = 1 ] || [ -e "$ETC/OFFLINE" ]; then run /bin/mv -f "$ETC/OFFLINE" "$ETC/OFFLINE.disabled"; fi
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    echo "started with the network ON"
    restart_note
    ;;

  go-offline)
    need "the daemon is installed" daemon_loaded "$CORE_LABEL"
    stop_clean "$CORE_LABEL" "$(node_pid)"
    if [ -e "$ETC/OFFLINE.disabled" ]; then run /bin/mv -f "$ETC/OFFLINE.disabled" "$ETC/OFFLINE"; else run /usr/bin/touch "$ETC/OFFLINE"; fi
    run /usr/sbin/chown root:"$CORE_ACCOUNT" "$ETC/OFFLINE"
    run /bin/chmod 640 "$ETC/OFFLINE"
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    echo "started with the network OFF"
    restart_note
    ;;

  install-config)
    # Install the rendered bitcoin.conf (the old one is kept beside it) and restart the node cleanly
    need "the daemon is installed (run start-offline first)" daemon_loaded "$CORE_LABEL"
    conf="$(rendered bitcoin.conf)"
    need "the rendered bitcoin.conf has the $RPC_USER whitelist" /usr/bin/grep -q "^rpcwhitelist=$RPC_USER:" "$conf"
    need "the rendered bitcoin.conf includes rpcauth.conf" /usr/bin/grep -q "^includeconf=$ETC/rpcauth.conf" "$conf"
    ts="$(stamp)"
    run /bin/cp -p "$ETC/bitcoin.conf" "$ETC/bitcoin.conf.bak-$ts"
    stop_clean "$CORE_LABEL" "$(node_pid)"
    run /usr/bin/install -o root -g "$CORE_ACCOUNT" -m 640 "$conf" "$ETC/bitcoin.conf"
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    echo "config installed (previous one: $ETC/bitcoin.conf.bak-$ts) and the node restarted"
    restart_note
    ;;

  install-sandbox)
    need "the daemon is installed (run start-offline first)" daemon_loaded "$CORE_LABEL"
    profile="$(rendered bitcoind.sb)"
    wrapper="$(rendered bitcoind-guarded)"
    # Prove the profile parses before the node depends on it
    need "the sandbox profile loads" /usr/bin/sandbox-exec -f "$profile" -D "DATADIR=$DATADIR" -D "MOUNT=$MOUNT_POINT" -D BITCOIND=/usr/bin/true /usr/bin/true
    stop_clean "$CORE_LABEL" "$(node_pid)"
    run /usr/bin/install -o root -g "$CORE_ACCOUNT" -m 640 "$profile" "$ETC/bitcoind.sb"
    if [ "$DRY_RUN" = 1 ] || [ -e "$ETC/NO_SANDBOX" ]; then run /bin/mv -f "$ETC/NO_SANDBOX" "$ETC/NO_SANDBOX.disabled"; fi
    run /usr/bin/install -o root -g wheel -m 755 "$wrapper" "$PREFIX/bitcoind-guarded"
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    echo "started inside the sandbox"
    restart_note
    ;;

  remove-sandbox)
    need "the daemon is installed" daemon_loaded "$CORE_LABEL"
    need "a sandbox profile is installed" /bin/test -e "$ETC/bitcoind.sb"
    stop_clean "$CORE_LABEL" "$(node_pid)"
    run /bin/mv -f "$ETC/bitcoind.sb" "$ETC/bitcoind.sb.disabled"
    printf 'While this file exists the node may start without its sandbox profile\n' | write_file "$ETC/NO_SANDBOX" root "$CORE_ACCOUNT" 640
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    echo "started WITHOUT the sandbox"
    restart_note
    ;;

  stop)
    need "the daemon is installed" daemon_loaded "$CORE_LABEL"
    stop_clean "$CORE_LABEL" "$(node_pid)"
    ;;

  start)
    need "the daemon is installed (run start-offline first)" daemon_loaded "$CORE_LABEL"
    need "bitcoind is not running already" /bin/test -z "$(node_pid)"
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    restart_note
    ;;

  status)
    show_status
    ;;
esac
