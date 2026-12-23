#!/usr/bin/env bash
# Checks scaling, self-healing and a rolling update under load. Needs the running stack, curl and jq.
#
#   scripts/rollout-check.sh [VERSION|DIR]   what to roll out, as for `stack.sh rollout budget`; without it
#                                            Budget Service is built first (not counted as part of the check)
#
# Scales Budget Service to 3 replicas, keeps sending GET, POST and DELETE requests through the gateway, kills one
# replica with kill -9 (macOS, where launchd starts it again), rolls out the release and scales back to 1.
# Fails if any request failed. The one exception: a POST or DELETE that was in flight on the killed replica is
# counted separately, because the gateway must not repeat it (the replica may have done the work already).
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || {
    echo "error: .env not found; run scripts/init-env.sh and scripts/stack.sh up first" >&2
    exit 1
}
BUDGET_PORT=$(. ./.env && echo "${BUDGET_PORT:-8082}")
API=http://127.0.0.1:$BUDGET_PORT/api/v1
TOKEN=$(./scripts/dev-token.sh) # a new user, so the check touches nobody's records
WORKERS=4

release=${1:-}
if [ -z "$release" ]; then
    ./scripts/build.sh budget
    release=$(basename "$(dirname "$(readlink .run/bin/budget)")")
fi

TMP=$(mktemp -d)
LOG=$TMP/requests # one line per request: verdict method status replica-port
: >"$LOG"
stop_load() {
    touch "$TMP/stop"
    wait
}
cleanup() {
    stop_load
    ./scripts/stack.sh scale budget 1 >/dev/null || true
    rm -rf "$TMP"
}
trap cleanup EXIT

send() { # WORKER METHOD PATH EXPECTED_STATUS [JSON]
    local status port verdict=ok
    status=$(curl -s --max-time 40 -o "$TMP/body$1" -D "$TMP/headers$1" -w '%{http_code}' -X "$2" "$API/$3" \
        -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' ${5:+-d "$5"}) || true
    port=$(tr -d '\r' <"$TMP/headers$1" | awk 'tolower($1) == "x-served-by:" { print $2 }')
    [ "$status" = "$4" ] || verdict=failed
    echo "$verdict $2 $status ${port:-none}" >>"$LOG"
    [ "$verdict" = ok ]
}

worker() { # NUMBER
    local i=0
    while [ ! -f "$TMP/stop" ]; do
        i=$((i + 1))
        send "$1" GET summary 200 || true
        if send "$1" POST subscriptions 201 \
            "{\"name\":\"check $1-$i\",\"price\":1,\"billingCycle\":\"monthly\",\"nextChargeDate\":\"2099-01-01\"}"; then
            send "$1" DELETE "subscriptions/$(jq -r .id "$TMP/body$1")" 204 || true
        fi
        sleep 0.05
    done
}

now() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

echo "== scaling budget to 3 replicas"
./scripts/stack.sh scale budget 3

echo "== load: $WORKERS workers, GET summary, POST and DELETE subscriptions"
for n in $(seq 1 $WORKERS); do
    worker "$n" &
done
sleep 10

killed=none
if [ "$(uname)" = Darwin ]; then
    # "budget-<port>: running (pid <pid>, ..." -> "<pid> <port>"
    read -r pid killed < <(./scripts/stack.sh status | sed -n 's/^budget-\([0-9]*\): running (pid \([0-9]*\),.*/\2 \1/p' | head -n 1)
    echo "== kill -9 budget-$killed (pid $pid)"
    started=$(now)
    kill -9 "$pid"
    tries=0
    until sleep 0.1 && curl -fsS --max-time 3 -o /dev/null "http://127.0.0.1:$killed/health" 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 300 ] || {
            echo "FAIL launchd did not bring budget-$killed back within 30 s" >&2
            exit 1
        }
    done
    elapsed=$(awk "BEGIN { printf \"%.2f\", $(now) - $started }")
    new_pid=$(./scripts/stack.sh status | sed -n "s/^budget-$killed: running (pid \([0-9]*\),.*/\1/p")
    echo "budget-$killed answers /health again after $elapsed s (new pid $new_pid)"
    sleep 5
else
    echo "== no launchd here: the self-healing part is skipped"
fi

echo "rollout" >>"$LOG"
echo "== rolling out release $release"
./scripts/stack.sh rollout budget "$release"
sleep 10
stop_load

echo "== result"
# Only before the rollout, only a 502 from the killed replica, only for requests that change data.
awk -v killed="$killed" '
    $1 == "rollout" { after = 1; next }
    {
        total++
        served[$4]++
        if ($1 == "ok") next
        if (!after && $4 == killed && $3 == 502 && $2 != "GET") { lost++; next }
        failed++
        if (failed <= 10) print "  failed: " $2 " " $3 " from " $4
    }
    END {
        printf "requests: %d, failed: %d, POST/DELETE lost on the killed replica: %d\n", total, failed, lost
        print "requests per replica:"
        for (port in served) print "  " port ": " served[port]
        exit (failed > 0 || total == 0)
    }
' "$LOG"
echo "Rollout check passed"
