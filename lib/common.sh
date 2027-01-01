#!/bin/bash
# lib/common.sh: settings, validation, template rendering and the helpers every script shares.
# Sourced, never run. Written for the bash 3.2 that ships with macOS.

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRY_RUN="${DRY_RUN:-0}"

die() { echo "STOP: $*" >&2; exit 1; }
step() { echo "== $*"; }
note() { echo "   $*"; }
stamp() { /bin/date +%Y%m%d-%H%M%S; }
sha256_of() { /usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}'; }

# The home folder of the person at the keyboard, also under sudo
_invoker="${SUDO_USER:-$(/usr/bin/id -un)}"
[[ "$_invoker" =~ ^[A-Za-z0-9._-]+$ ]] || die "unexpected user name '$_invoker'"
USER_HOME="$(eval echo "~$_invoker")"

# Scratch folders of the scripts themselves (the unpacked tarball, rendered files on their way to
# being installed). /private/tmp is cleared at reboot; nothing here deletes files.
WORK_TMP="${NODE_KIT_TMP:-/private/tmp}"
work_dir() { /usr/bin/mktemp -d "$WORK_TMP/$1.XXXXXX"; }

# Every command that changes the machine goes through run. It is printed first. In a dry run it
# is only printed.
run() {
  printf '+'; printf ' %q' "$@"; printf '\n'
  if [ "$DRY_RUN" = 1 ]; then return 0; fi
  "$@"
}

# write_file DEST OWNER GROUP MODE [secret]: the content comes on stdin. The file is written
# beside its destination with a closed mode, given its owner and mode, then moved into place.
write_file() {
  local dest="$1" owner="$2" group="$3" mode="$4" secret="${5:-}"
  echo "+ write $dest ($owner:$group, mode $mode)"
  if [ "$DRY_RUN" = 1 ]; then
    if [ -n "$secret" ]; then /bin/cat >/dev/null; echo "    (the content holds a login and is not printed)"
    else /usr/bin/sed 's/^/    | /'; fi
    return 0
  fi
  ( umask 077; /bin/cat > "$dest.new" ) || die "cannot write $dest.new"
  /usr/sbin/chown "$owner:$group" "$dest.new" && /bin/chmod "$mode" "$dest.new" || die "cannot set owner or mode on $dest.new"
  /bin/mv -f "$dest.new" "$dest"
}

# need "what must hold" command...: a precondition. In a dry run it is printed and not tested,
# because the machine may not be set up yet.
need() {
  local what="$1"; shift
  if [ "$DRY_RUN" = 1 ]; then echo "? requires: $what"; return 0; fi
  "$@" || die "$what"
}

need_root() {
  if [ "$DRY_RUN" = 1 ]; then return 0; fi
  [ "$(/usr/bin/id -u)" = "0" ] || die "run this step with sudo (or add --dry-run to see what it would do)"
}

# ---------------------------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------------------------
_shape() {   # NAME REGEX WHAT
  local name="$1" value="${!1:-}"
  case "$value" in *REPLACE-WITH-*)
    if [ "$DRY_RUN" = 1 ]; then echo "settings: $name still holds a placeholder (accepted in a dry run only)" >&2; return 0; fi
    echo "settings: $name still holds a placeholder" >&2; _bad=1; return 0 ;;
  esac
  [[ "$value" =~ $2 ]] || { echo "settings: $name='$value' is not $3" >&2; _bad=1; }
}

validate_settings() {
  _bad=0
  local path_re='^/[^|&"$`\\]*$' name_re='^[A-Za-z0-9._-]+$' num_re='^[0-9]+$' flag_re='^[01]$'
  local acct_re='^_[a-z][a-z0-9_]*$' list_re='^[a-z]+(,[a-z]+)*$'
  _shape VOLUME_UUID '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$' "a volume UUID"
  _shape DATADIR_NAME "$name_re" "a plain folder name"
  _shape SEED_MODE '^(copy|download)$' "copy or download"
  _shape SEED_REQUIRED_FILES '^[A-Za-z0-9._/-]+( [A-Za-z0-9._/-]+)*$' "a space-separated list of relative paths"
  _shape LABEL_PREFIX '^[A-Za-z0-9][A-Za-z0-9.-]*$' "a launchd label prefix"
  _shape LOG_ROOT "$path_re" "an absolute path"
  _shape CORE_VERSION '^[0-9]+\.[0-9]+(\.[0-9]+)?$' "a version such as 32.1"
  _shape CORE_TARBALL "$path_re" "an absolute path"
  _shape CORE_TARBALL_SHA256 '^[0-9a-f]{64}$' "a lower-case SHA-256"
  _shape CORE_SIGNING_TEAM '^[A-Z0-9]{10}$' "a ten-character team identifier"
  _shape CORE_ACCOUNT "$acct_re" "an account name that starts with an underscore"
  _shape CORE_ACCOUNT_ID "$num_re" "a number"
  _shape PREFIX "$path_re" "an absolute path"
  _shape ETC "$path_re" "an absolute path"
  _shape RPC_PORT "$num_re" "a port number"
  _shape RPC_USER '^[a-z][a-z0-9_-]*$' "a lower-case login name"
  _shape RPC_WHITELIST "$list_re" "a comma-separated list of RPC method names"
  _shape RPC_THREADS "$num_re" "a number"
  _shape RPC_WORK_QUEUE "$num_re" "a number"
  _shape RPC_SERVER_TIMEOUT "$num_re" "a number"
  _shape RPC_MAX_CONNECTIONS "$num_re" "a number"
  _shape LOGIN_DIR "$path_re" "an absolute path"
  _shape ZMQ_ENABLE "$flag_re" "0 or 1"
  if [ "${ZMQ_ENABLE:-0}" = 1 ]; then
    _shape ZMQ_RAWBLOCK_PORT "$num_re" "a port number"
    _shape ZMQ_RAWTX_PORT "$num_re" "a port number"
    _shape ZMQ_HASHBLOCK_PORT "$num_re" "a port number"
  fi
  _shape TXINDEX "$flag_re" "0 or 1"
  _shape DBCACHE_MB "$num_re" "a number"
  _shape MAX_UPLOAD_TARGET '^[0-9]+[MG]?$' "a size such as 1000M"
  _shape ALLOW_OTHER_BITCOIND "$flag_re" "0 or 1"
  _shape FULCRUM_ENABLE "$flag_re" "0 or 1"
  if [ -n "${EXTRA_CONF:-}" ] && [ ! -r "$EXTRA_CONF" ]; then echo "settings: EXTRA_CONF='$EXTRA_CONF' is not a readable file" >&2; _bad=1; fi
  if [ "${FULCRUM_ENABLE:-0}" = 1 ]; then
    _shape FULCRUM_ACCOUNT "$acct_re" "an account name that starts with an underscore"
    _shape FULCRUM_ACCOUNT_ID "$num_re" "a number"
    _shape FULCRUM_PREFIX "$path_re" "an absolute path"
    _shape FULCRUM_ETC "$path_re" "an absolute path"
    _shape FULCRUM_STAGE "$path_re" "an absolute path"
    _shape FULCRUM_SHA256 '^[0-9a-f]{64}$' "a lower-case SHA-256"
    _shape FULCRUM_DATADIR_NAME "$name_re" "a plain folder name"
    _shape FULCRUM_RPC_USER '^[a-z][a-z0-9_-]*$' "a lower-case login name"
    _shape FULCRUM_RPC_WHITELIST "$list_re" "a comma-separated list of RPC method names"
    _shape FULCRUM_TCP_PORT "$num_re" "a port number"
    _shape FULCRUM_ADMIN_PORT "$num_re" "a port number"
    _shape FULCRUM_STATS_PORT "$num_re" "a port number"
    _shape FULCRUM_DB_MEM_MB "$num_re" "a number"
    _shape FULCRUM_BITCOIND_CLIENTS "$num_re" "a number"
    [ "${FULCRUM_ACCOUNT:-}" != "${CORE_ACCOUNT:-}" ] || { echo "settings: Fulcrum needs an account of its own" >&2; _bad=1; }
    [ "${FULCRUM_ACCOUNT_ID:-}" != "${CORE_ACCOUNT_ID:-}" ] || { echo "settings: Fulcrum needs an account id of its own" >&2; _bad=1; }
    [ "${FULCRUM_RPC_USER:-}" != "${RPC_USER:-}" ] || { echo "settings: Fulcrum needs an RPC login of its own" >&2; _bad=1; }
    [ "${FULCRUM_DATADIR_NAME:-}" != "${DATADIR_NAME:-}" ] || { echo "settings: Fulcrum needs a data folder of its own" >&2; _bad=1; }
  fi
  # The sandbox profiles deny everything under these two trees except the data folders, so
  # programs and config must live elsewhere
  local p
  for p in "${PREFIX:-}" "${ETC:-}" "${FULCRUM_PREFIX:-}" "${FULCRUM_ETC:-}"; do
    if [[ "$p" =~ ^/(Users|Volumes)(/|$) ]]; then echo "settings: '$p' must not be under the home folders or /Volumes" >&2; _bad=1; fi
  done
  [ "$_bad" = 0 ] || die "fix the settings in $NODE_CONF"
}

load_settings() {
  NODE_CONF="${NODE_CONF:-$KIT_ROOT/node.conf.sh}"
  [ -f "$NODE_CONF" ] || die "missing $NODE_CONF (copy node.conf.sh.example to node.conf.sh and edit it)"
  # shellcheck disable=SC1090
  . "$NODE_CONF"
  ALLOW_OTHER_BITCOIND="${ALLOW_OTHER_BITCOIND:-0}"   # absent in a settings file from before 1.0
  validate_settings
  CORE_LABEL="$LABEL_PREFIX.bitcoind"
  CORE_PLIST="/Library/LaunchDaemons/$CORE_LABEL.plist"
  CORE_LOGDIR="$LOG_ROOT/$CORE_LABEL"
  CORE_LOG="$CORE_LOGDIR/bitcoind.log"
  FULCRUM_LABEL="$LABEL_PREFIX.fulcrum"
  FULCRUM_PLIST="/Library/LaunchDaemons/$FULCRUM_LABEL.plist"
  FULCRUM_LOGDIR="$LOG_ROOT/$FULCRUM_LABEL"
  FULCRUM_LOG="$FULCRUM_LOGDIR/fulcrum.log"
  RPCAUTH_LINE_FILE="$LOGIN_DIR/rpcauth.line"
  RPC_PASSWORD_FILE="$LOGIN_DIR/rpc_password"
  if [ "$SEED_MODE" = copy ]; then REQUIRED_FILES="$SEED_REQUIRED_FILES"; else REQUIRED_FILES="PREPARED"; fi
}

# The values check_node.py reads, one KEY=value a line
dump_settings() {
  local k
  for k in CORE_VERSION CORE_ACCOUNT RPC_PORT RPC_USER RPC_WHITELIST RPC_PASSWORD_FILE ZMQ_ENABLE \
           ZMQ_RAWBLOCK_PORT ZMQ_RAWTX_PORT ZMQ_HASHBLOCK_PORT TXINDEX ALLOW_OTHER_BITCOIND; do
    printf '%s=%s\n' "$k" "${!k:-}"
  done
}

# ---------------------------------------------------------------------------------------------
# Templates
# ---------------------------------------------------------------------------------------------
# render TEMPLATE: the template on stdout with every @TOKEN@ replaced. A line that starts with
# "@IF_ZMQ@ ", "@IF_TXINDEX@ " or "@IF_FULCRUM@ " is kept (without the mark) when that setting is 1
# and dropped otherwise. A line that is exactly "@EXTRA_CONF@" becomes the content of that file.
render() {
  local tpl="$1" out args=() name
  [ -f "$tpl" ] || die "missing template $tpl"
  for name in ZMQ TXINDEX FULCRUM; do
    local flag
    case "$name" in ZMQ) flag="$ZMQ_ENABLE" ;; TXINDEX) flag="$TXINDEX" ;; FULCRUM) flag="$FULCRUM_ENABLE" ;; esac
    if [ "$flag" = 1 ]; then args+=(-e "s|^@IF_$name@ ||"); else args+=(-e "/^@IF_$name@ /d"); fi
  done
  if [ -n "${EXTRA_CONF:-}" ]; then args+=(-e "/^@EXTRA_CONF@\$/r $EXTRA_CONF"); fi
  args+=(-e '/^@EXTRA_CONF@$/d')
  for name in VOLUME_UUID DATADIR_NAME REQUIRED_FILES LOG_ROOT CORE_VERSION CORE_ACCOUNT CORE_LABEL CORE_LOGDIR \
              PREFIX ETC RPC_PORT RPC_USER RPC_WHITELIST RPC_THREADS RPC_WORK_QUEUE RPC_SERVER_TIMEOUT \
              RPC_MAX_CONNECTIONS ZMQ_RAWBLOCK_PORT ZMQ_RAWTX_PORT ZMQ_HASHBLOCK_PORT DBCACHE_MB MAX_UPLOAD_TARGET \
              FULCRUM_ACCOUNT FULCRUM_LABEL FULCRUM_LOGDIR FULCRUM_PREFIX FULCRUM_ETC FULCRUM_DATADIR_NAME \
              FULCRUM_RPC_USER FULCRUM_RPC_WHITELIST FULCRUM_TCP_PORT FULCRUM_ADMIN_PORT FULCRUM_STATS_PORT \
              FULCRUM_DB_MEM_MB FULCRUM_BITCOIND_CLIENTS; do
    args+=(-e "s|@$name@|${!name:-}|g")
  done
  out="$(/usr/bin/sed "${args[@]}" "$tpl")" || die "could not render $tpl"
  # @RPCPASSWORD@ is the one mark left on purpose: the installer fills it in as root
  if printf '%s\n' "$out" | /usr/bin/grep -v '@RPCPASSWORD@' | /usr/bin/grep -q '@[A-Z][A-Z_]*@'; then
    die "$tpl still has an unreplaced @TOKEN@ after rendering"
  fi
  printf '%s\n' "$out"
}

# Every file the kit installs: "template<TAB>rendered name". Fulcrum's only when it is enabled.
rendered_files() {
  printf '%s\t%s\n' templates/bitcoin.conf.in bitcoin.conf
  printf '%s\t%s\n' templates/bitcoind.sb.in bitcoind.sb
  printf '%s\t%s\n' templates/bitcoind-guarded.in bitcoind-guarded
  printf '%s\t%s\n' templates/bitcoind.plist.in "$CORE_LABEL.plist"
  if [ "$FULCRUM_ENABLE" = 1 ]; then
    printf '%s\t%s\n' services/fulcrum/fulcrum.conf.in fulcrum.conf.template
    printf '%s\t%s\n' services/fulcrum/service.sb.in service.sb
    printf '%s\t%s\n' services/fulcrum/fulcrum-guarded.in fulcrum-guarded
    printf '%s\t%s\n' services/fulcrum/fulcrum.plist.in "$FULCRUM_LABEL.plist"
  fi
}

# render_all DIR: write every rendered file into DIR (a folder of your own; nothing privileged)
render_all() {
  local dir="$1" tpl name
  /bin/mkdir -p "$dir" || die "cannot create $dir"
  while IFS=$'\t' read -r tpl name; do
    render "$KIT_ROOT/$tpl" > "$dir/$name" || die "could not render $tpl"
  done < <(rendered_files)
}

# The build folder a privileged step installs from. A dry run renders into memory instead.
BUILD="$KIT_ROOT/build"
rendered() {   # NAME: path of a rendered file, rendered now
  local tpl name
  while IFS=$'\t' read -r tpl name; do
    if [ "$name" = "$1" ]; then
      if [ "$DRY_RUN" = 1 ]; then echo "<rendered $name>"; return 0; fi
      /bin/mkdir -p "$BUILD" && render "$KIT_ROOT/$tpl" > "$BUILD/$name" || die "could not render $tpl"
      echo "$BUILD/$name"; return 0
    fi
  done < <(rendered_files)
  die "no rendered file is called $1"
}

# ---------------------------------------------------------------------------------------------
# The volume
# ---------------------------------------------------------------------------------------------
volume_mount_point() {
  /usr/sbin/diskutil info -plist "$VOLUME_UUID" 2>/dev/null | /usr/bin/plutil -extract MountPoint raw - 2>/dev/null || true
}

require_volume() {
  MOUNT_POINT="$(volume_mount_point)"
  if [ -z "$MOUNT_POINT" ] || [ ! -d "$MOUNT_POINT" ]; then
    if [ "$DRY_RUN" = 1 ]; then MOUNT_POINT="<mount point of volume $VOLUME_UUID>"
    else die "the volume $VOLUME_UUID is not mounted"; fi
  fi
  DATADIR="$MOUNT_POINT/$DATADIR_NAME"
}

# ---------------------------------------------------------------------------------------------
# Service accounts (local directory records)
# ---------------------------------------------------------------------------------------------
# The local directory's records for accounts and groups (these are not folders on disk)
DS_USERS="/Users"
DS_GROUPS="/Groups"
account_exists() { /usr/bin/dscl . -read "$DS_USERS/$1" UniqueID >/dev/null 2>&1; }
group_exists() { /usr/bin/dscl . -read "$DS_GROUPS/$1" PrimaryGroupID >/dev/null 2>&1; }
user_id_taken() { /usr/bin/dscl . -list /Users UniqueID | /usr/bin/awk -v i="$1" '$2==i {f=1} END {exit !f}'; }
group_id_taken() { /usr/bin/dscl . -list /Groups PrimaryGroupID | /usr/bin/awk -v i="$1" '$2==i {f=1} END {exit !f}'; }

# make_account NAME ID "Real name": a hidden account with no shell, no home and no password.
# An account that already exists is kept, after a check that it is the one described.
make_account() {
  local name="$1" id="$2" real="$3" have
  if group_exists "$name"; then
    have="$(/usr/bin/dscl . -read "$DS_GROUPS/$name" PrimaryGroupID | /usr/bin/awk '{print $2}')"
    [ "$have" = "$id" ] || die "group $name exists with id $have, not $id"
    note "group $name exists"
  else
    if group_id_taken "$id"; then die "group id $id is taken"; fi
    run /usr/bin/dscl . -create "$DS_GROUPS/$name"
    run /usr/bin/dscl . -create "$DS_GROUPS/$name" PrimaryGroupID "$id"
    run /usr/bin/dscl . -create "$DS_GROUPS/$name" RealName "$real"
    run /usr/bin/dscl . -create "$DS_GROUPS/$name" Password "*"
  fi
  if account_exists "$name"; then
    have="$(/usr/bin/dscl . -read "$DS_USERS/$name" UniqueID | /usr/bin/awk '{print $2}')"
    [ "$have" = "$id" ] || die "account $name exists with id $have, not $id"
    have="$(/usr/bin/dscl . -read "$DS_USERS/$name" UserShell | /usr/bin/awk '{print $2}')"
    [ "$have" = "/usr/bin/false" ] || die "account $name exists with the shell $have: it is not a service account"
    note "account $name exists"
  else
    if user_id_taken "$id"; then die "user id $id is taken"; fi
    run /usr/bin/dscl . -create "$DS_USERS/$name"
    run /usr/bin/dscl . -create "$DS_USERS/$name" UniqueID "$id"
    run /usr/bin/dscl . -create "$DS_USERS/$name" PrimaryGroupID "$id"
    run /usr/bin/dscl . -create "$DS_USERS/$name" UserShell /usr/bin/false
    run /usr/bin/dscl . -create "$DS_USERS/$name" NFSHomeDirectory /var/empty
    run /usr/bin/dscl . -create "$DS_USERS/$name" RealName "$real"
    run /usr/bin/dscl . -create "$DS_USERS/$name" Password "*"
    run /usr/bin/dscl . -create "$DS_USERS/$name" IsHidden 1
  fi
}

# The commands that would delete an account, as text for the person to run by hand
account_removal() { printf 'sudo dscl . -delete "%s/%s"; sudo dscl . -delete "%s/%s"' "$DS_USERS" "$1" "$DS_GROUPS" "$1"; }

# ---------------------------------------------------------------------------------------------
# launchd
# ---------------------------------------------------------------------------------------------
# In a dry run launchd is not asked anything: the daemon is taken as not loaded
daemon_loaded() {
  if [ "$DRY_RUN" = 1 ]; then return 1; fi
  /bin/launchctl print "system/$1" >/dev/null 2>&1
}

# stop_clean LABEL PID: SIGTERM through launchd, then wait. Never SIGKILL: Bitcoin Core flushes
# its databases on the way out and that can take minutes.
stop_clean() {
  local label="$1" pid="$2" waited=0
  if [ -z "$pid" ]; then echo "$label is not running"; return 0; fi
  echo "asking $label (pid $pid) to stop; it flushes its databases first, this can take minutes"
  run /bin/launchctl kill SIGTERM "system/$label"
  if [ "$DRY_RUN" = 1 ]; then return 0; fi
  while /bin/kill -0 "$pid" 2>/dev/null; do
    [ "$waited" -lt 900 ] || die "$label is still running after 900 s; leaving it alone, read its log"
    sleep 5; waited=$((waited + 5))
  done
  echo "$label stopped after ${waited}s"
}

wait_for_port() {   # PORT TRIES SLEEP
  local i
  if [ "$DRY_RUN" = 1 ]; then echo "? would wait for 127.0.0.1:$1 to open"; return 0; fi
  for i in $(/usr/bin/seq 1 "$2"); do /usr/bin/nc -z 127.0.0.1 "$1" >/dev/null 2>&1 && return 0; sleep "$3"; done
  return 1
}
