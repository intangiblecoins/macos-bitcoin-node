#!/bin/bash
# install_fulcrum.sh: put Fulcrum (an Electrum server) beside the guarded Bitcoin Core
#
#   sudo bash install_fulcrum.sh install       everything below, then start Fulcrum
#   sudo bash install_fulcrum.sh reconfigure   install the rendered fulcrum.conf again with the login
#                                              it already has (after a settings change such as
#                                              FULCRUM_DB_MEM_MB), clean restart
#   sudo bash install_fulcrum.sh refresh       reinstall the wrapper and the sandbox profile; restarts nothing
#   sudo bash install_fulcrum.sh stop | start
#        bash install_fulcrum.sh status        (no sudo needed)
#   Add --dry-run before the step to print every command and change nothing.
#
# `install` does, in this order, and is safe to run again (it keeps the login and data it already made):
#   1. checks the staged program against the SHA-256 in the settings
#   2. creates the hidden service account: no shell, no home, no password
#   3. installs the program, the wrapper and the sandbox profile under FULCRUM_PREFIX
#   4. makes one restricted RPC login (random password, never shown): the rpcauth line goes into the
#      node's rpcauth.conf, the password into the service's own root-owned config
#   5. installs the node's rendered bitcoin.conf (it carries Fulcrum's whitelist)
#   6. creates the service's data folder on the volume, owned by its account
#   7. restarts Bitcoin Core cleanly (about a minute)
#   8. installs the LaunchDaemon and starts Fulcrum
# It never deletes anything: a replaced config is kept beside the new one with a .bak-<time> suffix.
# Requires FULCRUM_ENABLE=1 in the settings and an installed, running node (install.sh, nodectl.sh).
set -euo pipefail
if [ "${1:-}" = "--dry-run" ]; then export DRY_RUN=1; shift; fi
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../../lib/common.sh
. "$HERE/../../lib/common.sh"
load_settings
[ "$FULCRUM_ENABLE" = 1 ] || die "FULCRUM_ENABLE is not 1 in $NODE_CONF"
STEP="${1:-}"
case "$STEP" in
  install|reconfigure|refresh|stop|start)
    need_root; require_volume
    if [ "$DRY_RUN" != 1 ]; then BUILD="$(work_dir bitcoin-node-build)"; fi ;;
  status) require_volume ;;
  *) /usr/bin/sed -n '2,24p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; exit 2 ;;
esac
SVC_DATA="$MOUNT_POINT/$FULCRUM_DATADIR_NAME"
PROGRAM="$FULCRUM_PREFIX/fulcrum/bin/Fulcrum"

svc_pid() { /usr/bin/pgrep -u "$FULCRUM_ACCOUNT" -f "$FULCRUM_PREFIX/fulcrum/bin/" 2>/dev/null | /usr/bin/head -1 || true; }
core_pid() { /usr/bin/pgrep -x -u "$CORE_ACCOUNT" bitcoind 2>/dev/null || true; }
as_account() { /usr/bin/sudo -u "$FULCRUM_ACCOUNT" "$@"; }
profile_loads() {
  /usr/bin/sandbox-exec -f "$1" -D DATADIR=/var/empty -D MOUNT=/var/empty -D PROGRAM=/usr/bin/true -D ETCDIR=/var/empty \
    -D BLOCKS=/var/empty/none -D COREDIR=/var/empty/none /usr/bin/true
}
staged_program_matches() { [ "$(sha256_of "$FULCRUM_STAGE/bin/Fulcrum")" = "$FULCRUM_SHA256" ]; }
installed_program_matches() { [ "$(sha256_of "$PROGRAM")" = "$FULCRUM_SHA256" ]; }

# rpcauth line for Bitcoin Core: rpcauth=<user>:<salt>$<HMAC-SHA256(key = salt, message = password)>
rpcauth_line() {   # user password
  local salt hmac
  salt="$(/usr/bin/openssl rand -hex 16)"
  hmac="$(printf '%s' "$2" | /usr/bin/openssl dgst -sha256 -hmac "$salt" | /usr/bin/awk '{print $NF}')"
  printf 'rpcauth=%s:%s$%s\n' "$1" "$salt" "$hmac"
}

# The service's config (with the password) and the node's rpcauth line. An existing pair is kept
make_login() {
  local have_auth=0 have_conf=0 pw tpl
  run /usr/bin/install -d -o root -g wheel -m 755 "$(dirname "$FULCRUM_ETC")"
  run /usr/bin/install -d -o root -g "$FULCRUM_ACCOUNT" -m 750 "$FULCRUM_ETC"
  if [ "$DRY_RUN" = 1 ]; then
    echo "? would keep an existing login; otherwise: a random password into $FULCRUM_ETC/fulcrum.conf and its rpcauth line appended to $ETC/rpcauth.conf"
    return 0
  fi
  if /usr/bin/grep -q "^rpcauth=$FULCRUM_RPC_USER:" "$ETC/rpcauth.conf"; then have_auth=1; fi
  if [ -s "$FULCRUM_ETC/fulcrum.conf" ]; then have_conf=1; fi
  if [ "$have_auth" = 1 ] && [ "$have_conf" = 1 ]; then echo "login for $FULCRUM_RPC_USER exists, kept"; return 0; fi
  [ "$have_auth" = 0 ] || die "rpcauth.conf already has a $FULCRUM_RPC_USER login but $FULCRUM_ETC has no password for it; remove that line by hand first"
  [ "$have_conf" = 0 ] || die "$FULCRUM_ETC/fulcrum.conf exists but rpcauth.conf has no $FULCRUM_RPC_USER login; move that config aside by hand first"
  pw="$(/usr/bin/openssl rand -hex 32)"
  tpl="$(rendered fulcrum.conf.template)"
  /usr/bin/sed "s|@RPCPASSWORD@|$pw|" "$tpl" | write_file "$FULCRUM_ETC/fulcrum.conf" root "$FULCRUM_ACCOUNT" 640 secret
  { /bin/cat "$ETC/rpcauth.conf"; rpcauth_line "$FULCRUM_RPC_USER" "$pw"; } | write_file "$ETC/rpcauth.conf" root "$CORE_ACCOUNT" 640 secret
  echo "made the $FULCRUM_RPC_USER login"
}

show_status() {
  local pid; pid="$(svc_pid)"
  printf 'fulcrum   : account %s, daemon %s, %s, data %s\n' \
    "$(account_exists "$FULCRUM_ACCOUNT" && echo yes || echo NO)" \
    "$(daemon_loaded "$FULCRUM_LABEL" && echo loaded || echo 'not loaded')" \
    "$( [ -n "$pid" ] && echo "running pid $pid" || echo 'not running')" \
    "$(/usr/bin/stat -f '%Su %Sp' "$SVC_DATA" 2>/dev/null || echo absent)"
  if [ -r "$FULCRUM_LOG" ]; then /usr/bin/tail -n 4 "$FULCRUM_LOG" | /usr/bin/cut -c1-170 | /usr/bin/sed 's/^/           /'; fi
  echo "listeners :"
  /usr/sbin/netstat -an -p tcp | /usr/bin/awk -v ports="$RPC_PORT $FULCRUM_TCP_PORT $FULCRUM_ADMIN_PORT $FULCRUM_STATS_PORT" \
    'BEGIN {n = split(ports, p, " "); for (i = 1; i <= n; i++) want[p[i]] = 1}
     $NF == "LISTEN" {k = split($4, a, "."); if (a[k] in want) print "   " $4}'
}

case "$STEP" in
  install)
    need "Bitcoin Core's daemon is installed" daemon_loaded "$CORE_LABEL"
    need "the staged Fulcrum at $FULCRUM_STAGE/bin/Fulcrum has the SHA-256 in the settings" staged_program_matches
    profile="$(rendered service.sb)"
    wrapper="$(rendered fulcrum-guarded)"
    plist="$(rendered "$FULCRUM_LABEL.plist")"
    conf="$(rendered bitcoin.conf)"
    need "service.sb loads" profile_loads "$profile"
    need "the rendered plist parses" /usr/bin/plutil -lint "$plist"
    need "the rendered bitcoin.conf carries Fulcrum's whitelist" /usr/bin/grep -q "^rpcwhitelist=$FULCRUM_RPC_USER:" "$conf"

    step "service account"
    make_account "$FULCRUM_ACCOUNT" "$FULCRUM_ACCOUNT_ID" "Fulcrum service"

    step "program, wrapper and sandbox profile (root-owned)"
    run /usr/bin/install -d -o root -g wheel -m 755 "$FULCRUM_PREFIX" "$FULCRUM_PREFIX/fulcrum" "$FULCRUM_PREFIX/fulcrum/bin"
    run /usr/bin/install -o root -g wheel -m 755 "$FULCRUM_STAGE/bin/Fulcrum" "$PROGRAM"
    if [ "$DRY_RUN" = 1 ] || [ -d "$FULCRUM_STAGE/Frameworks" ]; then
      run /usr/bin/rsync -a --delete "$FULCRUM_STAGE/Frameworks/" "$FULCRUM_PREFIX/fulcrum/Frameworks/"
      run /usr/sbin/chown -R root:wheel "$FULCRUM_PREFIX/fulcrum/Frameworks"
    fi
    run /usr/bin/install -o root -g wheel -m 755 "$wrapper" "$FULCRUM_PREFIX/fulcrum-guarded"
    run /usr/bin/install -o root -g wheel -m 644 "$profile" "$FULCRUM_PREFIX/service.sb"
    need "the installed program matches the staged one" installed_program_matches
    run /usr/bin/install -d -o "$FULCRUM_ACCOUNT" -g "$FULCRUM_ACCOUNT" -m 755 "$FULCRUM_LOGDIR"

    step "RPC login"
    make_login

    step "the node's config"
    ts="$(stamp)"
    run /bin/cp -p "$ETC/bitcoin.conf" "$ETC/bitcoin.conf.bak-$ts"
    run /usr/bin/install -o root -g "$CORE_ACCOUNT" -m 640 "$conf" "$ETC/bitcoin.conf"

    step "data folder"
    if [ "$DRY_RUN" = 1 ] || [ ! -d "$SVC_DATA" ]; then run /usr/bin/install -d -o "$FULCRUM_ACCOUNT" -g "$FULCRUM_ACCOUNT" -m 750 "$SVC_DATA"; fi
    run /usr/bin/install -d -o "$FULCRUM_ACCOUNT" -g "$FULCRUM_ACCOUNT" -m 750 "$SVC_DATA/db"
    if [ "$DRY_RUN" = 1 ] || [ ! -e "$SVC_DATA/SERVICE_DATA" ]; then
      printf 'Data folder of the Fulcrum service\n' | write_file "$SVC_DATA/SERVICE_DATA" "$FULCRUM_ACCOUNT" "$FULCRUM_ACCOUNT" 644
    fi
    run /usr/bin/touch "$SVC_DATA/.metadata_never_index"
    run /usr/sbin/chown "$FULCRUM_ACCOUNT":"$FULCRUM_ACCOUNT" "$SVC_DATA" "$SVC_DATA/.metadata_never_index"
    need "$FULCRUM_ACCOUNT can write $SVC_DATA/db" as_account /bin/test -w "$SVC_DATA/db"
    if [ "$DRY_RUN" != 1 ] && as_account /bin/test -r "$MOUNT_POINT/$DATADIR_NAME/chainstate/CURRENT"; then
      die "$FULCRUM_ACCOUNT can read the node's chainstate; the data folder's mode is too open"
    fi

    step "restart Bitcoin Core with the new login"
    stop_clean "$CORE_LABEL" "$(core_pid)"
    run /bin/launchctl kickstart "system/$CORE_LABEL"
    wait_for_port "$RPC_PORT" 60 2 || die "Bitcoin Core's RPC port did not come back within 2 minutes: read $CORE_LOG (the previous config is $ETC/bitcoin.conf.bak-$ts)"

    step "LaunchDaemon"
    run /usr/bin/install -o root -g wheel -m 644 "$plist" "$FULCRUM_PLIST"
    if ! daemon_loaded "$FULCRUM_LABEL"; then run /bin/launchctl bootstrap system "$FULCRUM_PLIST"; fi
    echo
    echo "Installed and started. macOS will refuse the program the external volume until it has Full Disk Access:"
    echo "   $PROGRAM"
    echo "launchd tries again every 60 s, so no second sudo is needed after the grant."
    if [ "$DRY_RUN" != 1 ]; then sleep 15; show_status; fi
    ;;

  reconfigure)
    conf_installed="$FULCRUM_ETC/fulcrum.conf"
    need "$conf_installed exists (run install first)" /bin/test -s "$conf_installed"
    need "$FULCRUM_LABEL is loaded" daemon_loaded "$FULCRUM_LABEL"
    tpl="$(rendered fulcrum.conf.template)"
    ts="$(stamp)"
    run /bin/cp -p "$conf_installed" "$conf_installed.bak-$ts"
    if [ "$DRY_RUN" = 1 ]; then
      echo "+ write $conf_installed (root:$FULCRUM_ACCOUNT, mode 640): the rendered config with the password line of the installed one"
    else
      pwline="$(/usr/bin/grep '^rpcpassword = ' "$conf_installed" | /usr/bin/head -1)"
      [ -n "$pwline" ] || die "no rpcpassword line in $conf_installed"
      /usr/bin/awk -v pw="$pwline" '/^rpcpassword = /{print pw; next} {print}' "$tpl" | write_file "$conf_installed" root "$FULCRUM_ACCOUNT" 640 secret
      # the login must be untouched: the same rpcpassword line as the backup
      [ "$(/usr/bin/grep '^rpcpassword' "$conf_installed" | /usr/bin/shasum -a 256)" = "$(/usr/bin/grep '^rpcpassword' "$conf_installed.bak-$ts" | /usr/bin/shasum -a 256)" ] \
        || die "the login line changed; previous file: $conf_installed.bak-$ts"
    fi
    stop_clean "$FULCRUM_LABEL" "$(svc_pid)"
    run /bin/launchctl kickstart "system/$FULCRUM_LABEL"
    echo "Fulcrum restarted; waiting for its Electrum port (it checks its database first)"
    if wait_for_port "$FULCRUM_TCP_PORT" 180 5; then echo "Fulcrum is serving again on 127.0.0.1:$FULCRUM_TCP_PORT"
    else echo "NOT serving after 15 minutes: read $FULCRUM_LOG"; fi
    if [ "$DRY_RUN" != 1 ]; then show_status; fi
    ;;

  refresh)
    # Reinstall the wrapper and the sandbox profile. Restarts nothing: a running service picks
    # the files up at its next start
    profile="$(rendered service.sb)"
    wrapper="$(rendered fulcrum-guarded)"
    need "service.sb loads" profile_loads "$profile"
    need "fulcrum-guarded parses" /bin/bash -n "$wrapper"
    run /usr/bin/install -o root -g wheel -m 755 "$wrapper" "$FULCRUM_PREFIX/fulcrum-guarded"
    run /usr/bin/install -o root -g wheel -m 644 "$profile" "$FULCRUM_PREFIX/service.sb"
    echo "wrapper and sandbox profile refreshed"
    ;;

  stop)
    need "$FULCRUM_LABEL is loaded" daemon_loaded "$FULCRUM_LABEL"
    stop_clean "$FULCRUM_LABEL" "$(svc_pid)"
    ;;

  start)
    need "$FULCRUM_LABEL is loaded (run install)" daemon_loaded "$FULCRUM_LABEL"
    run /bin/launchctl kickstart "system/$FULCRUM_LABEL"
    if [ "$DRY_RUN" != 1 ]; then sleep 15; show_status; fi
    ;;

  status)
    show_status
    ;;
esac
