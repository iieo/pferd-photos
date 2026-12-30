#!/usr/bin/env bash
# Runs the integration tests against the real server: own Postgres container, own port, and
# everything is removed again afterwards.
set -euo pipefail
cd "$(dirname "$0")/../.."

name=photos-client-test-db
port="${PHOTOS_TEST_PORT:-8095}"
data="$(mktemp -d)"
server=
clean_up() {
    [[ -n "$server" ]] && kill "$server" 2>/dev/null || true
    docker rm -f "$name" >/dev/null 2>&1 || true
    rm -rf "$data"
}
trap clean_up EXIT

docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -p 127.0.0.1:55439:5432 \
    -e POSTGRES_USER=photos -e POSTGRES_PASSWORD=photos -e POSTGRES_DB=photos \
    postgres:16 >/dev/null
until docker exec "$name" pg_isready -q -h 127.0.0.1 -U photos; do sleep 0.5; done

cargo build -p photo-server -j 3
scripts/build-wasm.sh "$PWD/target/wasm-test" >/dev/null
export PHOTOS_TEST_WASM="$PWD/target/wasm-test"
export PHOTOS_TEST_DB="$name"
export PHOTOS_TEST_URL="http://localhost:$port" PHOTOS_TEST_LOG="$data/server.log"
export PHOTOS_DATABASE_URL=postgres://photos:photos@127.0.0.1:55439/photos \
    PHOTOS_LISTEN="127.0.0.1:$port" PHOTOS_PUBLIC_URL="$PHOTOS_TEST_URL" \
    PHOTOS_STORAGE="$data/storage" \
    PHOTOS_DEV_LOG_CODES=true PHOTOS_DEV_RATE_LIMIT_FACTOR=1000 NO_COLOR=1
start() {
    export PHOTOS_REGISTRATION="$1"
    target/debug/server >>"$PHOTOS_TEST_LOG" 2>&1 &
    server=$!
    until curl -fsS "$PHOTOS_TEST_URL/healthz" >/dev/null 2>&1; do
        kill -0 "$server" || { cat "$PHOTOS_TEST_LOG"; exit 1; }
        sleep 0.3
    done
}

start open
cargo test -p photo-client -j 3 --test server -- --ignored --skip only_with_an_invitation "$@"
kill "$server"
wait "$server" || true

start invite
PHOTOS_TEST_INVITED=invited@example.org
PHOTOS_TEST_INVITE="$(target/debug/server invite "$PHOTOS_TEST_INVITED" | tail -1)"
export PHOTOS_TEST_INVITED PHOTOS_TEST_INVITE
cargo test -p photo-client -j 3 --test server -- --ignored --exact only_with_an_invitation
