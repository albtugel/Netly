# Build stage: the full Swift toolchain, none of which reaches the runtime image.
FROM swift:6.2-noble AS build
WORKDIR /build

# Dependencies get their own layer: it is rebuilt only when Package.swift changes, not on source edits.
COPY Package.swift ./
RUN swift package resolve

# Tests are copied because the manifest declares a test target; only the App product is built.
COPY Sources ./Sources
COPY Tests ./Tests
# The Swift runtime is linked into the binary, so the runtime stage needs no toolchain.
RUN swift build -c release --static-swift-stdlib --product App

# Runtime stage: the same Ubuntu release as the build image.
FROM ubuntu:noble
# curl serves HEALTHCHECK; ca-certificates and tzdata serve TLS and time zones.
# Versions are not pinned: the Ubuntu archive drops superseded ones, so a pin would break later builds.
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl tzdata \
    && rm -rf /var/lib/apt/lists/*
# An unprivileged system user with a fixed uid, so the process never runs as root.
RUN useradd --system --uid 10001 --user-group --no-log-init --no-create-home --shell /usr/sbin/nologin netly

WORKDIR /app
# Left owned by root: the service user can run the binary but not replace it.
COPY --from=build /build/.build/release/App ./App
USER 10001:10001

# Documents the port the server listens on; publishing it is up to docker run or compose.
EXPOSE 8082
# /health answers 503 when the database is unreachable, so the container then turns unhealthy.
# Shell form on purpose, so that PORT is expanded when the check runs.
# hadolint ignore=DL3025
HEALTHCHECK --interval=10s --timeout=5s --start-period=30s --retries=3 \
    CMD curl -fsS "http://127.0.0.1:${PORT:-8082}/health" || exit 1

# Exec form: the server is PID 1 and receives SIGTERM from docker stop.
ENTRYPOINT ["./App"]
# Hummingbird has a single server, the production SwiftNIO one; there is no development or auto-reload mode.
CMD ["serve"]
