# netly-profile

Responsibility: registration, login and tokens, roles, income sources and essential expenses.

Framework: Vapor with Fluent and JWT. Default port: 8081. Database: `netly_profile`.

## Run

```bash
../../scripts/init-env.sh              # once: creates .env with generated secrets
../../scripts/stack.sh db-start        # PostgreSQL from .run/pgdata, with both databases
set -a && . ../../.env && set +a
export DB_NAME=netly_profile PORT=8081
swift run App migrate --yes            # creates or updates the schema
swift run App                          # serves on :8081
swift run App make-admin a@netly.kz    # grants the admin role to an existing account
```

The settings are the same variables as in Budget Service: `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `DB_PASSWORD`, `DB_SSLMODE`, `JWT_SECRET` (required, at least 32 bytes; the service refuses to start without it), `PORT`, `SERVICE_VERSION` (release name, `dev` by default) and `LOG_LEVEL` (`trace`, `debug`, `info` by default, `notice`, `warning`, `error`, `critical`; anything else stops start-up with a message). The repository holds no secret values: `DB_PASSWORD` and `JWT_SECRET` come from `.env` (see [`.env.example`](../../.env.example)). `App migrate` and `App make-admin` read `JWT_SECRET` too, because they share the application's configuration.

## Endpoints

| Method | Path | Access | Description |
| ------ | ---- | ------ | ----------- |
| GET | `/` | everyone | Service name and `version`, without touching the database |
| GET | `/health` | everyone | Health check including the database: `200` or `503` |
| GET | `/metrics` | everyone | Prometheus metrics |
| POST | `/api/v1/auth/register` | everyone | Registration: `201` and an account with the role `user` |
| POST | `/api/v1/auth/login` | everyone | Login: `200` and a JWT for 15 minutes |
| GET | `/api/v1/users/me` | user, admin | The account of the token's owner |
| GET | `/api/v1/admin/users` | admin | All accounts, paged; a `user` gets `403` |
| GET, POST | `/api/v1/income-sources` | user, admin | The caller's income sources: paged list and creation (`201`) |
| GET, PATCH, DELETE | `/api/v1/income-sources/{id}` | user, admin | One source; another user's answers `404` |
| GET, PUT | `/api/v1/expenses` | user, admin | Essential expenses: `rent`, `food`, `utilities`, `transport`; `PUT` replaces the whole set, a missing category is 0 |
| GET | `/api/v1/users/me/baseline` | user, admin | Guaranteed and expected income and essential expenses for a month; called by Budget Service |

An income source has `name`, `payPeriod` (`hourly`, `daily`, `weekly`, `monthly`, `fixed`), `rate`, `unitsPerWeek` (hours or days a week, required for `hourly` and `daily` and allowed only there) and `isRegular` (`true` by default). The response adds the monthly equivalent, `monthlyAmount`.

Contract: [`docs/api/profile-service.openapi.yaml`](../../docs/api/profile-service.openapi.yaml). Errors are `{"error": {"code": …, "message": …, "details": […]}}`, as in Budget Service.

## Health, logs and metrics

- **`GET /health`** runs `SELECT 1` through the connection pool with a hard 2 second limit: `200 {"status":"ok","service":"netly-profile","checks":{"database":"up"}}`, or `503` with `"status":"degraded"` and `"database":"down"` when the database is unreachable, failing or slower than that. The cause goes to the log as a warning, not into the body. Code: [`Observability/Health.swift`](Sources/App/Observability/Health.swift).
- **Logs** are one JSON object per line on stdout: `time` (UTC, milliseconds), `level`, `service`, `message`, `requestId` when the line belongs to a request, then the other fields as strings. Every request writes one `request completed` line with `method`, `path` (the route template, `unmatched` for an unknown route), `status` and `durationMs`; status 500 and above is logged at `error`. Handler: [`JSONLogHandler.swift`](Sources/App/Observability/JSONLogHandler.swift).
- **Request id.** A valid client `X-Request-ID` (1 to 64 printable ASCII characters) is kept, otherwise one is generated; it is echoed in the `X-Request-ID` response header, errors included, and appears in every log line of the request.
- **`GET /metrics`** (Prometheus text format 0.0.4, no token): `http_requests_total{method,route,status}`, the `http_request_duration_seconds` histogram and `process_start_time_seconds`. The values live in the process and restart from zero with it.

## Passwords and tokens

- A password is 8 characters to 72 bytes long (bcrypt ignores everything after byte 72). Only its bcrypt hash with cost 12 is stored; hashing runs in a thread pool, so it does not block the event loop.
- A wrong password and an unknown email give the same `401 Invalid email or password`. A hash is checked for an unknown email too, so the response time does not reveal whether the address is registered.
- The token is an HS256 JWT with `sub` (user id), `role`, `iat` and `exp` = `iat` + 900 s. Budget Service verifies its signature with the shared `JWT_SECRET`.
- A `role` in the registration body is ignored. Only the command `App make-admin` grants `admin`.
- Login and registration accept at most 10 requests a minute from one IP address, counted per route; the next one gets `429 too_many_requests` with a `Retry-After` header.

## Test

```bash
swift test
```

Access checks, validation, health and the unit tests run without a database: a substituted probe imitates an unreachable one for `/health`, and one test sends the real pool to a port where nothing listens. Registration, login, roles, income and expenses are tested against PostgreSQL when the `DB_*` variables are set, and only in a database whose name ends in `_test`: the tests empty the tables and must not touch the working `netly_profile`. `scripts/test.sh profile` from the repository root runs everything with a coverage report.
