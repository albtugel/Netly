# netly-gateway

Responsibility: one address for all replicas of Budget Service. It sends every request to one replica and keeps no data of its own.

Framework: Hummingbird 2 with AsyncHTTPClient. Default port: 8082. `scripts/stack.sh` starts it and maintains its list of replicas.

| Variable | Default | Purpose |
| -------- | ------- | ------- |
| `UPSTREAMS_FILE` | none, required | File with one replica port per line; it is reread twice a second |
| `HOST` | `127.0.0.1` | Address to bind to |
| `PORT` | `8082` | HTTP port |
| `SERVICE_VERSION` | `dev` | Release name, shown in `/gateway/status` |
| `LOG_LEVEL` | `info` | `trace` to `critical` |

## How it works

- **Choosing a replica.** Round robin over the replicas whose `/health` answers `200`. If none is ready, for example because PostgreSQL is down, it uses those that still answer `GET /`, so cached summaries are served.
- **Removing a replica.** A port deleted from the file gets no new requests and leaves the list after its last answer. A rolling update relies on this.
- **Repeating a request.** If the connection was refused, any request goes to another replica. If the replica failed after the request was sent, only `GET` and `HEAD` are repeated: a `POST`, `PATCH` or `DELETE` may already have been carried out, so the client gets `502`.
- **Limits.** 2 MB for a request body (`413` above it), 16 MB for a response, 30 seconds for an answer. With no replica available the answer is `503`.
- **Headers.** `X-Served-By` names the replica that answered. A valid `X-Request-ID` is kept, otherwise one is generated and passed on.

`GET /gateway/status` lists the replicas: `port`, `ready`, `alive`, `inFlight`, `draining`. It needs no token, so the gateway listens on loopback only.

The gateway does not check tokens: every replica verifies the JWT itself.

## Test

```bash
swift test    # needs no database; from the repository root: scripts/test.sh gateway
```

Code: [`Gateway.swift`](Sources/App/Gateway.swift) forwards the requests, [`UpstreamPool.swift`](Sources/App/UpstreamPool.swift) chooses the replica.
