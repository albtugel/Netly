# Netly

[![CI](https://github.com/albtugel/Netly/actions/workflows/ci.yml/badge.svg)](https://github.com/albtugel/Netly/actions/workflows/ci.yml)

## Domain

Personal finance: tracking income, mandatory expenses, subscriptions, debts, actual spending and savings goals. The app converts income of different periodicity into a monthly equivalent, computes the free balance and distributes it across goals by priority.

On top of the budget plan, Netly shows the user's route for the day on a map together with the amount spent at each place.

The client is an iOS app built with SwiftUI. The backend consists of three independent microservices written in Swift.

The business problem, user stories with acceptance criteria and the decomposition into microservices: [`docs/requirements.md`](docs/requirements.md).

## Architecture

![Netly architecture](docs/architecture.png)

> The diagram currently shows Profile Service and Budget Service. `spending-service` is described below and will be added to the diagram along with its implementation.

The client talks to all three services directly over HTTPS. Authentication is based on JWT: the token is issued by Profile Service, while Budget Service and Spending Service verify its signature with a shared secret. The token is signed with HS256, carries the user id in `sub` and an expiry in `exp`; the shared `JWT_SECRET` is required and at least 32 bytes long, and both services refuse to start otherwise. The databases live on the internal network and are not reachable from outside.

The system contains a single synchronous call, in one direction only: Budget Service asks Profile Service for the monthly income and mandatory expenses. There are no reverse calls and no cycles.

Spending Service neither calls other services nor is called by them, and location data never leaves its own database.

| Service            | Responsibility                                                          | Port |
| ------------------ | ----------------------------------------------------------------------- | ---- |
| `profile-service`  | Authentication, onboarding, income sources, mandatory expenses          | 8081 |
| `budget-service`   | Subscriptions, debts, goals, free-balance calculation                   | 8082 |
| `spending-service` | Actual spending, route, matching purchases to places, daily map         | 8083 |

## Daily Spending Map (planned)

### What the user sees

- The route line for the day.
- Pins at the places where money was spent; the pin size is proportional to the amount.
- Tapping a pin shows the merchant, the time and the amount.
- A daily total broken down by category.

### Where the spending data comes from

- **Apple Pay.** A Shortcuts automation (the `Transaction` trigger, `Wallet` on newer iOS versions) invokes the `Add Expense` App Intent and passes the amount and the merchant name; the app records the time. Third-party apps have no direct access to Apple Pay history: FinanceKit is available only in the United States and the United Kingdom.
- **Manual entry.** For QR payments, transfers, cash and plastic-card payments.

### Matching a purchase to a place

The server looks for the visit during which the purchase was made. If there is no such visit, it takes the nearest route point in time within a 15-minute window. The match is not stored but computed when the day is requested, so it also works when a visit reaches the server later than the purchase.

## Telematics Component

| Link                | Implementation                                                                                                    |
| ------------------- | ----------------------------------------------------------------------------------------------------------------- |
| Moving object       | The user's smartphone                                                                                             |
| Positioning         | GNSS receiver (GPS, GLONASS) via CoreLocation                                                                      |
| Events              | Visits, significant location changes, NFC payment events through the Wallet automation                             |
| Communication link  | Cellular network or Wi-Fi over HTTPS; while offline, data is buffered in SwiftData and sent as a batch             |
| Processing          | Spending Service matches purchases to the route                                                                    |
| Output              | The daily spending map                                                                                             |

Continuous GPS tracking is not used: the route is reconstructed from visits and significant location changes in order to save battery.

## Technology Stack

| Component        | Technology                                   | Language | Storage    |
| ---------------- | -------------------------------------------- | -------- | ---------- |
| Client           | SwiftUI, iOS 17+, MapKit, CoreLocation, App Intents | Swift | SwiftData  |
| Profile Service  | Vapor, Fluent, JWT                           | Swift    | PostgreSQL |
| Budget Service   | Hummingbird, PostgresNIO, postgres-migrations | Swift   | PostgreSQL |
| Spending Service | Hummingbird, PostgresNIO                     | Swift    | PostgreSQL |
| Runtime          | Native release binaries, `scripts/stack.sh`  | —        | —          |

The framework choice for each service is justified in [`docs/requirements.md`](docs/requirements.md). In short: Profile Service works with a connected relational model and is responsible for authentication, so it uses the full-featured Vapor with its ORM and JWT module. Budget Service has a flat data model and a mostly computational workload, so it uses the minimalistic Hummingbird with the PostgresNIO driver directly. This is the same contrast as Django versus Flask in the Python ecosystem.

Spending Service uses the same stack as Budget Service: its data model is flat (two tables), coordinates are stored as ordinary columns, and matching by time is done with ordinary SQL — PostGIS and a heavyweight ORM are not needed here.

## Getting Started

Current state: Profile Service registers users, stores bcrypt password hashes in PostgreSQL, issues 15-minute JWTs with a `user` or `admin` role and guards an admin-only route; it also keeps each user's income sources and essential expenses. Budget Service serves a JWT-protected CRUD API for subscriptions, debts and savings goals, plus goal contributions recorded in a transaction. Data lives in PostgreSQL behind a repository layer, the schema is managed by migrations, monthly equivalents are computed on read, `GET /api/v1/summary` adds them up into the user's monthly commitments behind an in-process cache and, with the income it asks Profile Service for, computes the free balance, its distribution over the goals, the deficit and the payments due within 7 days, and every error of both services has the same `{"error": {"code", "message", "details"}}` body. The API contracts are [`docs/api/profile-service.openapi.yaml`](docs/api/profile-service.openapi.yaml) and [`docs/api/budget-service.openapi.yaml`](docs/api/budget-service.openapi.yaml); validation rules, the error format and a request/response example for every operation are in [`docs/api/budget-service.md`](docs/api/budget-service.md). Spending Service is designed; its implementation is planned.

Requires Swift 6.4 or newer (current releases of the dependencies, such as swift-log 1.17 and swift-crypto 5, need a compiler newer than 6.2; Package.resolved pins the versions that were tested) and PostgreSQL 16 (`initdb`, `pg_ctl`, `psql`; macOS: `brew install postgresql@16`, Ubuntu: `apt-get install postgresql`), plus `openssl` for the secrets and `curl` and `jq` for the checks. There is no Docker: the services run as ordinary processes of your user. `Package.resolved` is committed and already pins `swift-collections` 1.6.0 for Budget Service, because the Swift 6.4 toolchain from the Xcode beta cannot build 1.7.x yet; there is nothing to pin by hand.

### The whole system on one machine

```bash
./scripts/init-env.sh          # once: creates .env with generated secrets
./scripts/stack.sh up          # builds if needed, starts PostgreSQL, migrates, starts both services
./scripts/stack.sh status      # running or not, and the /health answer of each service
./scripts/seed.sh              # demo data: demo.user@netly.kz (user, 20 goals) and demo.admin@netly.kz (admin); made up
./scripts/smoke.sh             # end-to-end check of the running stack; stops PostgreSQL for a few seconds
./scripts/stack.sh down        # stop both services, then PostgreSQL; the data stays in .run/pgdata
./scripts/stack.sh reset --yes # also deletes the database cluster .run/pgdata and all data
```

`scripts/build.sh` is the packaging step. It resolves the dependencies of both services (one step, fetched once), then compiles each with `swift build -c release --product App` and copies the optimized binaries to `.run/bin/profile` and `.run/bin/budget`. It refuses to run as root, because the services must not. Rerun it after a code change; `stack.sh up` runs it only when `.run/bin` is empty.

`scripts/stack.sh up` then, in this order:

1. reads `.env` and stops with a message if it is missing or `DB_PASSWORD` or `JWT_SECRET` is empty;
2. creates the PostgreSQL cluster in `.run/pgdata` on the first run (`initdb`, `scram-sha-256`, listens on `127.0.0.1` and `DB_PORT` only, the role `DB_USER` with `DB_PASSWORD` passed through a mode-600 password file that is deleted at once, the databases `netly_profile` and `netly_budget`), starts it and waits for `pg_isready`;
3. applies the migrations of both services to the database (`profile migrate --yes`, `budget migrate`), so a clean database ends with the schema in place;
4. starts Profile Service (`serve --env production`) and waits for `/health` to answer `200`, then does the same for Budget Service (the analogue of `depends_on: service_healthy`).

| Component | Address | Files |
| --------- | ------- | ----- |
| PostgreSQL | `127.0.0.1:5440` (`DB_PORT`) | `.run/pgdata`, `.run/logs/postgres.log` |
| Profile Service | port `8081` (`PROFILE_PORT`) | `.run/logs/profile.log`, `.run/pids/profile.pid` |
| Budget Service | port `8082` (`BUDGET_PORT`) | `.run/logs/budget.log`, `.run/pids/budget.pid` |

`up` twice is harmless: what is running is left alone. `.run/` is git-ignored and survives `down`, as the named volume did before. The services find the database and each other through the addresses in `.env` (`DB_HOST`, `DB_PORT`, `PROFILE_SERVICE_URL`), never through anything written in the code. "By service name" is therefore replaced by configured host names: with one host, they are all `localhost`.

Both services and PostgreSQL listen on loopback (`127.0.0.1`) only: the services bind to `HOST`, which is `127.0.0.1` by default. The system has no TLS and `/metrics` needs no token, so bind to another address only behind a TLS reverse proxy that keeps `/metrics` internal.

Once Spending Service is implemented, a third process and a `netly_spending` database in the same PostgreSQL cluster will be added.

### Configuration and secrets

Nothing environment-specific is compiled into the binaries: every setting comes from environment variables, and `stack.sh` takes them from `.env`. [`.env.example`](.env.example) lists them all. `scripts/init-env.sh` copies it, generates `DB_PASSWORD` and `JWT_SECRET` with `openssl rand -hex 32`, sets mode 600, and refuses to overwrite an existing `.env`.

| Variable | Default | Purpose |
| -------- | ------- | ------- |
| `DB_PASSWORD` | none, required | PostgreSQL password |
| `JWT_SECRET` | none, required, at least 32 bytes | HS256 key shared by both services |
| `DB_USER` | `netly` | PostgreSQL user |
| `HOST` | `127.0.0.1` | address both services bind to (loopback only; see above) |
| `DB_HOST`, `DB_PORT` | `localhost`, `5440` | where the services find PostgreSQL, and the port the cluster listens on |
| `PROFILE_PORT`, `BUDGET_PORT` | `8081`, `8082` | HTTP ports of the services |
| `PROFILE_SERVICE_URL` | `http://localhost:8081` | where Budget Service finds Profile Service; `stack.sh` derives it from `PROFILE_PORT` when unset |
| `LOG_LEVEL` | `info` | `trace` to `critical`; anything else stops start-up |
| `SUMMARY_CACHE_TTL_SECONDS` | `60` | summary cache lifetime, `0` turns it off |

The database name is not in `.env`: `stack.sh` gives each service its own (`netly_profile`, `netly_budget`). Without `.env`, `stack.sh` stops before doing anything and says to run `scripts/init-env.sh`. `.env` is git-ignored, and no tracked file holds a secret value.

PostgreSQL stores the password in the cluster when `stack.sh` first creates it. If `.run/pgdata` exists from an earlier `.env`, either put the old value into `DB_PASSWORD` or run `scripts/stack.sh reset --yes`, which deletes the data.

### A single service

```bash
cd services/profile-service
swift run
```

Budget Service needs PostgreSQL, configured only through the `DB_*` environment variables:

```bash
./scripts/init-env.sh                 # once
./scripts/stack.sh db-start           # only PostgreSQL, with both databases
cd services/budget-service
set -a && . ../../.env && set +a
export DB_NAME=netly_budget
swift run App migrate                 # creates or updates the schema
swift run App                         # serves on :8082; logs the database it connected to
```

### Tests

See [Testing](#testing) below.

### API contract

Check the OpenAPI contract with [Redocly CLI](https://redocly.com/docs/cli/):

```bash
npx @redocly/cli lint docs/api/budget-service.openapi.yaml docs/api/profile-service.openapi.yaml
```

The contract is valid. The remaining warnings, the same five in each file, are expected: no license, a `localhost` server URL, and no `4xx` response on the public `/`, `/health` and `/metrics`.

### Database

Budget Service keeps its data in the `netly_budget` PostgreSQL database: `subscriptions`, `debts`, `goals` and `goal_contributions`, with `goals` 1:N `goal_contributions` through a foreign key. Every table carries the owner's `user_id`, a logical reference to `users` in Profile Service's own `netly_profile` database: it comes from the signed JWT, and there is no foreign key across databases.

![ER diagram](docs/er-diagram.png)

- [`docs/database.md`](docs/database.md): the ER diagram, every table and constraint, the index rationale, the migrations and the transactional scenario.
- [`docs/verification.md`](docs/verification.md): real requests and responses against PostgreSQL, the migration rollback, the rolled-back transaction in the PostgreSQL log, and identical data after the services are restarted.

The schema is created only by migrations:

```bash
DB_NAME=netly_budget .run/bin/budget migrate     # apply pending migrations (stack.sh up does it at every start)
DB_NAME=netly_budget .run/bin/budget rollback    # revert the newest migration; run with .env loaded, from the repository root
```

The server refuses to start while the schema is behind the code.

### Summary cache

`GET /api/v1/summary` returns what the user has to pay every month: subscriptions, debts and the contributions that active goals require. It also sets them against the income from Profile Service (see [the contract](docs/api/budget-service.md#summary--apiv1summary)). The commitments are cached in Budget Service's memory per user for `SUMMARY_CACHE_TTL_SECONDS` (default 60, at most 86400; `0` turns the cache off).

**Why caching fits Netly.** The summary is the figure the iOS home screen asks for on every launch and refresh, while it changes only when the user edits a subscription, a debt or a goal, so reads far outnumber writes. One summary costs three database reads and a calculation, and a per-user entry in the service's own memory removes most of that load without adding a component such as Redis. Because every write that affects the summary drops the user's entry at once, the user never sees stale numbers after an edit; the TTL only bounds how long an entry lives.

- **Explicit invalidation.** Creating, updating or deleting a subscription, a debt or a goal, and adding a goal contribution, drop the caller's entry; other users' entries stay.
- **Failures are not cached.** A cache miss waits at most 5 seconds for the three reads; if they have not finished by then (for example PostgreSQL is down or stalled) the answer is `503 service_unavailable`, and a read that fails sooner answers `500 internal_error`, both in the usual error body. The abandoned reads are not guaranteed to stop. Nothing is stored, the next request tries again, and a still-valid entry is served meanwhile.
- **Observable.** The `X-Cache: HIT` or `MISS` response header and the log lines `summary cache miss`, `hit`, `store`, `expired`, `invalidated` (with the `reason`) and `summary computation failed`, each with the `userId`.
- **Limits.** Concurrent misses of one user are not coalesced: N simultaneous requests compute and store N times (N x 3 reads). The cache is per process. With several Budget Service instances each would have its own, so a shared store would be needed to keep them consistent.

Measured on 2026-11-18 against the Docker Compose stack of that time: a miss took 4.3 ms and the next two requests 1.5 and 1.6 ms; after a `PATCH`, a `DELETE` and a contribution the next read was a miss with the new figures; with PostgreSQL stopped, a cached summary was still served and a miss answered `503` after 5.0 s without hanging the service, and the same with PostgreSQL paused (`docker pause`) on an open connection (5.0 s). The protocol with the real requests, timings and log fragments is [`docs/async-scenario.md`](docs/async-scenario.md); the contract is in [`docs/api/budget-service.md`](docs/api/budget-service.md#summary--apiv1summary).

### Authentication and roles

Profile Service owns accounts. A password is stored only as a bcrypt hash (cost 12); login returns an HS256 JWT with `sub` (user id), `role` and a 15-minute `exp`, which Budget Service verifies with the shared `JWT_SECRET`.

| Operation                                   | Guest | `user` | `admin` |
| ------------------------------------------- | ----- | ------ | ------- |
| `POST /auth/register`, `POST /auth/login`   | yes   | yes    | yes     |
| `GET /users/me`                             | 401   | yes    | yes     |
| CRUD on one's own budget records            | 401   | yes    | yes     |
| Another user's budget record                | 401   | 404    | 404     |
| `GET /admin/users`                          | 401   | 403    | yes     |

Every account registers as `user`; a `role` in the request body is ignored. Grant `admin` with `DB_NAME=netly_profile .run/bin/profile make-admin <email>` (from the repository root, with `.env` loaded). Details: [`services/profile-service/README.md`](services/profile-service/README.md). The three access scenarios (no token, `user`, `admin`) are checked against the running services in [`docs/auth-check.md`](docs/auth-check.md).

#### Why JWT and not a server-side session

- **No shared session store.** Budget Service checks the signature and expiry itself, with the shared `JWT_SECRET`. A session would need a store that both services query on every request (Redis or a table in Profile Service's database), which adds a component and a network hop, and breaks the rule that each service reads only its own database.
- **No cookies, no CSRF.** The client is an iOS app that sends `Authorization: Bearer`; there is no browser cookie for a cross-site request to ride on.
- **The role travels with the token.** `RoleGuard` decides `403` from the `role` claim without a database query.
- **The cost is revocation.** A JWT cannot be withdrawn before `exp`, while a session can be deleted at once. The token therefore lives 15 minutes; refresh tokens with revocation are planned.

#### Error format

Every error of both services, from validation to an unexpected exception, has one body and the matching HTTP status:

```json
{ "error": { "code": "forbidden", "message": "Requires the admin role", "details": [] } }
```

`code` is machine-readable, `message` is for people, and `details` lists every invalid field of a `validation_failed` error (empty otherwise). The full list of codes is in [`docs/api/budget-service.md`](docs/api/budget-service.md#error-format).

### Calling the API

```bash
curl -X POST http://localhost:8081/api/v1/auth/register -H "Content-Type: application/json" \
  -d '{"email": "alibek@netly.kz", "password": "correct horse"}'
TOKEN=$(curl -s -X POST http://localhost:8081/api/v1/auth/login -H "Content-Type: application/json" \
  -d '{"email": "alibek@netly.kz", "password": "correct horse"}' | jq -r .accessToken)

curl -X POST http://localhost:8082/api/v1/subscriptions \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"name": "Netflix", "price": 119.88, "billingCycle": "yearly", "nextChargeDate": "2026-12-15"}'
curl "http://localhost:8082/api/v1/goals?status=active" -H "Authorization: Bearer $TOKEN"
```

[`scripts/demo-auth.sh`](scripts/demo-auth.sh) runs the whole flow and shows `201`, `200`, `401`, `403`, `404` and `422`. For Budget Service alone, `scripts/dev-token.sh` mints a token without Profile Service.

### Health check

```bash
curl -i http://localhost:8081/          # {"health":"/health","service":"netly-profile"}, never touches the database
curl -i http://localhost:8081/health
curl -i http://localhost:8082/health
```

`/health` runs `SELECT 1` against the service's database with a 2 second limit:

| Database | Status | Body (Budget Service) |
| -------- | ------ | --------------------- |
| answers | `200` | `{"checks":{"database":"up"},"service":"netly-budget","status":"ok"}` |
| down, failing or slower than 2 s | `503` | `{"checks":{"database":"down"},"service":"netly-budget","status":"degraded"}` |

The reason goes to the log as a warning, never into the response. `scripts/stack.sh status` calls both endpoints and exits non-zero if anything is down or degraded; nothing restarts a service for a failing `/health`. To see it:

```bash
./scripts/stack.sh db-stop
curl -i http://localhost:8082/health     # 503 degraded
./scripts/stack.sh status                # PostgreSQL NOT running, both services degraded, exit code 1
./scripts/stack.sh db-start                # waits until both services answer 200 again and says after how long
curl -i http://localhost:8082/health     # 200 ok again
```

Profile Service is back at once. Budget Service needs a few seconds, longer the longer the database was down (8-9 s after a one-minute outage, measured on 2026-12-08): PostgresNIO's connection pool waits between reconnection attempts, and `PostgresClient` has no setting for that pause. Until it reconnects, `/health` answers `503` and a summary cache miss can answer `503` after its 5 s limit, which is why `db-start` waits for the services.

### Observability

**Logs.** Each service writes one JSON object per line to stdout, which `stack.sh` appends to `.run/logs/<service>.log`: `time`, `level`, `service`, `message`, `requestId` for lines of a request, then the other fields as strings. Every request ends with a `request completed` line:

```json
{"time":"2026-12-02T07:59:48.544Z","level":"info","service":"netly-budget","message":"summary cache miss","requestId":"demo-1","userId":"9895f2a1-f231-48eb-9028-7625ac79bdfb"}
{"time":"2026-12-02T07:59:48.547Z","level":"info","service":"netly-budget","message":"request completed","requestId":"demo-1","durationMs":"6.608","method":"GET","path":"/api/v1/summary","status":"200"}
```

`LOG_LEVEL` sets the threshold. `path` is the route template, so record ids do not appear in it; status 500 and above is logged as `error`. While the database is down, Vapor's connection pool also logs its own connection errors.

**Request id.** A client's `X-Request-ID` (1 to 64 printable ASCII characters) is kept, otherwise one is generated. It comes back in the `X-Request-ID` response header and is the `requestId` of every log line of that request, including the summary cache's lines in Budget Service. Budget Service sends it on to Profile Service when it asks for the baseline, so one id finds the request in both logs.

**Metrics.** `GET /metrics` on each service, in the Prometheus text format, without a token:

| Metric | Type | Labels |
| ------ | ---- | ------ |
| `http_requests_total` | counter | `method`, `route`, `status` |
| `http_request_duration_seconds` | histogram | `method`, `route` |
| `process_start_time_seconds` | gauge | none |
| `summary_cache_events_total` (Budget) | counter | `event`: `hit`, `miss`, `store`, `expired`, `invalidated` |

Route labels are templates (`/api/v1/goals/{id}` in Budget, `:id` style in Profile). The values live in the process and restart from zero with it. No Prometheus server is part of the stack.

```bash
# the logs of scripts/stack.sh up are in .run/logs/; -R with fromjson? skips any line that is not JSON
jq -R 'fromjson? | select(.requestId == "demo-1")' .run/logs/budget.log
jq -R 'fromjson? | select(.level == "error" or .level == "warning")' .run/logs/budget.log .run/logs/profile.log
curl -s localhost:8082/metrics | grep -E '^(http_requests_total|summary_cache_events_total)'
```

## Testing

One command runs both services' tests against PostgreSQL:

```bash
./scripts/test.sh            # both services
./scripts/test.sh profile    # one service: profile or budget
```

It needs the `.env` made by `scripts/init-env.sh` and the PostgreSQL binaries. The script starts the project's PostgreSQL (`stack.sh db-start`) if it is not running, recreates the empty `netly_profile_test` and `netly_budget_test` databases, so every run starts from the same state and applies all migrations, and runs `swift test` in each service with coverage on (see [Coverage](#coverage)). A failing test makes the script, and so the CI step, exit non-zero. The tests are also what CI runs on every push.

Without the database variables, `swift test` inside a service directory runs every test that needs no database; the database suites are skipped.

### What the tests cover

| Service | Tests |
| ------- | ----- |
| Profile Service | 59 |
| Budget Service | 113 |

The counts include the tests added for the health check, the JSON logs, the request id, the metrics and the configuration (`HOST`, `JWT_SECRET`, `LOG_LEVEL`); the CI log of every run shows them. The three kinds below are as they were counted in PR5.

- Unit, no network or database: Profile 14, Budget 24
- API through the framework's test client: Profile 11, Budget 52
- API and repositories against PostgreSQL: Profile 6, Budget 10

Unit tests cover the business rules: email normalization and format, the 15-minute token, the rate limiter window, money and text validation, the savings-goal rules (saved amount within the target, a past target date checked only when it changes, priority 1 to 10), the monthly equivalents and partial updates. API tests pair a success with a failure for every operation: registration, login, roles, CRUD of each budget resource, goal contributions, a missing, forged or expired token on every protected route, and the error format. The summary cache is tested with a counting repository (a hit within the TTL reads nothing), an injected clock (expiry), every kind of write (invalidation), two users (isolation) and a repository that fails, hangs or ignores cancellation (failures are not cached, `503` after the limit instead of a hang).

### Isolation

- Database suites run only when `DB_NAME` ends in `_test`, so a run pointed at `netly_profile` or `netly_budget` skips them instead of wiping working data.
- Every database test starts from empty tables: Profile Service truncates `users`, Budget Service truncates its four tables after applying migrations.
- Each test creates its own application and in-memory state, and budget tests sign tokens for fresh random users, so no test depends on another's data or order. Database suites are `.serialized` because they share the tables; the rest run in parallel.

### Coverage

`scripts/test.sh` measures it on every run, CI included: `swift test --enable-code-coverage`, then the coverage of each service's own `Sources/` (not tests, not dependencies) from the JSON that `swift test --show-codecov-path` names, one line per file and the totals, in `coverage/<service>-service.txt` (git-ignored). Measured on 2026-12-08 at the 172 tests (59 + 113), database suites included:

| Service | Lines | Functions | Regions |
| ------- | ----- | --------- | ------- |
| Profile Service | 92.1% (738 of 801) | 88.1% | 84.6% |
| Budget Service | 93.2% (1714 of 1840) | 90.7% | 87.2% |

In PR5 (2026-11-10 and 2026-11-18, 31 and 86 tests) it was 87.9% and 92.7% of lines.

Where coverage is low, and why:

- **Entry points: 0%.** `Entrypoint.swift` (Profile) and `App.swift` (Budget) parse the command line and start the server; tests build the application directly. They are exercised every time `scripts/stack.sh up` starts the services.
- **`MakeAdminCommand.swift`: 0%.** The console command that grants `admin` is checked by hand (`docs/auth-check.md`); the role check it enables is tested through `adminListsUsersAfterPromotion`.
- **`CreateUsers.swift`: 85%.** The migration is applied to the freshly created test database, but its `revert` is never called; Budget Service, by contrast, tests its migration rollback (`rollbackRevertsOnlyTheNewestMigration`).
- **`GoalContributionRepository.swift`: 79%.** The database test covers the two-step transaction and its rollback, but not listing contributions from PostgreSQL; that endpoint is tested only against the in-memory repository. A database test for `GET /goals/{id}/contributions` is the next one to add.
- **Error middleware: 87-89%.** The remaining lines map framework errors the API never produces in tests (for example an unexpected `AbortError` status).

The business rules themselves (`Validator`, `MonthlyEquivalent`, the resource rules, `AuthController`, `User`) are at 98-100%.

### Security

The API was checked against the OWASP API Security Top 10: parameterized queries, response fields, rate limiting, 401/403 on every protected route, object-level access and more. The checklist with evidence and the before/after record of the fix (rate limiting on `/auth/login` and `/auth/register`, `429` with `Retry-After`) is [`docs/security-checklist.md`](docs/security-checklist.md).

## Continuous integration

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every push and pull request, in one job (`check`, `ubuntu-24.04`) whose steps run in this order; a failing step stops the job:

| Step | What it does |
| ---- | ------------ |
| Install dependencies | `swift package resolve` for both services |
| Lint | `swift format lint --strict` over the sources and tests |
| Test | `./scripts/test.sh`: both services against PostgreSQL on the runner, a failing test fails the job before the build |
| Build | `./scripts/build.sh`: the release binaries of both services |
| Deploy check | `./scripts/stack.sh up` then `./scripts/smoke.sh`; the logs are printed on failure and `stack.sh down` always runs |

Before them, the job checks out the code, installs the Swift 6.4.3 toolchain from swift.org and makes sure the PostgreSQL binaries are there; it creates its own `.env` with `scripts/init-env.sh`, so the repository needs no GitHub secrets.

The lint settings are in [`.swift-format`](.swift-format): the swift-format defaults with 4 spaces and 160 columns. Two default rules are off (JSON cannot hold the reason, so it is here): `DontRepeatTypeInStaticProperties` would rename `APIError.internalError`, and `OnlyOneTrailingClosureArgument` rejects the way VaporTesting requests are written. To run the same lint locally:

```bash
swift format lint --strict --recursive \
  services/profile-service/Sources services/profile-service/Tests services/budget-service/Sources services/budget-service/Tests
```

Replace `lint --strict` with `--in-place` to apply the formatting.

## Repository Layout

```
netly/
├── .github/workflows/ci.yml     install, lint, test, build, deploy check
├── docs/
│   ├── api/
│   │   ├── profile-service.openapi.yaml  Profile Service contract (OpenAPI 3.1)
│   │   ├── budget-service.openapi.yaml   Budget Service contract (OpenAPI 3.1)
│   │   └── budget-service.md             validation, error format, examples
│   ├── async-scenario.md        summary cache: miss, hit, invalidation and database-down check
│   ├── deploy-check.md          the system checked from a clean start
│   ├── auth-check.md            access by role, checked against the running services
│   ├── security-checklist.md    OWASP API checks, the rate-limit fix before and after
│   ├── requirements.md          business problem, user stories, decomposition
│   ├── database.md              Budget Service schema, constraints, indexes, migrations
│   ├── er-diagram.svg / .png     ER diagram drawn from the mermaid block in database.md (column, type, key)
│   ├── verification.md          API checked against PostgreSQL and across restarts
│   ├── budget-layers.svg / .png  Budget Service layers
│   ├── architecture.drawio      diagram source
│   └── architecture.png
├── scripts/
│   ├── init-env.sh              creates .env with generated secrets
│   ├── build.sh                 resolves dependencies, builds both release binaries into .run/bin
│   ├── stack.sh                 up/down/status/db-start/db-stop/reset: PostgreSQL, migrations, both services
│   ├── test.sh                  runs every test against the _test databases
│   ├── smoke.sh                 end-to-end check of the running stack
│   ├── seed.sh                  demo accounts and records for the defence
│   ├── dev-token.sh             issues a development JWT for Budget Service alone
│   └── demo-auth.sh             register, log in and call both services
├── services/
│   ├── profile-service/
│   ├── budget-service/
│   └── spending-service/        (planned)
├── .env.example                 every environment variable; the secrets are empty
├── .swift-format                lint settings
└── README.md
```
