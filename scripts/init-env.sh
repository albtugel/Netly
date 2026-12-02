#!/usr/bin/env bash
# Creates .env from .env.example with freshly generated secrets. Never overwrites .env and never prints a secret.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -e .env ]; then
    echo ".env already exists and is left as it is; move it away first to generate a new one" >&2
    echo "(an existing .run/pgdata keeps the DB_PASSWORD it was created with; scripts/stack.sh reset --yes deletes it)" >&2
    exit 1
fi

db_password=$(openssl rand -hex 32)
jwt_secret=$(openssl rand -hex 32)

umask 077
# The values go through the environment, not the command line, which other users could read.
DB_PASSWORD="$db_password" JWT_SECRET="$jwt_secret" awk '
    $0 == "DB_PASSWORD=" { print "DB_PASSWORD=" ENVIRON["DB_PASSWORD"]; next }
    $0 == "JWT_SECRET="  { print "JWT_SECRET=" ENVIRON["JWT_SECRET"]; next }
    { print }
' .env.example > .env
chmod 600 .env
echo "Created .env with a new DB_PASSWORD and JWT_SECRET (mode 600)"
