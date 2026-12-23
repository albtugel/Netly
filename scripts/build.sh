#!/usr/bin/env bash
# Builds optimized production binaries of the services (all three, or the ones named: scripts/build.sh budget).
# Each build is a release in .run/releases/<version>/<service>; .run/bin/<service> is a symlink to the current one.
# <version> is the short commit hash, plus -dirty-<time> when there are uncommitted changes, so a release is never
# overwritten by different code. The last 3 releases stay, and every release that is current, running or previous.
# Works on macOS and Linux; needs Swift 6.4 or newer. Only what changed is recompiled.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$(id -u)" = 0 ]; then
    echo "error: do not build or run the services as root; use a normal user (the services never need root)" >&2
    exit 1
fi

SERVICES=${*:-profile budget gateway}
package_dir() {
    case "$1" in
    profile | budget) echo "services/$1-service" ;;
    gateway) echo services/gateway ;;
    *) echo "error: unknown service $1; expected profile, budget or gateway" >&2 && return 1 ;;
    esac
}

version=$(git rev-parse --short HEAD 2>/dev/null || echo nogit)
if [ "$version" = nogit ] || [ -n "$(git status --porcelain)" ]; then
    version="$version-dirty-$(date +%Y%m%d%H%M%S)"
fi

# Step 1: dependencies on their own, so they are fetched once and the build step below can work offline.
for service in $SERVICES; do
    dir=$(package_dir "$service")
    echo "== resolve $dir"
    (cd "$dir" && swift package resolve)
done

# Step 2: release build (optimized, no debug checks). The links move only after every build succeeded.
release=.run/releases/$version
mkdir -p .run/bin "$release"
for service in $SERVICES; do
    dir=$(package_dir "$service")
    echo "== build $dir"
    (cd "$dir" && swift build -c release --product App)
    binary=$(cd "$dir" && swift build -c release --show-bin-path)/App
    # Copy, then rename: a running binary must never be written into.
    cp "$binary" "$release/$service.new"
    chmod 755 "$release/$service.new"
    mv -f "$release/$service.new" "$release/$service"
done
for service in $SERVICES; do
    ln -sfn "../releases/$version/$service" ".run/bin/$service"
done

# Step 3: old releases take disk space; delete those nothing refers to.
keep=" $({
    ls -t .run/releases | head -n 3
    for link in .run/bin/*; do
        if [ -L "$link" ]; then basename "$(dirname "$(readlink "$link")")"; fi
    done
    cat .run/procs/* .run/previous-* 2>/dev/null | cut -d' ' -f1 || true
} | tr '\n' ' ') "
for old in .run/releases/*; do
    case "$keep" in
    *" $(basename "$old") "*) ;;
    *) rm -rf "$old" ;;
    esac
done
echo "Built release $version: $SERVICES"
