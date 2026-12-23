#!/usr/bin/env bash
# Runs the whole system on this machine: PostgreSQL, both migrations, Profile Service and Budget Service.
#
#   scripts/stack.sh up         build if needed, start PostgreSQL, migrate, start both services, wait until healthy
#   scripts/stack.sh down       stop the services, then PostgreSQL (the data stays in .run/pgdata)
#   scripts/stack.sh status     running or not, plus the /health answer of each service; non-zero if anything is down
#   scripts/stack.sh db-stop    stop only PostgreSQL (to see /health turn 503)
#   scripts/stack.sh db-start   start only PostgreSQL (first run: creates the cluster, the role and the databases);
#                               running services are waited for until /health is 200 again
#   scripts/stack.sh reset --yes  stop everything and delete the database cluster (.run/pgdata)
#
# Settings come from .env (scripts/init-env.sh creates it). Everything runs as the current user, files go to .run/.
# Written for bash 3.2 (macOS) as well as bash 5.
set -euo pipefail
cd "$(dirname "$0")/.."

RUN_DIR=.run
PGDATA="$RUN_DIR/pgdata"
PROFILE_DB=netly_profile
BUDGET_DB=netly_budget

die() {
    echo "error: $*" >&2
    exit 1
}

load_env() {
    [ -f .env ] || die ".env not found; run scripts/init-env.sh to create it"
    set -a
    # shellcheck disable=SC1091
    . ./.env
    set +a
    [ -n "${DB_PASSWORD:-}" ] || die "DB_PASSWORD is empty in .env; run scripts/init-env.sh (it will not overwrite .env: move the old file away first)"
    [ -n "${JWT_SECRET:-}" ] || die "JWT_SECRET is empty in .env; run scripts/init-env.sh (it will not overwrite .env: move the old file away first)"
    DB_USER=${DB_USER:-netly}
    HOST=${HOST:-127.0.0.1} # the address the services bind to; loopback unless .env says otherwise
    DB_PORT=${DB_PORT:-5440}
    PROFILE_PORT=${PROFILE_PORT:-8081}
    BUDGET_PORT=${BUDGET_PORT:-8082}
    # Follows PROFILE_PORT unless .env names another place.
    PROFILE_SERVICE_URL=${PROFILE_SERVICE_URL:-http://127.0.0.1:$PROFILE_PORT}
    export DB_USER DB_PORT HOST PROFILE_SERVICE_URL
    # PostgreSQL (and its initdb) refuse to start under an unset or invalid locale on macOS ("postmaster became multithreaded").
    if [ "$(uname)" = Darwin ]; then export LC_ALL=en_US.UTF-8; else export LC_ALL=C.UTF-8; fi
    mkdir -p "$RUN_DIR/bin" "$RUN_DIR/logs" "$RUN_DIR/pids"
}

# PostgreSQL binaries: PATH first, then the usual install locations (Homebrew, Debian/Ubuntu packages).
find_postgres() {
    PGBIN=
    if command -v pg_ctl >/dev/null 2>&1; then
        PGBIN=$(dirname "$(command -v pg_ctl)")
        return
    fi
    local dir
    for dir in /opt/homebrew/opt/postgresql@*/bin /usr/local/opt/postgresql@*/bin /usr/lib/postgresql/*/bin; do
        if [ -x "$dir/pg_ctl" ]; then PGBIN=$dir; fi # the glob is sorted, so the newest version wins
    done
    [ -n "$PGBIN" ] || die "PostgreSQL binaries not found; install them (macOS: brew install postgresql@16, Ubuntu: apt-get install postgresql) or put them on PATH"
}

# psql as DB_USER on the local server. The password goes through the environment, never through the command line.
psql_admin() {
    PGPASSWORD="$DB_PASSWORD" "$PGBIN/psql" -X -q -h 127.0.0.1 -p "$DB_PORT" -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 "$@"
}

db_running() {
    "$PGBIN/pg_ctl" -D "$PGDATA" status >/dev/null 2>&1
}

db_start() {
    find_postgres
    if [ ! -d "$PGDATA" ]; then
        echo "== PostgreSQL: creating the cluster in $PGDATA"
        local pwfile
        pwfile=$(umask 077 && mktemp "$RUN_DIR/pwfile.XXXXXX")
        printf '%s\n' "$DB_PASSWORD" >"$pwfile"
        "$PGBIN/initdb" -D "$PGDATA" -U "$DB_USER" -E UTF8 --auth-host=scram-sha-256 --auth-local=scram-sha-256 \
            --pwfile="$pwfile" >"$RUN_DIR/logs/initdb.log" 2>&1 || {
            rm -f "$pwfile"
            tail -n 20 "$RUN_DIR/logs/initdb.log" >&2
            die "initdb failed"
        }
        rm -f "$pwfile"
        # Loopback only, TCP only (no Unix socket); the port is given at start-up from .env.
        printf "listen_addresses = '127.0.0.1'\nunix_socket_directories = ''\n" >>"$PGDATA/postgresql.conf"
    fi
    if db_running; then
        echo "PostgreSQL is already running"
    else
        echo "== PostgreSQL: starting on 127.0.0.1:$DB_PORT"
        "$PGBIN/pg_ctl" -D "$PGDATA" -l "$RUN_DIR/logs/postgres.log" -o "-p $DB_PORT" -w -t 60 start >/dev/null || {
            tail -n 20 "$RUN_DIR/logs/postgres.log" >&2
            die "PostgreSQL did not start"
        }
    fi
    local i=0
    until "$PGBIN/pg_isready" -q -h 127.0.0.1 -p "$DB_PORT"; do
        i=$((i + 1))
        [ "$i" -le 30 ] || die "PostgreSQL does not accept connections on port $DB_PORT"
        sleep 1
    done
    local database
    for database in "$PROFILE_DB" "$BUDGET_DB"; do
        if [ "$(psql_admin -tA -c "SELECT 1 FROM pg_database WHERE datname = '$database'")" != 1 ]; then
            psql_admin -c "CREATE DATABASE $database"
            echo "created database $database"
        fi
    done
    echo "PostgreSQL is ready"
}

db_stop() {
    find_postgres
    if db_running; then
        echo "== PostgreSQL: stopping"
        "$PGBIN/pg_ctl" -D "$PGDATA" -m fast -w -t 60 stop >/dev/null
    else
        echo "PostgreSQL is not running"
    fi
}

service_pid() { # NAME -> prints the pid if the service is alive
    local pidfile="$RUN_DIR/pids/$1.pid" pid
    [ -f "$pidfile" ] || return 1
    pid=$(cat "$pidfile")
    kill -0 "$pid" 2>/dev/null || return 1
    echo "$pid"
}

service_url() { echo "http://127.0.0.1:$2/health"; }

# start_service NAME PORT DATABASE [ARGUMENT...]: runs .run/bin/NAME serve in the background, JSON log in .run/logs/NAME.log
start_service() {
    local name=$1 port=$2 database=$3
    shift 3
    if pid=$(service_pid "$name"); then
        echo "$name is already running (pid $pid)"
        return
    fi
    echo "== $name: starting on port $port"
    DB_NAME=$database PORT=$port nohup "$RUN_DIR/bin/$name" serve "$@" >>"$RUN_DIR/logs/$name.log" 2>&1 &
    echo $! >"$RUN_DIR/pids/$name.pid"
    local i=0
    until curl -fsS --max-time 3 -o /dev/null "$(service_url "$name" "$port")" 2>/dev/null; do
        if ! service_pid "$name" >/dev/null; then
            tail -n 20 "$RUN_DIR/logs/$name.log" >&2
            die "$name exited during start-up"
        fi
        i=$((i + 1))
        if [ "$i" -gt 60 ]; then
            tail -n 20 "$RUN_DIR/logs/$name.log" >&2
            die "$name is not healthy after 60 s"
        fi
        sleep 1
    done
    echo "$name is healthy (pid $(service_pid "$name"))"
}

# After db-start a running service may answer 503 for a while: its connection pool waits between reconnection attempts,
# longer the longer the database was down (Budget Service: about 9 s after a one-minute outage; not configurable).
await_recovery() { # NAME PORT
    service_pid "$1" >/dev/null || return 0
    local started=$SECONDS
    until curl -fsS --max-time 3 -o /dev/null "$(service_url "$1" "$2")" 2>/dev/null; do
        [ $((SECONDS - started)) -lt 60 ] || die "$1 is still degraded 60 s after PostgreSQL started"
        sleep 1
    done
    echo "$1: /health 200 again after $((SECONDS - started)) s"
}

stop_service() { # NAME: SIGTERM, then wait up to 30 s for a graceful exit
    local name=$1 pid i=0
    if ! pid=$(service_pid "$name"); then
        echo "$name is not running"
        rm -f "$RUN_DIR/pids/$name.pid"
        return
    fi
    echo "== $name: stopping (pid $pid)"
    kill -TERM "$pid"
    while kill -0 "$pid" 2>/dev/null; do
        i=$((i + 1))
        [ "$i" -le 30 ] || die "$name did not stop within 30 s (pid $pid); stop it by hand"
        sleep 1
    done
    rm -f "$RUN_DIR/pids/$name.pid"
}

cmd_up() {
    load_env
    if [ ! -x "$RUN_DIR/bin/profile" ] || [ ! -x "$RUN_DIR/bin/budget" ]; then
        echo "== no build found, running scripts/build.sh"
        ./scripts/build.sh
    fi
    db_start
    echo "== migrations"
    DB_NAME=$PROFILE_DB "$RUN_DIR/bin/profile" migrate --yes
    DB_NAME=$BUDGET_DB "$RUN_DIR/bin/budget" migrate
    # Budget starts only once the database and Profile Service answer /health with 200.
    start_service profile "$PROFILE_PORT" "$PROFILE_DB" --env production
    start_service budget "$BUDGET_PORT" "$BUDGET_DB"
    echo "System is up: profile http://127.0.0.1:$PROFILE_PORT, budget http://127.0.0.1:$BUDGET_PORT, PostgreSQL 127.0.0.1:$DB_PORT"
}

cmd_down() {
    load_env
    stop_service budget
    stop_service profile
    db_stop
}

cmd_status() {
    load_env
    find_postgres
    local bad=0 name port pid reply code
    if "$PGBIN/pg_isready" -q -h 127.0.0.1 -p "$DB_PORT"; then
        echo "postgres: running (127.0.0.1:$DB_PORT)"
    else
        echo "postgres: NOT running"
        bad=1
    fi
    for name in profile budget; do
        if [ "$name" = profile ]; then port=$PROFILE_PORT; else port=$BUDGET_PORT; fi
        if pid=$(service_pid "$name"); then
            reply=$(curl -s --max-time 5 -w '\n%{http_code}' "$(service_url "$name" "$port")" || true)
            code=${reply##*$'\n'}
            echo "$name: running (pid $pid, port $port), /health $code ${reply%$'\n'*}"
            [ "$code" = 200 ] || bad=1
        else
            echo "$name: NOT running"
            bad=1
        fi
    done
    return $bad
}

cmd_reset() {
    [ "${1:-}" = "--yes" ] || die "reset deletes the database cluster $PGDATA with all data; run 'scripts/stack.sh reset --yes' to confirm"
    cmd_down
    rm -rf "$PGDATA"
    echo "Deleted $PGDATA; the next 'up' creates an empty database"
}

case "${1:-}" in
up) cmd_up ;;
down) cmd_down ;;
status) cmd_status ;;
db-start)
    load_env
    db_start
    await_recovery profile "$PROFILE_PORT"
    await_recovery budget "$BUDGET_PORT"
    ;;
db-stop)
    load_env
    db_stop
    ;;
reset)
    shift
    cmd_reset "$@"
    ;;
*)
    echo "usage: scripts/stack.sh up|down|status|db-start|db-stop|reset --yes" >&2
    exit 2
    ;;
esac
