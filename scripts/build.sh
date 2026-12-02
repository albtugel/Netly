#!/usr/bin/env bash
# Builds both services into optimized production binaries: .run/bin/profile and .run/bin/budget.
# Works on macOS and Linux; needs Swift 6.2 or newer. Run it again after a code change: only what changed is rebuilt.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(id -u)" = 0 ]; then
    echo "error: do not build or run the services as root; use a normal user (the services never need root)" >&2
    exit 1
fi

SERVICES="profile budget"

# Step 1: dependencies on their own, so they are fetched once and the build step below can work offline.
for service in $SERVICES; do
    echo "== resolve $service-service"
    (cd "services/$service-service" && swift package resolve)
done

# Step 2: release build (optimized, no debug checks). Both services start the production NIO HTTP server;
# Profile Service is run with `serve --env production`.
mkdir -p .run/bin
for service in $SERVICES; do
    echo "== build $service-service"
    (
        cd "services/$service-service"
        swift build -c release --product App
        install -m 755 "$(swift build -c release --show-bin-path)/App" "../../.run/bin/$service"
    )
done
echo "Built .run/bin/profile and .run/bin/budget"
