#!/bin/bash
# uninstall.sh: take the node (and Fulcrum, when it is enabled) out of service
#   sudo bash uninstall.sh
#        bash uninstall.sh --dry-run     print every step and command; change nothing
#
# What it does: stops each daemon cleanly, unloads it and moves its LaunchDaemon file out of
# /Library/LaunchDaemons (into the config folder, renamed), so nothing starts at the next boot.
# What it does NOT do: it deletes nothing. Programs, config, logs, the service accounts and above
# all the data directory stay where they are. The commands that would remove each of them are
# printed at the end for you to run by hand, one by one, if that is what you want.
set -euo pipefail
case "${1:-}" in
  "") ;;
  --dry-run) export DRY_RUN=1 ;;
  *) /usr/bin/sed -n '2,10p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; exit 2 ;;
esac
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
load_settings
need_root
ts="$(stamp)"

retire() {   # LABEL PLIST ACCOUNT PROGRAM_NAME KEEP_DIR
  local label="$1" plist="$2" account="$3" program="$4" keep="$5" pid
  step "$label"
  pid="$(/usr/bin/pgrep -x -u "$account" "$program" 2>/dev/null || true)"
  if daemon_loaded "$label" || [ "$DRY_RUN" = 1 ]; then
    stop_clean "$label" "$pid"
    run /bin/launchctl bootout "system/$label"
  else
    note "not loaded"
  fi
  if [ -e "$plist" ] || [ "$DRY_RUN" = 1 ]; then
    run /bin/mv "$plist" "$keep/$(basename "$plist").removed-$ts"
  else
    note "no LaunchDaemon file"
  fi
}

if [ "$FULCRUM_ENABLE" = 1 ]; then retire "$FULCRUM_LABEL" "$FULCRUM_PLIST" "$FULCRUM_ACCOUNT" Fulcrum "$FULCRUM_ETC"; fi
retire "$CORE_LABEL" "$CORE_PLIST" "$CORE_ACCOUNT" bitcoind "$ETC"

step "done"
MOUNT_POINT="$(volume_mount_point)"; [ -n "$MOUNT_POINT" ] || MOUNT_POINT="<mount point>"
cat <<EOT
Nothing starts at boot any more and nothing was deleted. What is left, and the command that
would remove each part. Read every line before you run it. The first one removes the chain data.
  data directory     sudo rm -rf "$MOUNT_POINT/$DATADIR_NAME"
  programs           sudo rm -rf "$PREFIX"
  config and logins  sudo rm -rf "$ETC"
  logs               sudo rm -rf "$CORE_LOGDIR"
  service account    $(account_removal "$CORE_ACCOUNT")
  your login files   rm -rf "$LOGIN_DIR"
  Full Disk Access   System Settings, Privacy & Security, Full Disk Access: remove the entry by hand
EOT
if [ "$FULCRUM_ENABLE" = 1 ]; then
cat <<EOT
  Fulcrum data       sudo rm -rf "$MOUNT_POINT/$FULCRUM_DATADIR_NAME"
  Fulcrum programs   sudo rm -rf "$FULCRUM_PREFIX"
  Fulcrum config     sudo rm -rf "$FULCRUM_ETC"
  Fulcrum logs       sudo rm -rf "$FULCRUM_LOGDIR"
  Fulcrum account    $(account_removal "$FULCRUM_ACCOUNT")
  Fulcrum's login    remove the line "rpcauth=$FULCRUM_RPC_USER:..." from $ETC/rpcauth.conf
EOT
fi
