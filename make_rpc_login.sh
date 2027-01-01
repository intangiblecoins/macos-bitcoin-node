#!/bin/bash
# make_rpc_login.sh: create the restricted RPC login. Run as yourself, NOT with sudo
#
# It generates a random password and writes, into LOGIN_DIR (mode 700),
#   rpc_password   the password, mode 600, for your own software to read
#   rpcauth.line   the matching rpcauth line (a salted hash, not the password), which install.sh
#                  copies into the node's config
# The password is never printed. It refuses to run twice: to replace a login, move both files
# aside first, run this again, then `sudo bash install.sh` and `sudo bash nodectl.sh install-config`
set -euo pipefail
if [ "$(/usr/bin/id -u)" = "0" ]; then echo "run this as yourself, without sudo" >&2; exit 64; fi
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
load_settings
if [ -e "$RPC_PASSWORD_FILE" ] || [ -e "$RPCAUTH_LINE_FILE" ]; then
  echo "a login already exists in $LOGIN_DIR: nothing changed" >&2; exit 1
fi
umask 077
/bin/mkdir -p "$LOGIN_DIR"
/bin/chmod 700 "$LOGIN_DIR"
# rpcauth=<user>:<salt>$<HMAC-SHA256(key = salt, message = password)>, as Bitcoin Core's share/rpcauth
password="$(/usr/bin/openssl rand -base64 32 | /usr/bin/tr '+/' '-_' | /usr/bin/tr -d '=\n')"
salt="$(/usr/bin/openssl rand -hex 16)"
digest="$(printf '%s' "$password" | /usr/bin/openssl dgst -sha256 -hmac "$salt" | /usr/bin/awk '{print $NF}')"
[ "${#password}" -ge 40 ] && [ "${#salt}" = 32 ] && [ "${#digest}" = 64 ] || { echo "could not generate the login" >&2; exit 70; }
printf '%s\n' "$password" > "$RPC_PASSWORD_FILE"
printf 'rpcauth=%s:%s$%s\n' "$RPC_USER" "$salt" "$digest" > "$RPCAUTH_LINE_FILE"
/bin/chmod 600 "$RPC_PASSWORD_FILE" "$RPCAUTH_LINE_FILE"
echo "wrote the password of the login $RPC_USER to $RPC_PASSWORD_FILE (mode 600)"
echo "wrote its rpcauth line (salted hash only) to $RPCAUTH_LINE_FILE"
echo "next: sudo bash install.sh"
