#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -f .env ]; then
    # shellcheck disable=SC1091
    set -a && . ./.env && set +a
fi
DB_USER=${DB_USER:-netly}
: "${DB_PASSWORD:?set DB_PASSWORD in .env (run scripts/init-env.sh)}"
export DB_PASSWORD
SERVICES=${*:-profile budget}

docker compose up -d --wait postgres >/dev/null
for service in $SERVICES; do
    database="netly_${service}_test"
    docker compose exec -T postgres dropdb -U "$DB_USER" --if-exists --force "$database"
    docker compose exec -T postgres createdb -U "$DB_USER" "$database"
done

mkdir -p coverage
for service in $SERVICES; do
    echo "== $service-service"
    # `-e DB_PASSWORD` without a value passes the variable through, keeping it off the command line.
    docker run --rm --network netly \
        -v "$PWD/services/$service-service":/src -v "$PWD/coverage":/coverage -w /src \
        -e DB_HOST=postgres -e DB_NAME="netly_${service}_test" -e DB_USER="$DB_USER" -e DB_PASSWORD \
        -e SERVICE="$service" \
        swift:6.2-noble bash -c '
            set -euo pipefail
            swift test --enable-code-coverage
            bin=$(swift build --show-bin-path)
            tests="$bin/$SERVICE-servicePackageTests.xctest"
            ignore="(\.build|Tests)/"
            llvm-cov report "$tests" -instr-profile="$bin/codecov/default.profdata" -ignore-filename-regex="$ignore" \
                | tee "/coverage/$SERVICE-service.txt"
            rm -rf "/coverage/$SERVICE-service"
            llvm-cov show "$tests" -instr-profile="$bin/codecov/default.profdata" -ignore-filename-regex="$ignore" \
                -format=html -output-dir="/coverage/$SERVICE-service"
        '
done
echo "Coverage: coverage/<service>-service.txt, HTML in coverage/<service>-service/index.html"
