#!/usr/bin/env bash
# End-to-end check of the running stack: health, authentication, budget CRUD, the summary cache,
# the income from Profile Service, request ids, metrics and a database outage. Stops at the first failure.
#
# Needs the stack up (scripts/init-env.sh once, then scripts/stack.sh up), curl, jq and openssl.
# It stops PostgreSQL for a few seconds and starts it again, also when a check fails.
# Registers two new accounts per run and deletes the budget records it creates.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || {
    echo "error: .env not found; run scripts/init-env.sh and scripts/stack.sh up first" >&2
    exit 1
}
PROFILE_PORT=$(. ./.env && echo "${PROFILE_PORT:-8081}")
BUDGET_PORT=$(. ./.env && echo "${BUDGET_PORT:-8082}")
PROFILE=http://localhost:$PROFILE_PORT
BUDGET=http://localhost:$BUDGET_PORT
BUDGET_LOG=.run/logs/budget.log
API=$BUDGET/api/v1
RUN="$(date +%s)-$RANDOM"
PASSWORD=$(openssl rand -hex 16)
FUTURE="$(($(date +%Y) + 2))-06-30"

TMP=$(mktemp -d)
POSTGRES_STOPPED=
cleanup() {
    if [ -n "$POSTGRES_STOPPED" ]; then ./scripts/stack.sh db-start; fi
    rm -f "$TMP/body" "$TMP/headers"
    rmdir "$TMP"
}
trap cleanup EXIT

pass() { echo "PASS $1"; }
fail() {
    echo "FAIL $1" >&2
    exit 1
}

# request METHOD URL [TOKEN] [JSON BODY] [more curl arguments]; sets STATUS and SECONDS_TAKEN
request() {
    local method=$1 url=$2 token=${3:-} data=${4:-} result
    shift $(($# < 4 ? $# : 4))
    : >"$TMP/body"
    result=$(curl -s --max-time 15 -o "$TMP/body" -D "$TMP/headers" -w '%{http_code} %{time_total}' -X "$method" "$url" \
        -H 'Content-Type: application/json' ${token:+-H "Authorization: Bearer $token"} ${data:+-d "$data"} "$@") || true
    STATUS=${result% *}
    SECONDS_TAKEN=${result#* }
}

# expect DESCRIPTION STATUS [jq condition on the body]
expect() {
    [ "$STATUS" = "$2" ] || fail "$1: HTTP $STATUS instead of $2: $(cat "$TMP/body")"
    if [ -n "${3:-}" ]; then
        jq -e "$3" "$TMP/body" >/dev/null || fail "$1: the body does not satisfy $3: $(cat "$TMP/body")"
    fi
    pass "$1 -> $2"
}

header() { tr -d '\r' <"$TMP/headers" | awk -F': ' -v name="$1" 'tolower($1) == tolower(name) { print $2 }'; }
expect_cache() { # DESCRIPTION HIT|MISS [jq condition]
    expect "$1, X-Cache: $2" 200 "${3:-}"
    [ "$(header X-Cache)" = "$2" ] || fail "$1: X-Cache is '$(header X-Cache)' instead of $2"
}
field() { jq -r "$1" "$TMP/body"; }

echo "== Health"
for url in $PROFILE $BUDGET; do
    request GET "$url/"
    expect "GET $url/" 200 '.service | startswith("netly-")'
    request GET "$url/health"
    expect "GET $url/health" 200 '.status == "ok" and .checks.database == "up"'
done

echo "== Authentication"
for user in a b; do
    request POST $PROFILE/api/v1/auth/register "" "{\"email\":\"smoke-$user-$RUN@netly.test\",\"password\":\"$PASSWORD\",\"role\":\"admin\"}"
    expect "register user $user, role admin in the body is ignored" 201 '.role == "user"'
done
request POST $PROFILE/api/v1/auth/login "" "{\"email\":\"smoke-a-$RUN@netly.test\",\"password\":\"wrong $PASSWORD\"}"
expect "login with a wrong password" 401 '.error.code == "unauthorized"'
request POST $PROFILE/api/v1/auth/login "" "{\"email\":\"smoke-a-$RUN@netly.test\",\"password\":\"$PASSWORD\"}"
expect "login user a" 200 '.tokenType == "Bearer"'
TOKEN=$(field .accessToken)
request POST $PROFILE/api/v1/auth/login "" "{\"email\":\"smoke-b-$RUN@netly.test\",\"password\":\"$PASSWORD\"}"
expect "login user b" 200 '.tokenType == "Bearer"'
OTHER=$(field .accessToken)
request GET $PROFILE/api/v1/users/me "$TOKEN"
expect "GET /users/me with the token" 200 ".email == \"smoke-a-$RUN@netly.test\""
request GET $PROFILE/api/v1/admin/users "$TOKEN"
expect "GET /admin/users as a user" 403

echo "== Budget CRUD"
# crud RESOURCE CREATE_BODY INVALID_BODY PATCH_BODY CONDITION_AFTER_PATCH; sets ID
crud() {
    request GET "$API/$1"
    expect "$1: list without a token" 401
    request POST "$API/$1" "$TOKEN" "$3"
    expect "$1: invalid body" 422 '.error.code == "validation_failed"'
    request POST "$API/$1" "$TOKEN" "$2"
    expect "$1: create" 201
    ID=$(field .id)
    request GET "$API/$1/$ID" "$TOKEN"
    expect "$1: read" 200 ".id == \"$ID\""
    request GET "$API/$1" "$TOKEN"
    expect "$1: list" 200 '.total == 1'
    request GET "$API/$1/$ID" "$OTHER"
    expect "$1: another user reads the record" 404
    request PATCH "$API/$1/$ID" "$OTHER" "$4"
    expect "$1: another user updates the record" 404
    request DELETE "$API/$1/$ID" "$OTHER"
    expect "$1: another user deletes the record" 404
    request PATCH "$API/$1/$ID" "$TOKEN" "$4"
    expect "$1: update" 200 "$5"
}
crud subscriptions \
    "{\"name\":\"Netflix\",\"price\":119.88,\"billingCycle\":\"yearly\",\"nextChargeDate\":\"$FUTURE\"}" \
    "{\"name\":\" \",\"price\":-1,\"billingCycle\":\"yearly\",\"nextChargeDate\":\"$FUTURE\"}" \
    '{"price":239.76}' '.monthlyCost == 19.98'
SUBSCRIPTION=$ID
crud debts \
    "{\"creditor\":\"Kaspi Bank\",\"amount\":1200,\"dueDate\":\"$FUTURE\"}" \
    "{\"creditor\":\"Kaspi Bank\",\"amount\":0,\"dueDate\":\"$FUTURE\"}" \
    '{"amount":900}' '.amount == 900'
DEBT=$ID
crud goals \
    "{\"name\":\"Laptop\",\"targetAmount\":1500,\"savedAmount\":300,\"targetDate\":\"$FUTURE\",\"priority\":8}" \
    "{\"name\":\"Laptop\",\"targetAmount\":1500,\"targetDate\":\"$FUTURE\",\"priority\":11}" \
    '{"priority":3}' '.priority == 3'
GOAL=$ID
request POST "$API/goals/$GOAL/contributions" "$TOKEN" '{"amount":600}'
expect "goal contribution raises savedAmount" 201 '.goal.savedAmount == 900'
request POST "$API/goals/$GOAL/contributions" "$OTHER" '{"amount":1}'
expect "another user contributes to the goal" 404

echo "== Summary cache"
request GET $API/summary "$TOKEN"
expect_cache "summary after the writes" MISS '.subscriptionsMonthly == 19.98 and .counts == {subscriptions: 1, debts: 1, goals: 1}'
request GET $API/summary "$TOKEN"
expect_cache "summary again" HIT '.subscriptionsMonthly == 19.98'
request PATCH "$API/subscriptions/$SUBSCRIPTION" "$TOKEN" '{"price":119.88}'
expect "PATCH invalidates the summary" 200
request GET $API/summary "$TOKEN"
expect_cache "summary after PATCH has the new figures" MISS '.subscriptionsMonthly == 9.99'

echo "== Income and free balance"
request POST $PROFILE/api/v1/income-sources "$TOKEN" '{"name":"Salary","payPeriod":"monthly","rate":1000}'
expect "add a regular income source" 201 '.monthlyAmount == 1000'
INCOME=$(field .id)
request POST $PROFILE/api/v1/income-sources "$TOKEN" '{"name":"Tips","payPeriod":"fixed","rate":200,"isRegular":false}'
expect "add an irregular income source" 201
request GET "$PROFILE/api/v1/income-sources/$INCOME" "$OTHER"
expect "another user reads the income source" 404
request PUT $PROFILE/api/v1/expenses "$TOKEN" '{"rent":300}'
expect "set the essential expenses" 200 '.total == 300'
request GET $PROFILE/api/v1/users/me/baseline "$TOKEN"
expect "baseline" 200 '.incomeGuaranteed == 1000 and .incomeExpected == 1200 and .essentialExpenses == 300'
request GET $API/summary "$TOKEN"
expect_cache "cached summary has the new income at once" HIT '.budgetStatus == "balanced" and .baseline.incomeGuaranteed == 1000
    and ((.freeBalance - (1000 - 300 - .subscriptionsMonthly - .debtsMonthly)) | fabs) < 0.001
    and (.goalFunding | length == 1 and all(.isFunded)) and .deficit == 0'

echo "== Request id and logs"
REQUEST_ID="smoke-$RUN"
request GET $API/summary "$TOKEN" "" -H "X-Request-ID: $REQUEST_ID"
expect_cache "summary with X-Request-ID" HIT
[ "$(header X-Request-ID)" = "$REQUEST_ID" ] || fail "X-Request-ID was not echoed"
pass "X-Request-ID is echoed"
LOGGED=
for _ in 1 2 3 4 5; do
    if jq -R -e -n --arg id "$REQUEST_ID" '[inputs | fromjson? | select(.requestId == $id and .message == "request completed"
        and .level == "info" and .status == "200" and .time and .durationMs)] | length == 1' "$BUDGET_LOG" >/dev/null; then
        LOGGED=yes
        break
    fi
    sleep 1
done
[ -n "$LOGGED" ] || fail "no JSON 'request completed' line with requestId $REQUEST_ID in $BUDGET_LOG"
pass "$BUDGET_LOG has the JSON access-log line with requestId $REQUEST_ID"
jq -R -e -n --arg id "$REQUEST_ID" 'any(inputs | fromjson?; .requestId == $id and .path == "/api/v1/users/me/baseline")' \
    .run/logs/profile.log >/dev/null || fail "Profile Service did not log requestId $REQUEST_ID for the baseline"
pass "the request id reaches Profile Service"

echo "== Metrics"
for url in $PROFILE $BUDGET; do
    request GET "$url/metrics"
    expect "GET $url/metrics" 200
    for metric in 'http_requests_total{' 'http_request_duration_seconds_count{' 'process_start_time_seconds '; do
        grep -qF "$metric" "$TMP/body" || fail "$url/metrics has no $metric"
    done
    pass "$url/metrics has request counts, durations and the start time"
done
grep -qF 'summary_cache_events_total{event="hit"}' "$TMP/body" || fail "Budget metrics have no summary cache hits"
pass "Budget metrics count the summary cache events"

echo "== Database outage"
# User a's summary was cached seconds ago; user b has never asked for one.
POSTGRES_STOPPED=yes
./scripts/stack.sh db-stop
for url in $PROFILE $BUDGET; do
    request GET "$url/health"
    expect "database stopped: GET $url/health" 503 '.status == "degraded" and .checks.database == "down"'
done
request GET $API/summary "$TOKEN"
expect_cache "database stopped: cached summary" HIT '.subscriptionsMonthly == 9.99 and .budgetStatus == "unknown"'
request GET $API/summary "$OTHER"
expect "database stopped: uncached summary after ${SECONDS_TAKEN} s" 503 '.error.code == "service_unavailable"'

./scripts/stack.sh db-start
POSTGRES_STOPPED=
for url in $PROFILE $BUDGET; do
    for _ in $(seq 1 60); do
        request GET "$url/health"
        [ "$STATUS" = 200 ] && break
        sleep 1
    done
    expect "database started again: GET $url/health" 200 '.checks.database == "up"'
done
request GET $API/summary "$OTHER"
expect_cache "database started again: user b's summary" MISS '.totalMonthlyCommitments == 0'

echo "== Delete"
for record in "subscriptions/$SUBSCRIPTION" "debts/$DEBT" "goals/$GOAL"; do
    request DELETE "$API/$record" "$TOKEN"
    expect "${record%/*}: delete" 204
    request GET "$API/$record" "$TOKEN"
    expect "${record%/*}: read after delete" 404
done

echo "All smoke checks passed"
