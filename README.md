# Netly

[![CI](https://github.com/albtugel/Netly/actions/workflows/ci.yml/badge.svg)](https://github.com/albtugel/Netly/actions/workflows/ci.yml)

## Domain

Personal finance: income, mandatory expenses, subscriptions, debts and savings goals. Netly converts income of different periodicity into a monthly equivalent, computes the free balance and distributes it across goals by priority.

This repository is the backend, two microservices written in Swift and a small gateway in front of the replicas of one of them, and a small [iOS client](#ios-client) that logs in and shows the budget summary. Everything else in the API is called with `curl` or any HTTP client. What is not built yet is listed under [Planned](#planned).

The business problem, user stories with acceptance criteria and the decomposition into microservices: [`docs/requirements.md`](docs/requirements.md).

## Architecture

![Netly architecture](docs/architecture.png)

The client logs in to Profile Service and gets a JWT. With it, it calls Profile Service and, through the gateway, Budget Service, which verifies the signature with the shared `JWT_SECRET` (HS256, at least 32 bytes; both services refuse to start otherwise). The token carries the user id in `sub`, the role and a 15-minute expiry.

The services make one synchronous call, in one direction only: to answer `GET /api/v1/summary`, Budget Service asks Profile Service for the monthly income and mandatory expenses (`GET /api/v1/users/me/baseline`) with the user's own token. If Profile Service does not answer within 2 seconds, the summary is still returned, with `budgetStatus: "unknown"`. There are no reverse calls and no cycles.

| Process | Responsibility | Port |
| ------- | -------------- | ---- |
| `profile-service` | Accounts, roles, income sources, mandatory expenses | 8081 |
| `gateway` | Balances requests over the Budget Service replicas | 8082 |
| `budget-service` | Subscriptions, debts, goals, free balance; 1 to 5 replicas | from 8182, internal |

## What it does

- **Accounts and roles.** Registration, login, bcrypt password hashes, 15-minute JWTs with the role `user` or `admin`, an admin-only route.
- **Income and essential expenses.** Hourly, daily, weekly, monthly and fixed income, converted to a monthly amount; expenses by category.
- **Commitments and goals.** Subscriptions, debts and savings goals with their monthly equivalents; a goal contribution is recorded in one transaction with the goal's new total.
- **Budget summary.** Free balance, its distribution over the goals by priority, the deficit and the payments due within 7 days.
- **One error format** in both services: `{"error": {"code", "message", "details"}}`.

The API contracts are OpenAPI 3.1: [Profile Service](docs/api/profile-service.openapi.yaml) and [Budget Service](docs/api/budget-service.openapi.yaml). Validation rules and a request with its response for every Budget Service operation are in [`docs/api/budget-service.md`](docs/api/budget-service.md).

## Technology Stack

| Component        | Technology                                   | Language | Storage    |
| ---------------- | -------------------------------------------- | -------- | ---------- |
| Profile Service  | Vapor, Fluent, JWT                           | Swift    | PostgreSQL |
| Budget Service   | Hummingbird, PostgresNIO, postgres-migrations | Swift   | PostgreSQL |
| Gateway          | Hummingbird, AsyncHTTPClient                 | Swift    | —          |
| iOS client       | SwiftUI, URLSession                          | Swift    | —          |
| Runtime          | Native release binaries, `scripts/stack.sh`  | —        | —          |

The framework choice for each service is justified in [`docs/requirements.md`](docs/requirements.md). In short: Profile Service works with a connected relational model and is responsible for authentication, so it uses the full-featured Vapor with its ORM and JWT module. Budget Service has a flat data model and a mostly computational workload, so it uses the minimalistic Hummingbird with the PostgresNIO driver directly. This is the same contrast as Django versus Flask in the Python ecosystem.

## Getting Started

### Requirements

- macOS or Linux; scaling and rolling updates work on both, restarting a crashed process needs macOS (`launchd`).
- Swift 6.4 or newer: current releases of the dependencies, such as swift-log 1.17 and swift-crypto 5, need it.
- PostgreSQL 16 (`initdb`, `pg_ctl`, `psql`): `brew install postgresql@16` on macOS, `apt-get install postgresql` on Ubuntu.
- `openssl` for the secrets, `curl` and `jq` for the checks.

There is no Docker: the services run as ordinary processes of your user. `Package.resolved` is committed in every package, so the build uses the tested versions of the dependencies.

### The whole system on one machine

```bash
./scripts/init-env.sh          # once: creates .env with generated secrets
./scripts/stack.sh up          # builds if needed, starts PostgreSQL, migrates, starts the services and the gateway
./scripts/stack.sh status      # every process with its version and /health answer
./scripts/seed.sh              # demo data: demo.user@netly.kz (user, 20 goals) and demo.admin@netly.kz (admin); made up
./scripts/smoke.sh             # end-to-end check of the running stack; stops PostgreSQL for a few seconds
```

To stop it:

```bash
./scripts/stack.sh down        # stops everything, then PostgreSQL; the data stays in .run/pgdata
```

`./scripts/stack.sh reset --yes` does the same and also deletes the database cluster `.run/pgdata` with all data.

### See it work

With the system up and the demo data loaded, every line below is one command from the repository root:

| What to see | Command | Expected |
| ----------- | ------- | -------- |
| One login, both services, access rules | `./scripts/demo-auth.sh` | `201`, `200`, then `401`, `403`, `404` and `422` |
| The whole scenario, checked automatically | `./scripts/smoke.sh` | exit code 0 |
| Several replicas of one service | `./scripts/stack.sh scale budget 3` | three replicas in `stack.sh status`, Profile Service keeps its pid |
| A crash and a rolling update under load | `./scripts/rollout-check.sh` | no failed requests |
| Tests | `./scripts/test.sh` | all tests pass; `./scripts/test.sh gateway` is the quick one |
| CI | [GitHub Actions](https://github.com/albtugel/Netly/actions/workflows/ci.yml) | the last run on `main` is green |

### How it is built and started

`scripts/build.sh [SERVICE...]` is the packaging step. It resolves the dependencies, compiles each package with `swift build -c release --product App` and stores the optimized binaries as a release, `.run/releases/<version>/<service>`. The version is the short commit hash, plus `-dirty-<time>` when there are uncommitted changes, so a release is never overwritten by different code. `.run/bin/<service>` is a link to the current release. The last three releases are kept, and any that is running. The script refuses to run as root, because the services must not. `stack.sh up` runs it only when a binary is missing, so rerun it after a code change or use `stack.sh rollout`.

`scripts/stack.sh up` then, in this order:

1. reads `.env` and stops with a message if it is missing or `DB_PASSWORD` or `JWT_SECRET` is empty;
2. creates the PostgreSQL cluster in `.run/pgdata` on the first run (`initdb`, `scram-sha-256`, listens on `127.0.0.1` and `DB_PORT` only, the role `DB_USER` with `DB_PASSWORD` passed through a mode-600 password file that is deleted at once, the databases `netly_profile` and `netly_budget`), starts it and waits for `pg_isready`;
3. applies the migrations of both services (`profile migrate --yes`, `budget migrate`), so a clean database ends with the schema in place;
4. starts Profile Service, one replica of Budget Service and the gateway, waiting for each to be healthy before the next.

| Component | Address | Log |
| --------- | ------- | --- |
| PostgreSQL | `127.0.0.1:5440` (`DB_PORT`) | `.run/logs/postgres.log` |
| Profile Service | port `8081` (`PROFILE_PORT`) | `.run/logs/profile.log` |
| Gateway | port `8082` (`BUDGET_PORT`) | `.run/logs/gateway.log` |
| Budget Service replicas | ports from `8182` (`BUDGET_PORT` + 100) | `.run/logs/budget.log`, shared |

`up` twice is harmless: what is running is left alone. `.run/` is git-ignored and survives `down`, as the named volume did before. The services find the database and each other through the addresses in `.env` (`DB_HOST`, `DB_PORT`, `PROFILE_SERVICE_URL`), never through anything written in the code. "By service name" is therefore replaced by configured host names: with one host, they are all `localhost`.

The services, the gateway and PostgreSQL listen on loopback (`127.0.0.1`) only: they bind to `HOST`, which is `127.0.0.1` by default. The system has no TLS, and `/metrics` and `/gateway/status` need no token, so bind to another address only behind a TLS reverse proxy that keeps those two internal.

### Scaling, updating and self-healing

On macOS every process is a job of `launchd`, the system's own process supervisor, and the gateway sends requests to the replicas of Budget Service in turn. Together they do on one machine what the project needs from Kubernetes:

| Kubernetes | Here | How to see it |
| ---------- | ---- | ------------- |
| `replicas`, `kubectl scale` | `./scripts/stack.sh scale budget 3` | `stack.sh status` lists three replicas |
| Service | the gateway, round robin | the `X-Served-By` response header changes from request to request |
| readiness probe | the gateway asks every replica for `/health` twice a second | `curl localhost:8082/gateway/status` |
| restart of a failed pod | `launchd` with `KeepAlive` | `kill -9 <pid>`, then `stack.sh status` shows a new pid |
| rolling update | `./scripts/stack.sh rollout budget` | `version` in `curl localhost:8082/` changes, no request fails |
| `rollout undo` | `./scripts/stack.sh rollback budget` | `version` is the previous one again |
| Secret, ConfigMap | `.env`, read at every start; no secret is copied into a job file | |

`rollout` builds the service, applies its migrations and replaces the replicas one at a time: start the new one, wait until the gateway sees it as ready, take the old one out of the gateway's list, wait for its last requests, stop it. If the new release does not become healthy, it is stopped and the old replicas keep running. Profile Service is not touched. With a second argument, `rollout budget <version>` uses a release that is already built, so nobody waits for the compiler.

`./scripts/rollout-check.sh` proves it under load: three replicas, continuous `GET`, `POST` and `DELETE` requests, one replica killed with `kill -9`, then a rolling update. It fails if any request failed; only a write that was in flight on the killed replica is counted separately, because the gateway must not repeat it.

Limits, compared with Kubernetes:

- Everything runs on one machine; if it fails, the system is down.
- `launchd` restarts a process that has exited, not one that hangs. The gateway stops sending requests to a hanging replica.
- Profile Service and the gateway have one process each, so their `rollout` is a short restart. Budget Service keeps answering while Profile Service restarts (`budgetStatus: "unknown"`).
- `rollback` does not revert migrations, so a migration must stay compatible with the previous release.
- Linux has no `launchd`: there the processes run under `nohup` and a crashed one stays down.

The jobs live in the user's session and their files in `.run/launchd`, so nothing starts at login and `stack.sh down` leaves nothing behind.

### Configuration and secrets

Nothing environment-specific is compiled into the binaries: every setting comes from environment variables, and `stack.sh` takes them from `.env`. [`.env.example`](.env.example) lists them all. `scripts/init-env.sh` copies it, generates `DB_PASSWORD` and `JWT_SECRET` with `openssl rand -hex 32`, sets mode 600, and refuses to overwrite an existing `.env`.

| Variable | Default | Purpose |
| -------- | ------- | ------- |
| `DB_PASSWORD` | none, required | PostgreSQL password |
| `JWT_SECRET` | none, required, at least 32 bytes | HS256 key shared by both services |
| `DB_USER` | `netly` | PostgreSQL user |
| `HOST` | `127.0.0.1` | address the services and the gateway bind to (loopback only; see above) |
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

### API contract

Check the OpenAPI contract with [Redocly CLI](https://redocly.com/docs/cli/):

```bash
npx @redocly/cli lint docs/api/budget-service.openapi.yaml docs/api/profile-service.openapi.yaml
```

The contract is valid. The remaining warnings, the same five in each file, are expected: no license, a `localhost` server URL, and no `4xx` response on the public `/`, `/health` and `/metrics`.

### Database

Each service has its own PostgreSQL database. Profile Service keeps `users`, `income_sources` and `essential_expenses` in `netly_profile`. Budget Service keeps its data in `netly_budget`: `subscriptions`, `debts`, `goals` and `goal_contributions`, with `goals` 1:N `goal_contributions` through a foreign key. Every table carries the owner's `user_id`, a logical reference to `users` in Profile Service's own `netly_profile` database: it comes from the signed JWT, and there is no foreign key across databases.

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

**Why caching fits Netly.** The summary is the figure a client asks for on every launch and refresh, while it changes only when the user edits a subscription, a debt or a goal, so reads far outnumber writes. One summary costs three database reads and a calculation, and a per-user entry in the service's own memory removes most of that load without adding a component such as Redis. Because every write that affects the summary drops the user's entry at once, the user never sees stale numbers after an edit; the TTL only bounds how long an entry lives.

- **Explicit invalidation.** Creating, updating or deleting a subscription, a debt or a goal, and adding a goal contribution, drop the caller's entry; other users' entries stay.
- **Failures are not cached.** A cache miss waits at most 5 seconds for the three reads; if they have not finished by then (for example PostgreSQL is down or stalled) the answer is `503 service_unavailable`, and a read that fails sooner answers `500 internal_error`, both in the usual error body. The abandoned reads are not guaranteed to stop. Nothing is stored, the next request tries again, and a still-valid entry is served meanwhile.
- **Observable.** The `X-Cache: HIT` or `MISS` response header and the log lines `summary cache miss`, `hit`, `store`, `expired`, `invalidated` (with the `reason`) and `summary computation failed`, each with the `userId`.
- **Limits.** Concurrent misses of one user are not coalesced: N simultaneous requests compute and store N times (N x 3 reads). The cache is per process. A write on one replica makes PostgreSQL notify the others (`LISTEN`/`NOTIFY`, migration 003), and each drops that user's entry; a read on another replica in the milliseconds before the notification arrives can still see the old summary. A replica that loses its database connection clears the whole cache when it reconnects.

Measured on 2026-11-18 against the Docker Compose stack of that time: a miss took 4.3 ms and the next two requests 1.5 and 1.6 ms; after a `PATCH`, a `DELETE` and a contribution the next read was a miss with the new figures; with PostgreSQL stopped, a cached summary was still served and a miss answered `503` after 5.0 s without hanging the service, and the same with PostgreSQL paused (`docker pause`) on an open connection (5.0 s). The protocol with the real requests, timings and log fragments is [`docs/async-scenario.md`](docs/async-scenario.md); the contract is in [`docs/api/budget-service.md`](docs/api/budget-service.md#summary--apiv1summary).

### Authentication and roles

Profile Service owns accounts. A password is stored only as a bcrypt hash (cost 12); login returns an HS256 JWT with `sub` (user id), `role` and a 15-minute `exp`, which Budget Service verifies with the shared `JWT_SECRET`.

| Operation                                   | Guest | `user` | `admin` |
| ------------------------------------------- | ----- | ------ | ------- |
| `POST /auth/register`, `POST /auth/login`   | yes   | yes    | yes     |
| `GET /users/me`                             | 401   | yes    | yes     |
| One's own income, expenses, budget records and summary | 401 | yes | yes |
| Another user's income source or budget record | 401 | 404    | 404     |
| `GET /admin/users`                          | 401   | 403    | yes     |

Every account registers as `user`; a `role` in the request body is ignored. Grant `admin` with `DB_NAME=netly_profile .run/bin/profile make-admin <email>` (from the repository root, with `.env` loaded). Details: [`services/profile-service/README.md`](services/profile-service/README.md). The three access scenarios (no token, `user`, `admin`) are checked against the running services in [`docs/auth-check.md`](docs/auth-check.md).

#### Why JWT and not a server-side session

- **No shared session store.** Budget Service checks the signature and expiry itself, with the shared `JWT_SECRET`. A session would need a store that both services query on every request (Redis or a table in Profile Service's database), which adds a component and a network hop, and breaks the rule that each service reads only its own database.
- **No cookies, no CSRF.** A client sends `Authorization: Bearer`; there is no browser cookie for a cross-site request to ride on.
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
curl -i http://localhost:8081/          # {"health":"/health","service":"netly-profile","version":"..."}, never touches the database
curl -i http://localhost:8081/health
curl -i http://localhost:8082/health
```

`/health` runs `SELECT 1` against the service's database with a 2 second limit:

| Database | Status | Body (Budget Service) |
| -------- | ------ | --------------------- |
| answers | `200` | `{"checks":{"database":"up"},"service":"netly-budget","status":"ok"}` |
| down, failing or slower than 2 s | `503` | `{"checks":{"database":"down"},"service":"netly-budget","status":"degraded"}` |

The reason goes to the log as a warning, never into the response. `scripts/stack.sh status` asks every process and exits non-zero if anything is down or degraded. The gateway stops sending requests to a replica whose `/health` fails, unless all of them fail: then it uses those that still answer, so cached summaries are served while the database is down. Nothing restarts a service for a failing `/health`. To see it:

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
| `summary_cache_events_total` (Budget) | counter | `event`: `hit`, `miss`, `store`, `expired`, `invalidated`, `cleared` |

Route labels are templates (`/api/v1/goals/{id}` in Budget, `:id` style in Profile). The values live in the process and restart from zero with it. No Prometheus server is part of the stack.

```bash
# the logs of scripts/stack.sh up are in .run/logs/; -R with fromjson? skips any line that is not JSON
jq -R 'fromjson? | select(.requestId == "demo-1")' .run/logs/budget.log
jq -R 'fromjson? | select(.level == "error" or .level == "warning")' .run/logs/budget.log .run/logs/profile.log
curl -s localhost:8082/metrics | grep -E '^(http_requests_total|summary_cache_events_total)'
```

## iOS client

`ios/` is a SwiftUI app for iOS 18 and newer: it logs in at Profile Service, then shows the free balance, the deficit, the monthly income and commitments and how far the money reaches for each goal, from `GET /api/v1/summary` through the gateway. Records are created through the API; the app does not edit them. The token is kept in memory only, so a restart of the app asks to log in again.

1. Start the system and load the demo data: `./scripts/stack.sh up`, `./scripts/seed.sh`.
2. Open `ios/Netly.xcodeproj` in Xcode, choose an iPhone simulator and run it (Cmd+R). The simulator shares the network of the Mac, so the app calls `localhost`; on a real iPhone these addresses do not work.
3. Log in as `demo.user@netly.kz` with the password from `scripts/seed.sh`.

The tests run in the simulator with Cmd+U: `NetlyTests` checks the requests, the decoding and the error messages without a server, `NetlyUITests` logs in to the running system and is skipped when it is not up. The project file is generated from `ios/project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen) and committed, so XcodeGen is needed only to change the project itself.

## Testing

One command runs the tests of both services and the gateway, against PostgreSQL where they need it:

```bash
./scripts/test.sh            # everything
./scripts/test.sh profile    # one of profile, budget, gateway
```

It needs the `.env` made by `scripts/init-env.sh` and the PostgreSQL binaries. The script starts the project's PostgreSQL (`stack.sh db-start`) if it is not running, recreates the empty `netly_profile_test` and `netly_budget_test` databases, so every run starts from the same state and applies all migrations, and runs `swift test` in each service with coverage on (see [Coverage](#coverage)). A failing test makes the script, and so the CI step, exit non-zero. The tests are also what CI runs on every push.

Without the database variables, `swift test` inside a service directory runs every test that needs no database; the database suites are skipped.

### What the tests cover

| Service | Tests |
| ------- | ----- |
| Profile Service | 69 |
| Budget Service | 133 |
| Gateway | 10 |
| iOS client | 7, in the simulator: 5 of the API calls, 2 of the interface ([iOS client](#ios-client)) |

The counts include the tests added for the health check, the JSON logs, the request id, the metrics and the configuration (`HOST`, `JWT_SECRET`, `LOG_LEVEL`); the CI log of every run shows them. The gateway is tested against small real HTTP servers: balancing, unready replicas, a refused connection, the rule that a sent `POST` is never repeated, a request target that tries to reach another host.

Unit tests cover the business rules: email normalization and format, the 15-minute token, the rate limiter window, money and text validation, the savings-goal rules (saved amount within the target, a past target date checked only when it changes, priority 1 to 10), the monthly equivalents and partial updates. API tests pair a success with a failure for every operation: registration, login, roles, CRUD of each budget resource, goal contributions, a missing, forged or expired token on every protected route, and the error format. The summary cache is tested with a counting repository (a hit within the TTL reads nothing), an injected clock (expiry), every kind of write (invalidation), two users (isolation) and a repository that fails, hangs or ignores cancellation (failures are not cached, `503` after the limit instead of a hang).

### Isolation

- Database suites run only when `DB_NAME` ends in `_test`, so a run pointed at `netly_profile` or `netly_budget` skips them instead of wiping working data.
- Every database test starts from empty tables: Profile Service truncates `users`, Budget Service truncates its four tables after applying migrations.
- Each test creates its own application and in-memory state, and budget tests sign tokens for fresh random users, so no test depends on another's data or order. Database suites are `.serialized` because they share the tables; the rest run in parallel.

### Coverage

`scripts/test.sh` measures it on every run, CI included: `swift test --enable-code-coverage`, then the coverage of each service's own `Sources/` (not tests, not dependencies) from the JSON that `swift test --show-codecov-path` names, one line per file and the totals, in `coverage/<package>.txt` (git-ignored). Measured on 2026-12-24, database suites included:

| Service | Lines | Functions | Regions |
| ------- | ----- | --------- | ------- |
| Profile Service | 94% (1106 of 1176) | 90.1% | 88.1% |
| Budget Service | 94.3% (2091 of 2218) | 90.6% | 88.6% |
| Gateway | 63.5% (226 of 356) | 51.7% | 60% |

In PR5 (2026-11-10 and 2026-11-18, 31 and 86 tests) it was 87.9% and 92.7% of lines.

Where coverage is low, and why:

- **Entry points: 0%.** `Entrypoint.swift` (Profile) and `App.swift` (Budget, gateway) read the settings and start the server; tests build the application directly. In the small gateway this and the unused log handler weigh more, hence its lower total. They are exercised every time `scripts/stack.sh up` starts the services.
- **`MakeAdminCommand.swift`: 0%.** The console command that grants `admin` is checked by hand (`docs/auth-check.md`); the role check it enables is tested through `adminListsUsersAfterPromotion`.
- **`CreateUsers.swift`: 85%.** The migration is applied to the freshly created test database, but its `revert` is never called; Budget Service, by contrast, tests its migration rollback (`rollbackRevertsOnlyTheNewestMigration`).
- **Error middleware: 87-89%.** The remaining lines map framework errors the API never produces in tests (for example an unexpected `AbortError` status).

The business rules themselves (`Validator`, `MonthlyEquivalent`, the resource rules, `AuthController`, `User`) are at 98-100%.

### Security

The API was checked against the OWASP API Security Top 10: parameterized queries, response fields, rate limiting, 401/403 on every protected route, object-level access and more. The checklist with evidence and the before/after record of the fix (rate limiting on `/auth/login` and `/auth/register`, `429` with `Retry-After`) is [`docs/security-checklist.md`](docs/security-checklist.md).

## Continuous integration

[`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every push and pull request, in one job (`check`, `ubuntu-24.04`) whose steps run in this order; a failing step stops the job:

| Step | What it does |
| ---- | ------------ |
| Install dependencies | `swift package resolve` for both services and the gateway |
| Lint | `swift format lint --strict` over the sources and tests, the iOS client included |
| Test | `./scripts/test.sh`: every package, with PostgreSQL on the runner, a failing test fails the job before the build |
| Build | `./scripts/build.sh`: the release binaries |
| Deploy check | `./scripts/stack.sh up`, `./scripts/smoke.sh`, then `./scripts/rollout-check.sh` (without the self-healing part, which needs `launchd`); the logs are printed on failure and `stack.sh down` always runs |

Before them, the job checks out the code, installs the Swift 6.4.3 toolchain from swift.org and makes sure the PostgreSQL binaries are there; it creates its own `.env` with `scripts/init-env.sh`, so the repository needs no GitHub secrets. The runner is Linux, so the iOS client is only linted there; it is built and tested on a Mac.

The lint settings are in [`.swift-format`](.swift-format): the swift-format defaults with 4 spaces and 160 columns. Two default rules are off (JSON cannot hold the reason, so it is here): `DontRepeatTypeInStaticProperties` would rename `APIError.internalError`, and `OnlyOneTrailingClosureArgument` rejects the way VaporTesting requests are written. To run the same lint locally:

```bash
swift format lint --strict --recursive \
  services/*/Sources services/*/Tests ios
```

Replace `lint --strict` with `--in-place` to apply the formatting.

## Planned

- **iOS client:** entering income, expenses, subscriptions, debts and goals in the app.
- **Spending Service:** actual spending and the daily map, which matches a purchase to a place on the user's route. There is no code for it yet.
- **Refresh tokens** with revocation.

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
│   ├── database.md              schema of both databases, constraints, indexes, migrations
│   ├── er-diagram.svg / .png     ER diagram drawn from the mermaid block in database.md (column, type, key)
│   ├── verification.md          API checked against PostgreSQL and across restarts
│   ├── budget-layers.svg / .png  Budget Service layers
│   ├── architecture.drawio      diagram source
│   └── architecture.png
├── scripts/
│   ├── init-env.sh              creates .env with generated secrets
│   ├── build.sh                 builds release binaries into .run/releases
│   ├── stack.sh                 up/down/status/scale/rollout/rollback/db-start/db-stop/reset
│   ├── test.sh                  runs every test against the _test databases
│   ├── smoke.sh                 end-to-end check of the running stack
│   ├── rollout-check.sh         scaling, self-healing and a rolling update under load
│   ├── seed.sh                  demo accounts and records
│   ├── dev-token.sh             issues a development JWT for Budget Service alone
│   └── demo-auth.sh             register, log in and call both services
├── ios/                         SwiftUI client: login and the budget summary, with its tests
├── services/
│   ├── profile-service/
│   ├── budget-service/
│   └── gateway/                 balances requests over the Budget Service replicas
├── .env.example                 every environment variable; the secrets are empty
├── .swift-format                lint settings
└── README.md
```
