#!/bin/bash
# render.sh: turn the settings and the templates into the files that get installed. No sudo.
#   bash render.sh                 render every file into ./build and list it
#   bash render.sh --out DIR       the same, into DIR
#   bash render.sh --dry-run       print every rendered file, then every step of a first setup
#                                  with every privileged command it WOULD run. Nothing is written,
#                                  nothing is run. Read this before you use sudo.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT=""
MODE=render
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE=dry; export DRY_RUN=1 ;;
    --out) shift; OUT="${1:-}"; [ -n "$OUT" ] || { echo "--out needs a folder" >&2; exit 2; } ;;
    *) /usr/bin/sed -n '2,7p' "$0" | /usr/bin/sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
  shift
done
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
load_settings

if [ "$MODE" = render ]; then
  OUT="${OUT:-$HERE/build}"
  render_all "$OUT"
  echo "rendered into $OUT:"
  /bin/ls -l "$OUT"
  exit 0
fi

echo "############ rendered files (settings: $NODE_CONF)"
while IFS=$'\t' read -r tpl name; do
  echo
  echo "------------ $name  (from $tpl)"
  render "$HERE/$tpl"
done < <(rendered_files)

banner() { echo; echo "############ $*"; }
banner "bash install.sh --dry-run"
/bin/bash "$HERE/install.sh" --dry-run
for s in prepare start-offline go-online; do
  banner "bash nodectl.sh --dry-run $s"
  /bin/bash "$HERE/nodectl.sh" --dry-run "$s"
done
if [ "$FULCRUM_ENABLE" = 1 ]; then
  banner "bash services/fulcrum/install_fulcrum.sh --dry-run install"
  /bin/bash "$HERE/services/fulcrum/install_fulcrum.sh" --dry-run install
fi
banner "to take it out of service later: bash uninstall.sh --dry-run"
/bin/bash "$HERE/uninstall.sh" --dry-run
banner "end of the dry run: nothing was written and nothing was run"
