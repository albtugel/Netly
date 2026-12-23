# netly-budget

Responsibility: subscriptions, debts, savings goals and their contributions, free-balance calculation.

Framework: Hummingbird 2. Default port: 8082.

## Run

```bash
../../scripts/init-env.sh           # once: creates .env with a generated DB_PASSWORD and JWT_SECRET
../../scripts/stack.sh db-start     # PostgreSQL from .run/pgdata, with both databases
set -a && . ../../.env && set +a
DB_NAME=netly_budget swift run App migrate
DB_NAME=netly_budget swift run
```

| Variable | Default   | Purpose            |
| -------- | --------- | ------------------ |
| `PORT`   | `8082`    | HTTP port          |
| `SERVICE_VERSION` | `dev` | Release name, returned as `version` by `GET /` |
| `JWT_SECRET` | — | HS256 key shared with Profile Service, at least 32 bytes, required; the service refuses to start without it (`migrate` and `rollback` do not need it) |
| `DB_HOST` | — | PostgreSQL host, required |
| `DB_PORT` | `5432` | PostgreSQL port |
| `DB_NAME` | — | Database name, required |
| `DB_USER` | — | Database user, required |
| `DB_PASSWORD` | — | Database password, required |
| `DB_SSLMODE` | — | `require` forces TLS; otherwise the connection is plain, as on this machine |
| `PROFILE_SERVICE_URL` | `http://localhost:8081` | Where to ask for the income and essential expenses; an http or https URL, anything else stops start-up |
| `LOG_LEVEL` | `info` | `trace`, `debug`, `info`, `notice`, `warning`, `error` or `critical`; anything else stops start-up with a message |
| `SUMMARY_CACHE_TTL_SECONDS` | `60` | How long `GET /api/v1/summary` is served from the in-process cache, 0 to 86400 seconds; `0` turns the cache off |

The connection is configured only through these variables; [`.env.example`](../../.env.example) lists them, and the secrets (`DB_PASSWORD`, `JWT_SECRET`) have no value in the repository. The service refuses to start if a required one is missing, and on start-up logs the server it connected to (never the password or the JWT secret):

```json
{"time":"2026-11-18T10:04:42.207Z","level":"info","service":"netly-budget","message":"Connected to PostgreSQL 16.16 at localhost:5440, database netly_budget as netly"}
```

## Health, logs and metrics

- **`GET /health`** runs `SELECT 1` through the database client with a hard 2 second limit: `200 {"status":"ok","service":"netly-budget","checks":{"database":"up"}}`, or `503 {"status":"degraded","service":"netly-budget","checks":{"database":"down"}}` when the database is unreachable, failing or slower than that. The cause goes to the log as a warning, not into the body. Code: [`Observability/Health.swift`](Sources/App/Observability/Health.swift).
- **Logs** are one JSON object per line on stdout: `time` (UTC, milliseconds), `level`, `service`, `message`, `requestId` when the line belongs to a request, then the other fields as strings. `LOG_LEVEL` sets the threshold. Every request writes one `request completed` line with `method`, `path` (the route template, `unmatched` for an unknown route), `status` and `durationMs`; status 500 and above is logged at `error`. Handler: [`JSONLogHandler.swift`](Sources/App/Observability/JSONLogHandler.swift).
- **Request id.** A valid client `X-Request-ID` (1 to 64 printable ASCII characters) is kept, otherwise one is generated; it is echoed in the `X-Request-ID` response header, errors included, and appears in every log line of the request, including the summary cache's `hit`, `miss`, `store` and `invalidated` lines.
- **`GET /metrics`** (Prometheus text format 0.0.4, no token): `http_requests_total{method,route,status}`, the `http_request_duration_seconds` histogram, `process_start_time_seconds` and `summary_cache_events_total{event}`. The values live in the process and restart from zero with it.

```bash
# the log of scripts/stack.sh up; -R with fromjson? skips any line that is not JSON
jq -cR 'fromjson? | select(.requestId == "demo-req-1")' ../../.run/logs/budget.log
curl -s localhost:8082/metrics | grep '^http_requests_total'
```

## Database schema and migrations

The schema lives in migrations under [`Sources/App/Database/Migrations`](Sources/App/Database/Migrations), applied with [`postgres-migrations`](https://github.com/hummingbird-project/postgres-migrations):

| Command        | What it does                                                         |
| -------------- | -------------------------------------------------------------------- |
| `App migrate`  | Applies pending migrations in one transaction; on an empty database it creates the whole schema |
| `App rollback` | Reverts the newest migration                                         |
| `App` / `App serve` | Starts the server; refuses to start if the schema is behind the code |

`scripts/stack.sh up` runs `migrate` before it starts `budget`. By hand, with the settings of `.env` loaded: `DB_NAME=netly_budget .run/bin/budget migrate` and `DB_NAME=netly_budget .run/bin/budget rollback` from the repository root.

Tables, keys, constraints, index rationale and the ER diagram: [`docs/database.md`](../../docs/database.md).

## Test

```bash
swift test
```

Integration tests against a real PostgreSQL run only when the `DB_*` variables are set and `DB_NAME` ends in `_test`; each test empties the tables first, so the working `netly_budget` is never touched:

```bash
set -a && . ../../.env && set +a && DB_NAME=netly_budget_test swift test
```

`scripts/test.sh budget` from the repository root recreates the empty test database and runs the tests against it.

## Summary cache

`GET /api/v1/summary` adds up what the user owes every month: subscriptions' `monthlyCost`, debts' `monthlyPayment` and the `requiredMonthlyContribution` of active goals. It costs three repository reads, so that part is kept per user in the `SummaryCache` actor ([`Sources/App/Cache`](Sources/App/Cache/SummaryCache.swift)) for `SUMMARY_CACHE_TTL_SECONDS`.

- **Income is not cached.** The free balance, goal funding and deficit are computed on every request from Profile Service's baseline (the caller's token, 2 s limit), because this service cannot know when the income changes. Without an answer the summary is still `200`, with `budgetStatus: unknown`.
- **Invalidation.** Creating, updating or deleting a subscription, debt or goal, and adding a goal contribution, drop the caller's entry before the response is sent, so the next read recomputes. Other users' entries stay.
- **Failures are not cached.** If a repository read fails, the client gets the usual error body (`500 internal_error`, or `503 service_unavailable` when the reads have not finished 5 seconds after the miss; the abandoned reads are not guaranteed to stop), the next request tries again, and a still-valid cached entry keeps being served while the database is down.
- **Bounded.** At most 10 000 entries; when full, the oldest one goes.
- **Logs and metrics.** `summary cache miss`, `hit`, `store`, `expired`, `invalidated` (with the `reason`, e.g. `subscriptions updated`) and `summary computation failed`, each with the `userId` and the `requestId`. Each event except the failure also increments `summary_cache_events_total{event=…}`.
- **Concurrent misses are not coalesced.** N simultaneous requests of one user compute and store N times (N x 3 reads).
- **Several instances.** Each has its own cache. Triggers (migration `003`) `NOTIFY summary_changed` on every committed write, and each instance `LISTEN`s ([`SummaryChangeListener`](Sources/App/Cache/SummaryChangeListener.swift)) and drops that user's entry, ignoring its own writes by `application_name`. It clears the whole cache (`summary cache cleared`) every time it starts listening again, since notifications sent meanwhile are lost; while PostgreSQL is down the entries stay and are served. Known limit: a read on another instance in the milliseconds before the notification arrives can still return the old summary.

Manual check with real requests and logs: [`docs/async-scenario.md`](../../docs/async-scenario.md).

## Errors

Every error is returned as `{"error": {"code": …, "message": …, "details": […]}}`: a stable machine-readable `code`, a human-readable `message` and, for validation failures, `details` with one entry per invalid field. Validation collects all violations of a request instead of stopping at the first one.

```json
{
  "error": {
    "code": "validation_failed",
    "message": "2 fields are invalid",
    "details": [
      { "field": "name", "code": "blank", "message": "Must not be blank" },
      { "field": "priority", "code": "out_of_range", "message": "Must be between 1 and 10" }
    ]
  }
}
```

| Status | `code`              | When                                                        |
| ------ | ------------------- | ----------------------------------------------------------- |
| 400    | `malformed_json`    | The body is not valid JSON                                  |
| 401    | `unauthorized`      | Missing, malformed, foreign-signed or expired bearer token  |
| 404    | `not_found`         | Unknown route, or a record that does not exist for the user |
| 409    | `conflict`          | A subscription with the same name (case-insensitive) exists |
| 422    | `validation_failed` | A field is missing, has the wrong type or breaks a rule     |
| 500    | `internal_error`    | Unexpected failure; details are logged, not returned        |
| 503    | `service_unavailable` | `GET /api/v1/summary` missed the cache and its reads had not finished after 5 seconds, e.g. the database is down or stalled |

## Endpoints

Full contract: [`docs/api/budget-service.openapi.yaml`](../../docs/api/budget-service.openapi.yaml). Rules and examples for every operation: [`docs/api/budget-service.md`](../../docs/api/budget-service.md). For a development token, run `scripts/dev-token.sh` from the repository root.

All `/api/v1` routes require `Authorization: Bearer <jwt>` and only see the caller's own records; another user's record answers `404`.

| Method | Path                       | Description                                       |
| ------ | -------------------------- | ------------------------------------------------- |
| GET    | `/`                        | Service name and `version`, without touching the database |
| GET    | `/health`                  | Health check including the database: `200` or `503` |
| GET    | `/metrics`                 | Prometheus metrics                                |
| POST   | `/api/v1/{resource}`       | Create; `201` with a `Location` header            |
| GET    | `/api/v1/{resource}`       | List, `?limit=1..100` (default 50) `&offset=0..`  |
| GET    | `/api/v1/{resource}/{id}`  | Read one                                          |
| PATCH  | `/api/v1/{resource}/{id}`  | Partial update; the merged record is re-validated |
| DELETE | `/api/v1/{resource}/{id}`  | Delete; `204`                                     |
| POST   | `/api/v1/goals/{id}/contributions` | Top up a goal: records the contribution and raises `savedAmount` in one transaction; `201` |
| GET    | `/api/v1/goals/{id}/contributions` | The goal's contributions, oldest first, paged like any list |
| GET    | `/api/v1/summary`          | Monthly commitments, free balance, goal funding and payments due within 7 days; commitments cached for `SUMMARY_CACHE_TTL_SECONDS`, `X-Cache: HIT` or `MISS` |

`{resource}` is `subscriptions`, `debts` or `goals`. `GET /api/v1/goals` also accepts `?status=active|completed|archived`.

| Resource     | Fields                                                                                                                                                              | Read-only                     |
| ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------- |
| subscription | `name` 1–100 chars; `price` > 0, ≤ 1 000 000; `billingCycle` `weekly` \| `monthly` \| `quarterly` \| `yearly`; `nextChargeDate`                                     | `monthlyCost`                 |
| debt         | `creditor` 1–100 chars; `amount` > 0, ≤ 100 000 000; `dueDate` after today                                                                                         | `monthlyPayment`              |
| goal         | `name` 1–100 chars; `targetAmount` > 0; `savedAmount` 0..`targetAmount` (default 0); `targetDate` after today; `priority` 1–10; `status` `active` \| `completed` \| `archived` | `requiredMonthlyContribution` |
| contribution | `amount` > 0, `savedAmount + amount` ≤ `targetAmount`; `note` optional, 1–200 chars | `goalId`, no `updatedAt` |

Every resource also has read-only `id`, `createdAt` and `updatedAt`. Money has at most two decimal places; dates are `YYYY-MM-DD`. A "date after today" rule applies only when the client sets or changes that date, so an overdue debt can still be edited.

`GET /health` response:

```json
{ "status": "ok", "service": "netly-budget", "checks": { "database": "up" } }
```

With the database down the status is `503` and the body `{ "status": "degraded", "service": "netly-budget", "checks": { "database": "down" } }`.
