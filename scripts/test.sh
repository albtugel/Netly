#!/usr/bin/env bash
# Runs the tests of both services (or of the ones named: scripts/test.sh budget) against a real PostgreSQL.
# Needs .env (scripts/init-env.sh) and the PostgreSQL binaries; starts the project's PostgreSQL if it is not running.
# The database suites run only when DB_NAME ends with _test, so this script uses netly_<service>_test, recreated empty
# on every run: the same state every time, all migrations applied by the tests.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || {
    echo "error: .env not found; run scripts/init-env.sh to create it" >&2
    exit 1
}
set -a && . ./.env && set +a
: "${DB_PASSWORD:?set DB_PASSWORD in .env (run scripts/init-env.sh)}"
export DB_USER=${DB_USER:-netly} DB_HOST=${DB_HOST:-localhost} DB_PORT=${DB_PORT:-5440}
SERVICES=${*:-profile budget}

./scripts/stack.sh db-start
# stack.sh finds the PostgreSQL binaries on its own; do the same here for dropdb and createdb.
if ! command -v dropdb >/dev/null 2>&1; then
    for dir in /opt/homebrew/opt/postgresql@*/bin /usr/local/opt/postgresql@*/bin /usr/lib/postgresql/*/bin; do
        if [ -x "$dir/dropdb" ]; then PATH="$dir:$PATH"; fi
    done
fi
for service in $SERVICES; do
    database="netly_${service}_test"
    # PGPASSWORD reaches the tools through the environment, not the command line.
    PGPASSWORD="$DB_PASSWORD" dropdb -h 127.0.0.1 -p "$DB_PORT" -U "$DB_USER" --if-exists --force "$database"
    PGPASSWORD="$DB_PASSWORD" createdb -h 127.0.0.1 -p "$DB_PORT" -U "$DB_USER" "$database"
done

for service in $SERVICES; do
    echo "== $service-service"
    (cd "services/$service-service" && DB_NAME="netly_${service}_test" swift test)
done
