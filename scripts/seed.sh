#!/usr/bin/env bash
# Demo data for the defence (СРС2, п. 5.3): two accounts with different roles and enough budget records
# to show paging and the status filter. All data is made up.
# Needs the running stack (scripts/stack.sh up). Safe to rerun: what the demo user already has is not added again.
#
#   demo.user@netly.kz  / demo-user-pass   role user,  3 income sources, essential expenses, 20 goals, 6 subscriptions, 3 debts
#   demo.admin@netly.kz / demo-admin-pass  role admin
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE=${PROFILE_URL:-http://localhost:8081}/api/v1
BUDGET=${BUDGET_URL:-http://localhost:8082}/api/v1
USER_EMAIL=demo.user@netly.kz USER_PASS=demo-user-pass
ADMIN_EMAIL=demo.admin@netly.kz ADMIN_PASS=demo-admin-pass

register() { # 201 new, 409 already there; anything else is an error
    local code
    code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$PROFILE/auth/register" -H "Content-Type: application/json" \
        -d "{\"email\": \"$1\", \"password\": \"$2\"}")
    [[ $code == 201 || $code == 409 ]] || { echo "register $1: HTTP $code" >&2; exit 1; }
}
login() {
    curl -sf -X POST "$PROFILE/auth/login" -H "Content-Type: application/json" \
        -d "{\"email\": \"$1\", \"password\": \"$2\"}" | jq -er .accessToken
}
post() {
    curl -sf -o /dev/null -X POST "$BUDGET/$1" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d "$2" \
        || { echo "POST /$1 failed: $2" >&2; exit 1; }
}

register "$USER_EMAIL" "$USER_PASS"
register "$ADMIN_EMAIL" "$ADMIN_PASS"
# ponytail: make-admin goes to the database directly, as the README documents; the API has no endpoint to grant a role.
(set -a && . ./.env && set +a && DB_NAME=netly_profile .run/bin/profile make-admin "$ADMIN_EMAIL" >/dev/null)

TOKEN=$(login "$USER_EMAIL" "$USER_PASS")
year=$(($(date +%Y) + 1))

# Guaranteed 1620 a month (hourly 6 x 20 h a week = 520, plus 1100) and 150 of tips on top. After 650 of essential
# expenses, subscriptions and debts, what is left funds some of the goals but not all of them.
profile() { # METHOD PATH [JSON BODY]
    curl -sf -X "$1" "$PROFILE/$2" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" ${3:+-d "$3"} \
        || { echo "$1 /$2 failed" >&2; exit 1; }
}
sources=$(profile GET income-sources | jq .total)
if [[ $sources == 0 ]]; then
    profile POST income-sources '{"name": "Barista shifts", "payPeriod": "hourly", "rate": 6, "unitsPerWeek": 20}' >/dev/null
    profile POST income-sources '{"name": "Junior developer", "payPeriod": "monthly", "rate": 1100}' >/dev/null
    profile POST income-sources '{"name": "Tips", "payPeriod": "fixed", "rate": 150, "isRegular": false}' >/dev/null
fi
profile PUT expenses '{"rent": 350, "food": 200, "utilities": 60, "transport": 40}' >/dev/null

# 20 goals: 12 active, 5 completed, 3 archived, so ?status= and ?limit=&offset= have something to cut
goals=$(curl -sf "$BUDGET/goals?limit=1" -H "Authorization: Bearer $TOKEN" | jq .total)
names=(Laptop Vacation "Emergency fund" Bicycle Phone "Winter coat" Course Guitar Camera "Car repair"
    Furniture Concert Watch Tablet Headphones "Gym year" Books Tent Monitor Gift)
for i in "${!names[@]}"; do
    [[ $goals == 0 ]] || break # seeded before
    status=active
    ((i >= 12)) && status=completed
    ((i >= 17)) && status=archived
    target=$(((i + 1) * 150))
    saved=$(((i * 37) % target))
    [[ $status == completed ]] && saved=$target
    post goals "{\"name\": \"${names[$i]}\", \"targetAmount\": $target, \"savedAmount\": $saved,
        \"targetDate\": \"$year-$(printf %02d $((i % 12 + 1)))-15\", \"priority\": $((i % 10 + 1)), \"status\": \"$status\"}"
done

# Gym is charged in three days, so the summary's list of upcoming payments is not empty.
soon=$(date -v+3d +%F 2>/dev/null || date -d '+3 days' +%F)
subs=('Netflix|119.88|yearly' 'Spotify|4.99|monthly' 'iCloud|0.99|monthly' 'Gym|45|monthly' 'Notion|24|quarterly' 'Coffee club|3.5|weekly')
for s in "${subs[@]}"; do
    IFS='|' read -r name price cycle <<<"$s"
    charge=$year-01-10
    [[ $name == Gym ]] && charge=$soon
    code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BUDGET/subscriptions" -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/json" \
        -d "{\"name\": \"$name\", \"price\": $price, \"billingCycle\": \"$cycle\", \"nextChargeDate\": \"$charge\"}")
    [[ $code == 201 || $code == 409 ]] || { echo "subscription $name: HTTP $code" >&2; exit 1; } # 409: seeded before
done

if [[ $goals == 0 ]]; then
    post debts "{\"creditor\": \"Kaspi Bank\", \"amount\": 1200, \"dueDate\": \"$year-06-30\"}"
    post debts "{\"creditor\": \"Halyk Bank\", \"amount\": 450, \"dueDate\": \"$year-03-01\"}"
    post debts "{\"creditor\": \"Friend\", \"amount\": 80, \"dueDate\": \"$year-01-31\"}"
fi

echo "seeded: $USER_EMAIL (user), $ADMIN_EMAIL (admin)"
curl -s "$BUDGET/goals?limit=1" -H "Authorization: Bearer $TOKEN" | jq -c '{goals_total: .total}'
