#!/bin/bash
# Issues a development JWT (HS256) accepted by Budget Service, for curl and manual testing.
#
# Usage: scripts/dev-token.sh [user-uuid] [ttl-seconds]
# Env:   JWT_SECRET  signing secret, the same value the services use; read from .env when not exported
set -euo pipefail

if [ -z "${JWT_SECRET:-}" ] && [ -f "$(dirname "$0")/../.env" ]; then
  # shellcheck disable=SC1091
  set -a && . "$(dirname "$0")/../.env" && set +a
fi
if [ -z "${JWT_SECRET:-}" ]; then
  echo "JWT_SECRET is not set: export it or put it in .env (scripts/init-env.sh creates one)" >&2
  exit 1
fi
secret="$JWT_SECRET"
user_id="${1:-$(uuidgen | tr '[:upper:]' '[:lower:]')}"
ttl="${2:-86400}"
exp=$(( $(date +%s) + ttl ))

base64url() {
  openssl base64 -e -A | tr '+/' '-_' | tr -d '='
}

header=$(printf '{"alg":"HS256","typ":"JWT"}' | base64url)
payload=$(printf '{"sub":"%s","exp":%d}' "$user_id" "$exp" | base64url)
signature=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -hmac "$secret" -binary | base64url)

printf '%s.%s.%s\n' "$header" "$payload" "$signature"
