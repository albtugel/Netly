#!/usr/bin/env bash
# Demo data for the defence (СРС2, п. 5.3): two accounts with different roles and enough budget records
# to show paging and the status filter. All data is made up.
# Needs the running stack (scripts/stack.sh up). Safe to rerun: existing accounts are reused, records are added again.
#
#   demo.user@netly.kz  / demo-user-pass   role user,  20 goals, 6 subscriptions, 3 debts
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

# 20 goals: 12 active, 5 completed, 3 archived, so ?status= and ?limit=&offset= have something to cut
names=(Laptop Vacation "Emergency fund" Bicycle Phone "Winter coat" Course Guitar Camera "Car repair"
    Furniture Concert Watch Tablet Headphones "Gym year" Books Tent Monitor Gift)
for i in "${!names[@]}"; do
    status=active
    ((i >= 12)) && status=completed
    ((i >= 17)) && status=archived
    target=$(((i + 1) * 150))
    saved=$(((i * 37) % target))
    [[ $status == completed ]] && saved=$target
    post goals "{\"name\": \"${names[$i]}\", \"targetAmount\": $target, \"savedAmount\": $saved,
        \"targetDate\": \"$year-$(printf %02d $((i % 12 + 1)))-15\", \"priority\": $((i % 10 + 1)), \"status\": \"$status\"}"
done

subs=('Netflix|119.88|yearly' 'Spotify|4.99|monthly' 'iCloud|0.99|monthly' 'Gym|45|monthly' 'Notion|24|quarterly' 'Coffee club|3.5|weekly')
for s in "${subs[@]}"; do
    IFS='|' read -r name price cycle <<<"$s"
    code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BUDGET/subscriptions" -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/json" \
        -d "{\"name\": \"$name\", \"price\": $price, \"billingCycle\": \"$cycle\", \"nextChargeDate\": \"$year-01-10\"}")
    [[ $code == 201 || $code == 409 ]] || { echo "subscription $name: HTTP $code" >&2; exit 1; } # 409: seeded before
done

post debts "{\"creditor\": \"Kaspi Bank\", \"amount\": 1200, \"dueDate\": \"$year-06-30\"}"
post debts "{\"creditor\": \"Halyk Bank\", \"amount\": 450, \"dueDate\": \"$year-03-01\"}"
post debts "{\"creditor\": \"Friend\", \"amount\": 80, \"dueDate\": \"$year-01-31\"}"

echo "seeded: $USER_EMAIL (user), $ADMIN_EMAIL (admin)"
curl -s "$BUDGET/goals?limit=1" -H "Authorization: Bearer $TOKEN" | jq -c '{goals_total: .total}'
