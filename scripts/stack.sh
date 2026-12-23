#!/usr/bin/env bash
# Runs the whole system on this machine: PostgreSQL, the migrations, Profile Service, the gateway and the Budget
# Service replicas behind it.
#
#   scripts/stack.sh up         build if needed, start PostgreSQL, migrate, start the services, wait until healthy
#   scripts/stack.sh down       stop the services, then PostgreSQL (the data stays in .run/pgdata)
#   scripts/stack.sh status     every process with its version and /health answer; non-zero if anything is down
#   scripts/stack.sh scale budget N            run N replicas of Budget Service (1 to 5)
#   scripts/stack.sh rollout SERVICE [VERSION|DIR]   update profile, budget or gateway. Without the last argument the
#                               service is built first; VERSION is a release in .run/releases, DIR a directory with a
#                               prebuilt binary named SERVICE (its name becomes the version)
#   scripts/stack.sh rollback budget           put the previous Budget release back (migrations are not reverted)
#   scripts/stack.sh db-stop    stop only PostgreSQL (to see /health turn 503)
#   scripts/stack.sh db-start   start only PostgreSQL (first run: creates the cluster, the role and the databases);
#                               running services are waited for until /health is 200 again
#   scripts/stack.sh reset --yes  stop everything and delete the database cluster (.run/pgdata)
#
# Ports: Profile on PROFILE_PORT, the gateway on BUDGET_PORT, replicas from BUDGET_PORT + 100 up.
# macOS: every process is a launchd job of the current user (label kz.netly.<hash of this directory>.<name>), which
# launchd starts again when it dies. The plists stay in .run/launchd, so nothing starts at login and `down` leaves
# nothing behind. Linux: plain nohup, no self-healing.
# Settings come from .env (scripts/init-env.sh creates it). Everything runs as the current user, files go to .run/.
# Needs curl and jq. Written for bash 3.2 (macOS) as well as bash 5.
set -euo pipefail
cd "$(dirname "$0")/.."

RUN_DIR=.run
PGDATA="$RUN_DIR/pgdata"
PROFILE_DB=netly_profile
BUDGET_DB=netly_budget
UPSTREAMS="$RUN_DIR/upstreams" # the replica ports the gateway sends requests to, one per line
LAUNCHD=
[ "$(uname)" = Darwin ] && LAUNCHD=yes
DOMAIN="gui/$(id -u)"
# Another copy of the repository must get other labels.
# /bin/pwd -P: the path as it is on disk, so another letter case or a symlink on the way gives the same labels.
LABEL="kz.netly.$(printf %s "$(/bin/pwd -P)" | cksum | cut -d' ' -f1)"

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
    DB_PORT=${DB_PORT:-5440}
    PROFILE_PORT=${PROFILE_PORT:-8081}
    BUDGET_PORT=${BUDGET_PORT:-8082}
    export DB_USER DB_PORT
    # PostgreSQL (and its initdb) refuse to start under an unset or invalid locale on macOS ("postmaster became multithreaded").
    if [ "$(uname)" = Darwin ]; then export LC_ALL=en_US.UTF-8; else export LC_ALL=C.UTF-8; fi
    mkdir -p "$RUN_DIR/bin" "$RUN_DIR/logs" "$RUN_DIR/pids" "$RUN_DIR/procs" "$RUN_DIR/launchd"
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

# --- Releases (scripts/build.sh makes them) ---

current_version() { # SERVICE -> the release .run/bin/SERVICE points to, or nothing
    local link
    link=$(readlink "$RUN_DIR/bin/$1" 2>/dev/null) || return 0
    if [ -x "$RUN_DIR/bin/$1" ]; then basename "$(dirname "$link")"; fi
}

set_current() { ln -sfn "../releases/$2/$1" "$RUN_DIR/bin/$1"; } # SERVICE VERSION

# --- Processes. Each has a record .run/procs/<name> holding "<version> <port>"; names: profile, gateway, budget-<port> ---

version_of() { cut -d' ' -f1 "$RUN_DIR/procs/$1"; }
port_of() { cut -d' ' -f2 "$RUN_DIR/procs/$1"; }
replica_ports() { ls "$RUN_DIR/procs" 2>/dev/null | sed -n 's/^budget-//p' | sort -n; }
port_busy() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

job_pid() { # NAME -> prints the pid if the process is alive
    local pid
    if [ -n "$LAUNCHD" ]; then
        pid=$(launchctl list | awk -v label="$LABEL.$1" '$3 == label && $1 != "-" { print $1 }')
    else
        pid=$(cat "$RUN_DIR/pids/$1.pid" 2>/dev/null) && kill -0 "$pid" 2>/dev/null || pid=
    fi
    [ -n "$pid" ] && echo "$pid"
}

job_crashed() { # NAME -> true when a job that was just started has already died
    if [ -n "$LAUNCHD" ]; then
        # launchd starts a dead job again, so a second run means the first one failed.
        # The output is read whole: with pipefail, `launchctl | grep -q` can fail although the line is there.
        grep -Eq 'runs = ([2-9]|[1-9][0-9])' <<<"$(launchctl print "$DOMAIN/$LABEL.$1" 2>/dev/null)"
    else
        ! job_pid "$1" >/dev/null
    fi
}

# The start script of one process. It reads .env at every start, so no secret is copied into it or into the plist.
write_start_script() { # NAME SERVICE VERSION PORT
    local arguments=serve
    [ "$2" = profile ] && arguments="serve --env production"
    cat >"$RUN_DIR/launchd/$1.sh" <<SCRIPT
#!/bin/bash
# Written by scripts/stack.sh.
cd $(printf %q "$PWD") || exit 1
set -a
. ./.env
DB_USER=\${DB_USER:-netly}
DB_PORT=\${DB_PORT:-5440}
HOST=\${HOST:-127.0.0.1}
PROFILE_SERVICE_URL=\${PROFILE_SERVICE_URL:-http://127.0.0.1:\${PROFILE_PORT:-8081}}
DB_NAME=netly_$2
PORT=$4
SERVICE_VERSION=$3
UPSTREAMS_FILE=$UPSTREAMS
set +a
exec $RUN_DIR/releases/$3/$2 $arguments
SCRIPT
}

job_start() { # NAME LOG
    if [ -n "$LAUNCHD" ]; then
        cat >"$RUN_DIR/launchd/$1.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL.$1</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>$PWD/$RUN_DIR/launchd/$1.sh</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>ThrottleInterval</key><integer>1</integer>
    <key>ExitTimeOut</key><integer>30</integer>
    <key>StandardOutPath</key><string>$PWD/$2</string>
    <key>StandardErrorPath</key><string>$PWD/$2</string>
</dict>
</plist>
PLIST
        launchctl bootstrap "$DOMAIN" "$PWD/$RUN_DIR/launchd/$1.plist"
    else
        nohup /bin/bash "$RUN_DIR/launchd/$1.sh" >>"$2" 2>&1 &
        echo $! >"$RUN_DIR/pids/$1.pid"
    fi
}

job_stop() { # NAME: SIGTERM, then wait for a graceful exit
    local i=0 pid
    if [ -n "$LAUNCHD" ]; then
        # bootout removes the job, so launchd does not start it again; it may return before the process has exited.
        launchctl bootout "$DOMAIN/$LABEL.$1" 2>/dev/null || true
        while launchctl print "$DOMAIN/$LABEL.$1" >/dev/null 2>&1; do
            i=$((i + 1))
            [ "$i" -le 350 ] || die "launchd job $LABEL.$1 is still there after 35 s"
            sleep 0.1
        done
    else
        if pid=$(job_pid "$1"); then
            kill -TERM "$pid"
            while kill -0 "$pid" 2>/dev/null; do
                i=$((i + 1))
                [ "$i" -le 350 ] || die "$1 did not stop within 35 s (pid $pid); stop it by hand"
                sleep 0.1
            done
        fi
        rm -f "$RUN_DIR/pids/$1.pid"
    fi
}

health_path() { # NAME: the gateway's own answer does not depend on the replicas
    if [ "$1" = gateway ]; then echo /gateway/status; else echo /health; fi
}

# Starts a process and waits until it is healthy. On failure it stops it again and returns 1.
start_process() { # NAME SERVICE VERSION PORT
    local name=$1 log="$RUN_DIR/logs/$2.log" i=0
    if port_busy "$4"; then
        echo "$name: port $4 is already in use by another process" >&2
        return 1
    fi
    echo "== $name: starting release $3 on port $4"
    write_start_script "$@"
    echo "$3 $4" >"$RUN_DIR/procs/$name"
    if job_start "$name" "$log"; then
        while [ "$i" -lt 150 ]; do
            if curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:$4$(health_path "$name")" 2>/dev/null; then
                echo "$name is healthy (pid $(job_pid "$name"))"
                return 0
            fi
            job_crashed "$name" && break
            i=$((i + 1))
            sleep 0.2
        done
    fi
    tail -n 20 "$log" >&2
    echo "$name did not become healthy" >&2
    stop_process "$name"
    return 1
}

stop_process() { # NAME
    echo "== $1: stopping"
    job_stop "$1"
    rm -f "$RUN_DIR/procs/$1"
}

# --- The gateway and its replicas ---

gateway_status() { curl -fsS --max-time 3 "http://127.0.0.1:$BUDGET_PORT/gateway/status" 2>/dev/null; }

upstreams_set() { # PORT...: written aside and renamed, so the gateway never reads half a file
    printf '%s\n' "$@" >"$UPSTREAMS.tmp"
    mv -f "$UPSTREAMS.tmp" "$UPSTREAMS"
}
upstreams_add() { upstreams_set $(cat "$UPSTREAMS" 2>/dev/null | grep -vx "$1") "$1"; }
upstreams_remove() { upstreams_set $(cat "$UPSTREAMS" 2>/dev/null | grep -vx "$1"); }

# Waits until the gateway's view of replica PORT satisfies the jq condition on the list of its rows.
await_gateway() { # PORT CONDITION SECONDS
    local i=0 reply
    while [ "$i" -lt $(($3 * 5)) ]; do
        if reply=$(gateway_status) && echo "$reply" | jq -e --argjson port "$1" "[.upstreams[] | select(.port == \$port)] | $2" >/dev/null; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.2
    done
    return 1
}

add_replica() { # VERSION PORT
    start_process "budget-$2" budget "$1" "$2" || return 1
    upstreams_add "$2"
    if ! await_gateway "$2" 'any(.ready)' 30; then
        echo "the gateway does not see budget-$2 as ready" >&2
        remove_replica "$2"
        return 1
    fi
}

# No new requests first, then wait for the ones in flight, then SIGTERM.
remove_replica() { # PORT
    upstreams_remove "$1"
    await_gateway "$1" 'length == 0' 35 || echo "budget-$1: still has requests in flight after 35 s" >&2
    stop_process "budget-$1"
}

free_port() {
    local port=$((BUDGET_PORT + 100))
    while [ -f "$RUN_DIR/procs/budget-$port" ] || port_busy "$port"; do
        port=$((port + 1))
    done
    echo "$port"
}

# --- Commands ---

cmd_up() {
    load_env
    command -v jq >/dev/null 2>&1 || die "jq not found; install it"
    local service missing= port
    for service in profile budget gateway; do
        [ -n "$(current_version "$service")" ] || missing="$missing $service"
    done
    if [ -n "$missing" ]; then
        echo "== no build of$missing found, running scripts/build.sh"
        ./scripts/build.sh $missing
    fi
    [ -n "$LAUNCHD" ] || echo "note: no launchd on this system, a process that dies stays down (no self-healing)"
    db_start
    echo "== migrations"
    DB_NAME=$PROFILE_DB "$RUN_DIR/bin/profile" migrate --yes
    DB_NAME=$BUDGET_DB "$RUN_DIR/bin/budget" migrate
    # Budget starts only once the database and Profile Service answer /health with 200.
    job_pid profile >/dev/null || start_process profile profile "$(current_version profile)" "$PROFILE_PORT" || die "profile did not start"
    # One replica unless some are already listed (then the dead ones are started again).
    if [ -z "$(replica_ports)" ]; then
        port=$(free_port)
        start_process "budget-$port" budget "$(current_version budget)" "$port" || die "budget did not start"
    fi
    for port in $(replica_ports); do
        job_pid "budget-$port" >/dev/null ||
            start_process "budget-$port" budget "$(current_version budget)" "$port" || die "budget-$port did not start"
    done
    upstreams_set $(replica_ports)
    job_pid gateway >/dev/null || start_process gateway gateway "$(current_version gateway)" "$BUDGET_PORT" || die "gateway did not start"
    for port in $(replica_ports); do
        await_gateway "$port" 'any(.ready)' 30 || die "the gateway does not see budget-$port as ready"
    done
    echo "System is up: profile http://127.0.0.1:$PROFILE_PORT, budget http://127.0.0.1:$BUDGET_PORT, PostgreSQL 127.0.0.1:$DB_PORT"
}

cmd_down() {
    load_env
    local name
    # The gateway first, while the replicas can still finish its requests.
    for name in gateway $(replica_ports | sed 's/^/budget-/') profile; do
        [ -f "$RUN_DIR/procs/$name" ] && stop_process "$name"
    done
    # Anything left behind: a job without a record, or a process started by an earlier version of this script.
    if [ -n "$LAUNCHD" ]; then
        for name in $(launchctl list | awk -v prefix="$LABEL." 'index($3, prefix) == 1 { print substr($3, length(prefix) + 1) }'); do
            job_stop "$name"
        done
    fi
    for name in "$RUN_DIR"/pids/*.pid; do
        [ -f "$name" ] || continue
        kill -TERM "$(cat "$name")" 2>/dev/null || true
        rm -f "$name"
    done
    rm -f "$UPSTREAMS"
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
    [ -n "$(replica_ports)" ] || bad=1
    for name in profile gateway $(replica_ports | sed 's/^/budget-/'); do
        if [ -f "$RUN_DIR/procs/$name" ] && pid=$(job_pid "$name"); then
            port=$(port_of "$name")
            reply=$(curl -s --max-time 5 -w '\n%{http_code}' "http://127.0.0.1:$port$(health_path "$name")" || true)
            code=${reply##*$'\n'}
            echo "$name: running (pid $pid, port $port, version $(version_of "$name")), $(health_path "$name") $code ${reply%$'\n'*}"
            [ "$code" = 200 ] || bad=1
        else
            echo "$name: NOT running"
            bad=1
        fi
    done
    return $bad
}

cmd_scale() {
    [ "${1:-}" = budget ] && [[ "${2:-}" =~ ^[1-5]$ ]] || die "usage: scripts/stack.sh scale budget N (1 to 5)"
    load_env
    job_pid gateway >/dev/null || die "the system is not running; run scripts/stack.sh up first"
    local count version port
    count=$(($(replica_ports | wc -l))) # arithmetic drops the padding of macOS wc
    version=$(current_version budget)
    [ "$count" -eq 0 ] || version=$(version_of "budget-$(replica_ports | head -n 1)")
    while [ "$count" -lt "$2" ]; do
        add_replica "$version" "$(free_port)" || die "scaling stopped at $count replica(s)"
        count=$((count + 1))
    done
    while [ "$count" -gt "$2" ]; do
        remove_replica "$(replica_ports | tail -n 1)"
        count=$((count - 1))
    done
    echo "budget: $count replica(s), ports $(replica_ports | tr '\n' ' ')"
}

# Replaces the running processes of SERVICE with release VERSION. Returns through `die` with the old ones still running.
replace() { # SERVICE VERSION
    local service=$1 new=$2 old port new_port replaced=0
    if [ "$service" = budget ]; then
        local ports
        ports=$(replica_ports)
        old=$(version_of "budget-$(echo "$ports" | head -n 1)")
        # One replica at a time: the new one takes requests before the old one stops taking them.
        for port in $ports; do
            new_port=$(free_port)
            if ! add_replica "$new" "$new_port"; then
                set_current budget "$old"
                [ "$replaced" = 0 ] || echo "$replaced replica(s) already run $new; 'stack.sh rollback budget' returns them" >&2
                die "release $new is not healthy: stopped it, the old replicas keep running"
            fi
            [ "$new" = "$old" ] || echo "$old" >"$RUN_DIR/previous-budget"
            remove_replica "$port"
            replaced=$((replaced + 1))
        done
    else
        echo "note: $service has one process, so this is a restart: it does not answer for a moment"
        old=$(version_of "$service")
        port=$(port_of "$service")
        stop_process "$service"
        if ! start_process "$service" "$service" "$new" "$port"; then
            set_current "$service" "$old"
            start_process "$service" "$service" "$old" "$port" || die "neither release $new nor $old starts"
            die "release $new is not healthy: $service runs $old again"
        fi
    fi
    set_current "$service" "$new"
    echo "$service: now running release $new (was $old)"
}

cmd_rollout() {
    local service=${1:-} source=${2:-} old new
    case "$service" in profile | budget | gateway) ;; *) die "usage: scripts/stack.sh rollout profile|budget|gateway [VERSION|DIR]" ;; esac
    load_env
    job_pid gateway >/dev/null || die "the system is not running; run scripts/stack.sh up first"
    local running=$service
    [ "$service" != budget ] || running=budget-$(replica_ports | head -n 1)
    old=$(version_of "$running") || die "$service is not running; run scripts/stack.sh up first"
    if [ -z "$source" ]; then
        ./scripts/build.sh "$service"
        new=$(current_version "$service")
    elif [ -x "$RUN_DIR/releases/$source/$service" ]; then
        new=$source
    elif [ -x "$source/$service" ]; then
        new=$(basename "$(cd "$source" && pwd)")
        [[ "$new" =~ ^[A-Za-z0-9._-]+$ ]] || die "the directory name is used as the version; letters, digits, . _ - only"
        local target="$RUN_DIR/releases/$new/$service"
        if [ -e "$target" ]; then
            cmp -s "$source/$service" "$target" || die "release $new already has another $service; give the directory another name"
        else
            # Copy, then rename: an interrupted copy is never taken for the release.
            mkdir -p "$RUN_DIR/releases/$new"
            cp "$source/$service" "$target.new"
            mv -f "$target.new" "$target"
        fi
    else
        die "no $service binary in release or directory '$source'"
    fi
    if [ "$service" != gateway ]; then
        echo "== migrations of release $new"
        local flag=
        [ "$service" = profile ] && flag=--yes
        if ! DB_NAME="netly_$service" "$RUN_DIR/releases/$new/$service" migrate $flag; then
            set_current "$service" "$old"
            die "migrations failed, nothing was replaced"
        fi
    fi
    replace "$service" "$new"
}

cmd_rollback() {
    [ "${1:-}" = budget ] || die "usage: scripts/stack.sh rollback budget"
    load_env
    job_pid gateway >/dev/null || die "the system is not running; run scripts/stack.sh up first"
    local previous
    previous=$(cat "$RUN_DIR/previous-budget" 2>/dev/null) || die "there is no previous release to return to"
    [ -x "$RUN_DIR/releases/$previous/budget" ] || die "release $previous is gone from $RUN_DIR/releases"
    replace budget "$previous"
}

# After db-start a running service may answer 503 for a while: its connection pool waits between reconnection attempts,
# longer the longer the database was down (Budget Service: about 9 s after a one-minute outage; not configurable).
await_recovery() { # NAME
    job_pid "$1" >/dev/null || return 0
    local started=$SECONDS port
    port=$(port_of "$1")
    until curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:$port/health" 2>/dev/null; do
        [ $((SECONDS - started)) -lt 60 ] || die "$1 is still degraded 60 s after PostgreSQL started"
        sleep 1
    done
    echo "$1: /health 200 again after $((SECONDS - started)) s"
}

cmd_db_start() {
    load_env
    db_start
    local name
    for name in profile $(replica_ports | sed 's/^/budget-/'); do
        [ -f "$RUN_DIR/procs/$name" ] && await_recovery "$name"
    done
    return 0
}

cmd_reset() {
    [ "${1:-}" = "--yes" ] || die "reset deletes the database cluster $PGDATA with all data; run 'scripts/stack.sh reset --yes' to confirm"
    cmd_down
    rm -rf "$PGDATA"
    echo "Deleted $PGDATA; the next 'up' creates an empty database"
}

command=${1:-}
[ $# -eq 0 ] || shift
case "$command" in
up) cmd_up ;;
down) cmd_down ;;
status) cmd_status ;;
scale) cmd_scale "$@" ;;
rollout) cmd_rollout "$@" ;;
rollback) cmd_rollback "$@" ;;
db-start) cmd_db_start ;;
db-stop)
    load_env
    db_stop
    ;;
reset) cmd_reset "$@" ;;
*)
    echo "usage: scripts/stack.sh up|down|status|scale budget N|rollout SERVICE [VERSION|DIR]|rollback budget|db-start|db-stop|reset --yes" >&2
    exit 2
    ;;
esac
