# Deployment check: the system from a clean start

A protocol of the final check for work 7 (packaging, deployment, observability). The whole system was started on a clean machine state with two scripts and then exercised. Everything below is real output of one run on 2026-12-02; secrets are never shown, long outputs are trimmed (marked `...`) and the JSON log lines are shortened to the fields that matter.

CI run (green, on commit `a13d23c`, the last code change; later commits touch documentation only): <https://github.com/albtugel/Netly/actions/runs/46843364765>
Test counts of that run: Profile Service 58 tests in 9 suites, Budget Service 112 tests in 18 suites, all passed (the job took 15 min 15 s: install 40 s, tests 5 min 34 s, release build 8 min 16 s, deploy check 12 s).

## How this differs from the literal assignment

The assignment is written for Docker (a Dockerfile, `docker-compose.yml`, `docker compose up`). The instructor allowed other tools as long as the essence stays: reproducible packaging, one command that starts the application and its database, configuration and secrets outside the artifact, migrations on a clean database, a real health check, structured logs and a metric, CI, and this protocol. Docker is therefore not used (an earlier Docker version of this work exists in the git history). The equivalents:

| In the assignment | Here |
| ----------------- | ---- |
| Dockerfile | `scripts/build.sh`: resolves dependencies, builds optimized release binaries into `.run/bin` |
| `docker-compose.yml`, `docker compose up` | `scripts/stack.sh up`: PostgreSQL, migrations, both services |
| Named volume | The PostgreSQL cluster in `.run/pgdata` |
| Network, "by service name" | One host; the services find each other and the database by the host names and ports in `.env` |
| Compose `healthcheck`, `depends_on: service_healthy` | `/health` of each service, and the wait for `/health` 200 inside `stack.sh up`, Profile before Budget; `stack.sh status` |
| Building the image in CI | `scripts/build.sh` in CI |

## Environment

[`env-info.txt`](#evidence-files)

```
macOS 27.2 arm64, user cowboy (uid 501, not root)
Apple Swift version 6.4 (swiftlang-6.4.0.34.1)
PostgreSQL 16.16 (Homebrew), installed with `brew install postgresql@16`; no system service, the cluster lives in .run/pgdata
bash 3.2.57 (macOS /bin/bash), curl 8.7.1, jq 1.7.1
swift-collections 1.6.0 (budget), from the committed Package.resolved of each service
```

## Assignment points

Each row is one requirement of the assignment ("Как делать" or "Результат") with the exact command or file and the evidence. The evidence files are in `.deploy-evidence/` (git-ignored, produced by the run below; see [Evidence files](#evidence-files)).

### 1. The application package (Dockerfile -> `scripts/build.sh`)

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| Base image of a suitable version | Equivalent: there is no image. The toolchain is Swift 6.4 on the host (in CI the 6.4.3 toolchain from swift.org, installed by a step of `ci.yml`) and PostgreSQL 16. Versions are in `env-info.txt` and the lockfiles. | `env-info.txt` |
| Dependencies as a separate step | `scripts/build.sh` step 1 `swift package resolve` per service, step 2 `swift build`. The first step fetches the packages once; CI has the same "Install dependencies" step before lint and tests. | `build-output.txt` (`== resolve ...` before `== build ...`), `.github/workflows/ci.yml` |
| Not run as root | `build.sh` exits with a message if `id -u` is 0; `stack.sh` starts every process as the current user. The three processes run as `cowboy`, none as root. | `processes.txt` |
| Open port | The ports come from `.env` (`PROFILE_PORT`, `BUDGET_PORT`, `DB_PORT`) and the services read them as `PORT`; the sockets listen on loopback (`HOST`, default `127.0.0.1`). | `ports.txt`, `.env.example` |
| Production-level server, not a development server with auto-reload | The binaries are `swift build -c release` (optimized); both are the NIO production HTTP servers. Profile Service (Vapor) is started with `serve --env production`; Hummingbird has no other mode. Nothing watches files or reloads. | `processes.txt` (`profile serve --env production`), `build-output.txt` |
| Result: the build succeeds | `./scripts/build.sh` finished with exit code 0 from empty `.build` directories: Profile 143 s, Budget 102 s, 5 min 20 s in total including the dependency step. | `build-output.txt` |

### 2. The whole system with one command (compose -> `scripts/stack.sh`)

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| At least two services in one network | Three processes on one host and one loopback network: PostgreSQL (`127.0.0.1:5440`), Profile Service (`:8081`), Budget Service (`:8082`). Equivalent of a compose network: there is one host, so there is no separate virtual network. | `status.txt`, `ports.txt` |
| Persistent storage for the database data (named volume) | The cluster is `.run/pgdata`. `stack.sh down` stops everything and keeps it; `reset --yes` is the only command that deletes it. A user registered before `down` can log in after `up`, and its row is still in `users`. | `persist.txt` |
| Addressing by the service name, not `localhost` | Equivalent: by configured names, never written in code. `DB_HOST`, `DB_PORT`, `PROFILE_SERVICE_URL` and the ports are read from `.env` and passed to the processes as environment variables. With one host the name is `localhost`; a split deployment changes `.env`, not the code. The `by service name` mechanism of a container network does not exist here. | `.env.example`, `stack.sh` (`load_env`, `start_service`) |
| Result: one command starts everything | `./scripts/stack.sh up` from an empty `.run/pgdata`: builds if needed, creates and starts PostgreSQL, applies the migrations, starts Profile, waits for its `/health` 200, starts Budget and waits for its `/health` 200. Takes 5.6 s when the binaries exist. Running `up` again on a running stack starts nothing twice (`start_service` prints "already running"; read from the script, not captured as output). | `stack-up.txt`, `persist.txt` |

### 3. Configuration and secrets

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| All environment parameters from outside | Both services read only environment variables (`DB_*`, `JWT_SECRET`, `PORT`, `HOST`, `LOG_LEVEL`, `SUMMARY_CACHE_TTL_SECONDS`); `stack.sh` fills them from `.env`. Nothing environment-specific is compiled in. | `.env.example`, README "Configuration and secrets" |
| `.env.example` lists the variables without secret values | `DB_PASSWORD=` and `JWT_SECRET=` are empty; every other variable has a harmless default. `scripts/init-env.sh` generates both secrets with `openssl rand -hex 32`, mode 600, and refuses to overwrite `.env`. | `check-ignore.txt`, `init-env.txt` |
| Real `.env` is not committed (`.gitignore`) | `.gitignore:5:.env`; nothing under `.env` or `.run` is tracked. | `check-ignore.txt` |
| Result: no secrets in the repository or in the run files | None of the two secret values of this run is in any tracked file; there is no compose file. Without `.env`, or with an empty secret, `stack.sh` stops with a message. | `secrets-grep.txt`, `no-env-error.txt` |

### 4. Migrations on deployment

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| Migrations at deployment (entrypoint or separate service) | `stack.sh up` runs `profile migrate --yes` and `budget migrate` after PostgreSQL is ready and before either service starts (the one-shot services of compose, in order). Both are idempotent. | `stack-up.txt` |
| Result: a clean database comes up with the schema | `.run/pgdata` did not exist before `up`; afterwards `\dt` lists the tables of both databases. The second start prints `No new migrations` and `Database schema is up to date`. | `psql-dt.txt`, `stack-up.txt`, `persist.txt` |

### 5. Health check

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| `/health` checks the dependency (a database connection), not just "alive" | Each service runs `SELECT 1` against its database with a 2 s limit: `200 {"status":"ok","checks":{"database":"up"}}` or `503 {"status":"degraded","checks":{"database":"down"}}`. | `health-ok.txt`, `health-down.txt` |
| A health check in the deployment | Equivalent of the compose `healthcheck` and `depends_on`: `stack.sh up` waits for `/health` 200 of Profile and then of Budget, or fails with the log tail; `stack.sh status` prints the answer of each service and exits non-zero if anything is down or degraded. | `stack-up.txt`, `status.txt`, `health-down.txt` |
| Result: predictable answer, changes when the database is unavailable | `stack.sh db-stop`: both services answer 503 `degraded`, `status` exits 1. After `db-start` both return to 200 (Profile at once, Budget 6 s later while its pool reconnects). | `health-down.txt`, `health-recovered.txt` |

### 6. Observability

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| Structured logs: level, time, request id where possible | One JSON object per line: `time` (UTC, ms), `level`, `service`, `message`, `requestId`, then the other fields. `X-Request-ID` of the client is kept or one is generated, returned in the response header and present in every line of that request. | `logs-json.txt` |
| At least one metric: request count, response time | `GET /metrics` of each service: `http_requests_total{method,route,status}` and the histogram `http_request_duration_seconds`, plus `process_start_time_seconds` and Budget's `summary_cache_events_total`. | `metrics.txt` |
| Result: the logs and metrics tell what happens without reading the code | See [What the logs and metrics tell](#what-the-logs-and-metrics-tell): a request is found by its id, a failure is a `warning` or `error` line with its reason, load and slow routes are read from the counters. | `logs-json.txt`, `metrics.txt` |

### 7. CI

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| On every change: install dependencies -> lint -> tests -> build | `.github/workflows/ci.yml`, trigger `push` and `pull_request`, one job on `ubuntu-24.04` with the steps in this order: Install dependencies, Lint (`swift format lint --strict`), Test (`./scripts/test.sh`), Build (`./scripts/build.sh`), then Deploy check (`stack.sh up` and `smoke.sh`). A failing step stops the job. Equivalent: the last stage builds the binaries instead of a Docker image. | `ci.yml`, `lint-ok.txt` (the lint step passes locally) |
| Status shown in the README | The badge at the top of the README links to the workflow. | `README.md` |
| Result: a green run on the current code | <https://github.com/albtugel/Netly/actions/runs/46843364765>: install dependencies, lint, tests (58 + 112), build and deploy check all passed. The tests were not run locally for this protocol: CI runs them. | CI log |

### 8. Final check

| Requirement | How it is met | Evidence |
| ----------- | ------------- | -------- |
| The system started only by the one command is fully working | Everything below ran against the system started by `./scripts/stack.sh up` on an empty database, nothing started by hand. | `stack-up.txt`, `status.txt` |
| Repeat the key scenarios of the earlier works (CRUD, authentication, the summary cache scenario) | `./scripts/smoke.sh` ran 63 checks, all passed: registration and login, roles (403), CRUD of subscriptions, debts and goals with 401, 404 and 422, another user's records, goal contributions, the summary `MISS`, `HIT` and invalidation, `X-Request-ID` found in the log, metrics, and a database outage. | `smoke-output.txt` |
| Result: the protocol `docs/deploy-check.md` | This file. | |

## Protocol

### Start from nothing

No `.env`:

```
$ ./scripts/stack.sh up
error: .env not found; run scripts/init-env.sh to create it
exit code: 1
```

`.env` is created once, and never overwritten:

```
$ ./scripts/init-env.sh
Created .env with a new DB_PASSWORD and JWT_SECRET (mode 600)
$ ./scripts/init-env.sh
.env already exists and is left as it is; move it away first to generate a new one
```

Build (`build-output.txt`, trimmed):

```
== resolve profile-service
== resolve budget-service
== build profile-service
Build complete! (143.16 sec)
== build budget-service
Build complete! (101.90 sec)
Built .run/bin/profile and .run/bin/budget
./scripts/build.sh  ...  5:20.16 total
```

Start on an empty database (`stack-up.txt`, trimmed):

```
$ ./scripts/stack.sh up
== PostgreSQL: creating the cluster in .run/pgdata
== PostgreSQL: starting on 127.0.0.1:5440
created database netly_profile
created database netly_budget
PostgreSQL is ready
== migrations
...
Migration successful
{"level":"info","service":"netly-budget","message":"Migrating 001_create_budget_schema from group _hb_default "}
{"level":"info","service":"netly-budget","message":"Migrating 002_add_goal_status_index from group _hb_default "}
== profile: starting on port 8081
profile is healthy (pid 98545)
== budget: starting on port 8082
budget is healthy (pid 98557)
System is up: profile http://127.0.0.1:8081, budget http://127.0.0.1:8082, PostgreSQL 127.0.0.1:5440
real 0m5.610s
```

The schema is in place (`psql-dt.txt`):

```
 netly_profile: _fluent_migrations, users
 netly_budget:  _hb_pg_migrations, debts, goal_contributions, goals, subscriptions
```

State, processes and sockets (`status.txt`, `processes.txt`, `ports.txt`):

```
$ ./scripts/stack.sh status
postgres: running (127.0.0.1:5440)
profile: running (pid 98545, port 8081), /health 200 {"checks":{"database":"up"},"service":"netly-profile","status":"ok"}
budget: running (pid 98557, port 8082), /health 200 {"checks":{"database":"up"},"service":"netly-budget","status":"ok"}
exit code: 0

USER     PID COMMAND
cowboy 98517 /opt/homebrew/Cellar/postgresql@16/16.16/bin/postgres -D .run/pgdata -p 5440
cowboy 98545 .run/bin/profile serve --env production
cowboy 98557 .run/bin/budget serve
root processes of the project: 0

$ lsof -nP -iTCP:5440 -iTCP:8081 -iTCP:8082 -sTCP:LISTEN
postgres 98517 cowboy 5u IPv4 ... TCP 127.0.0.1:5440 (LISTEN)
profile  98545 cowboy 12u IPv4 ... TCP 127.0.0.1:8081 (LISTEN)
budget   98557 cowboy 15u IPv4 ... TCP 127.0.0.1:8082 (LISTEN)
```

### Key scenarios (`smoke-output.txt`)

`./scripts/smoke.sh` finished in 12.9 s with `All smoke checks passed` (63 PASS lines). The groups, with a few real lines:

```
== Authentication
PASS GET /users/me with the token -> 200
PASS GET /admin/users as a user -> 403
== Budget CRUD
PASS subscriptions: list without a token -> 401
PASS subscriptions: invalid body -> 422
PASS subscriptions: create -> 201
PASS subscriptions: another user reads the record -> 404
PASS goal contribution raises savedAmount -> 201
== Summary cache
PASS summary after the writes, X-Cache: MISS -> 200
PASS summary again, X-Cache: HIT -> 200
PASS PATCH invalidates the summary -> 200
PASS summary after PATCH has the new figures, X-Cache: MISS -> 200
== Request id and logs
PASS .run/logs/budget.log has the JSON access-log line with requestId smoke-1796201051-4514
== Database outage
PASS database stopped: GET http://localhost:8081/health -> 503
PASS database stopped: GET http://localhost:8082/health -> 503
PASS database stopped: cached summary, X-Cache: HIT -> 200
PASS database stopped: uncached summary after 5.329119 s -> 503
PASS database started again: GET http://localhost:8082/health -> 200
```

### The database stopped (`health-down.txt`, `health-recovered.txt`)

```
$ ./scripts/stack.sh db-stop
$ curl -si http://localhost:8081/health
HTTP/1.1 503 Service Unavailable
{"checks":{"database":"down"},"service":"netly-profile","status":"degraded"}
$ curl -si http://localhost:8082/health
HTTP/1.1 503 Service Unavailable
{"checks":{"database":"down"},"service":"netly-budget","status":"degraded"}
$ ./scripts/stack.sh status
postgres: NOT running
profile: running (pid ..., port 8081), /health 503 {"checks":{"database":"down"},...,"status":"degraded"}
budget: running (pid ..., port 8082), /health 503 {"checks":{"database":"down"},...,"status":"degraded"}
exit code: 1

$ ./scripts/stack.sh db-start
Budget /health back to 200 6 s after db-start returned (its pool reconnects)
$ ./scripts/stack.sh status        -> all three running, /health 200, exit code 0
```

The reason is in the Budget log, not in the response: `{"level":"warning","message":"health check: database is down","requestId":"...","reason":"no answer within the time limit"}`.

### Data survives a restart (`persist.txt`)

```
marker user: persist-26882@netly.test
POST /auth/register -> HTTP 201
POST /auth/login -> HTTP 200; rows with this email in netly_profile.users: 1
$ ./scripts/stack.sh down        (budget, profile, PostgreSQL stopped; .run/pgdata is still there)
$ ./scripts/stack.sh status      -> all three NOT running, exit code 1
$ ./scripts/stack.sh up          (No new migrations. Database schema is up to date. all healthy)
POST /auth/login -> HTTP 200; rows with this email in netly_profile.users: 1
```

### What the logs and metrics tell

The logs of a run are `.run/logs/profile.log`, `budget.log` and `postgres.log`. Without reading any code:

```
$ jq -cR 'fromjson? | select(.requestId == "smoke-1796201051-4514")' .run/logs/budget.log
{"time":"2026-12-02T08:44:13.304Z","level":"info","service":"netly-budget","message":"summary cache hit","requestId":"smoke-1796201051-4514","userId":"1ccb3920-..."}
{"time":"2026-12-02T08:44:13.305Z","level":"info","service":"netly-budget","message":"request completed","requestId":"smoke-1796201051-4514","durationMs":"0.091","method":"GET","path":"/api/v1/summary","status":"200"}

$ jq -R 'fromjson? | select(.level=="warning" or .level=="error") | .message' .run/logs/budget.log | sort | uniq -c
   3 "request completed"          <- requests that ended with 5xx while the database was stopped
   2 "health check: database is down"
   1 "summary computation failed"
```

The first command follows one request from the client's `X-Request-ID` through the cache decision to the end of the request and its duration. The second lists everything that went wrong in the run and why. The start-up line `Server started and listening on 127.0.0.1:8082` shows the bound address.

```
$ curl -s http://localhost:8081/metrics | grep -E '^(http_requests_total|http_request_duration_seconds_count)'
http_requests_total{method="GET",route="/api/v1/admin/users",status="403"} 1
http_requests_total{method="GET",route="/health",status="503"} 1
http_requests_total{method="POST",route="/api/v1/auth/login",status="200"} 2
http_requests_total{method="POST",route="/api/v1/auth/login",status="401"} 1
http_request_duration_seconds_count{method="GET",route="/health"} ...
```

Request counts by route and status show who calls what and how often fails (the `401` and `403` rows are the checks of the smoke run); the `_sum` and `_count` of the histogram give the mean time per route.

### Lint and secrets

`lint-ok.txt`: `swift format lint --strict --recursive` over both services exits 0. `secrets-grep.txt`: neither secret of this run appears in any tracked file, and `git ls-files` has no Docker or compose file. `check-ignore.txt`: `.gitignore:5:.env`, `.gitignore:12:.run/`.

## Defence scenarios

**Start from scratch.** `./scripts/init-env.sh`, then `./scripts/stack.sh up`; the first run builds (5 minutes), later runs take seconds. Show `./scripts/stack.sh status` and `./scripts/smoke.sh`. To start from an empty database: `./scripts/stack.sh reset --yes`, then `up`.

**`/health` with the database stopped.** `./scripts/stack.sh db-stop`, `curl -i localhost:8082/health` gives `503` and `"database":"down"`; `./scripts/stack.sh status` exits 1; `./scripts/stack.sh db-start` brings both back to 200 (Budget needs a few seconds to reconnect).

**Where CI runs the tests and what a failing test does.** In the `Test` step of the `check` job (`./scripts/test.sh`, PostgreSQL on the runner). The step exits non-zero, the job stops, so `Build` and `Deploy check` do not run, and the push shows a red status. The lint step before it works the same way. A real example: run [46841822402](https://github.com/albtugel/Netly/actions/runs/46841822402) failed in `Test` (the dependencies did not compile on Swift 6.2), and `Build` and `Deploy check` were skipped.

**`build.sh` line by line.** `set -euo pipefail` stops at the first error. `cd "$(dirname "$0")/.."` runs it from the repository root whatever the current directory. `id -u` equal to 0 exits with the reason: the services must not run as root. Step 1, `swift package resolve` per service: dependencies are fetched on their own. Step 2, `swift build -c release --product App` per service: the optimized binary; `install -m 755` copies it from the build directory (`--show-bin-path`) to `.run/bin/<service>`.

**`stack.sh` in short.** `load_env` sources `.env` and stops with a hint if it or a secret is missing. `find_postgres` looks on `PATH`, then in the Homebrew and Debian locations. `db_start` runs `initdb` once (`scram-sha-256`, password through a mode-600 file that is deleted, never on a command line), listens on `127.0.0.1` and `DB_PORT` only, then creates the two databases. `start_service` starts the binary in the background with its own `DB_NAME` and `PORT`, writes its pid, and waits for `/health` 200 or fails with the log tail. `cmd_up` calls them in order: build if needed, database, migrations, Profile, Budget. `cmd_down` stops Budget, Profile, then PostgreSQL. `cmd_status` prints each component and exits 1 if one is down or degraded.

## Limits

- No containers: the result depends on the Swift and PostgreSQL installed on the host. Swift 6.4 is used because the current releases of swift-log and swift-crypto need a compiler newer than 6.2: the first CI run on Swift 6.2 failed in the test step for that reason. The committed `Package.resolved` of each service pins the dependency versions, so every environment resolves the same ones.
- One host, one instance of each service. The summary cache is in the memory of one Budget process.
- No TLS. `/metrics` has no authentication. The services and PostgreSQL listen on loopback only (`HOST`, default `127.0.0.1`); exposing them needs a TLS reverse proxy that keeps `/metrics` internal.
- Secrets are in a local `.env` (mode 600), not in a secret manager. The old public development JWT secret from the early commits is still in the git history and must not be used.
- The database role of the services is the PostgreSQL superuser created by `initdb`, as the `POSTGRES_USER` of the Docker image was; a dedicated role per service would be the next hardening step.
- `stack.sh up` rebuilds nothing when `.run/bin` exists: after a code change run `scripts/build.sh`.
- Nothing restarts a service that crashes or reports 503; `stack.sh status` only shows it.
- The tests were not run locally for this protocol; their result is the CI run linked at the top.
- `stack.sh` trusts the pid files: after a reboot a stale pid could belong to another process of the same user. `scripts/dev-token.sh` passes the signing key to `openssl` as an argument, which another local user could see in `ps`: it is a single-user development helper.

## Evidence files

The run left these files in `.deploy-evidence/` (git-ignored, local): `env-info`, `no-env-error`, `init-env`, `build-output`, `stack-up`, `status`, `psql-dt`, `processes`, `ports`, `health-ok`, `health-down`, `health-recovered`, `persist`, `logs-json`, `metrics`, `smoke-output`, `lint-ok`, `check-ignore`, `secrets-grep` (all `.txt`). The excerpts in this file are copied from them.
