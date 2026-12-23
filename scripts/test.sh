#!/usr/bin/env bash
# Runs the tests of both services and the gateway (or of the ones named: scripts/test.sh budget) against a real PostgreSQL.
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
SERVICES=${*:-profile budget gateway}

./scripts/stack.sh db-start
# stack.sh finds the PostgreSQL binaries on its own; do the same here for dropdb and createdb.
if ! command -v dropdb >/dev/null 2>&1; then
    for dir in /opt/homebrew/opt/postgresql@*/bin /usr/local/opt/postgresql@*/bin /usr/lib/postgresql/*/bin; do
        if [ -x "$dir/dropdb" ]; then PATH="$dir:$PATH"; fi
    done
fi
for service in $SERVICES; do
    [ "$service" != gateway ] || continue # it has no database
    database="netly_${service}_test"
    # PGPASSWORD reaches the tools through the environment, not the command line.
    PGPASSWORD="$DB_PASSWORD" dropdb -h 127.0.0.1 -p "$DB_PORT" -U "$DB_USER" --if-exists --force "$database"
    PGPASSWORD="$DB_PASSWORD" createdb -h 127.0.0.1 -p "$DB_PORT" -U "$DB_USER" "$database"
done

mkdir -p coverage
for service in $SERVICES; do
    dir=services/$service-service
    [ "$service" != gateway ] || dir=services/gateway
    echo "== $dir"
    (cd "$dir" && DB_NAME="netly_${service}_test" swift test --enable-code-coverage)
    # Coverage of the service's own Sources/ (not tests, not dependencies), from the JSON swift test writes:
    # one line per file, then the totals. Same on macOS and Linux, wherever the build system puts the binaries.
    json=$(cd "$dir" && swift test --show-codecov-path)
    jq -r '
        def pct($c; $n): if $n == 0 then "-" else "\(($c * 1000 / $n | round) / 10)%" end;
        [.data[0].files[] | select((.filename | test("/Sources/")) and (.filename | test("/\\.build/") | not))] as $files
        | ($files[] | "\(.filename | sub(".*/Sources/"; "Sources/"))  lines \(pct(.summary.lines.covered; .summary.lines.count))"),
          (["lines", "functions", "regions"][] as $k
           | ($files | map(.summary[$k].covered) | add) as $c | ($files | map(.summary[$k].count) | add) as $n
           | "TOTAL \($k): \(pct($c; $n)) (\($c) of \($n))")
    ' "$json" | tee "coverage/${dir#services/}.txt" | grep '^TOTAL'
done
echo "Coverage per file: coverage/<package>.txt"
