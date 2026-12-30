#!/usr/bin/env bash
# Runs the browser tests against the real server: own Postgres container, own port, own
# folder. Everything is removed again afterwards. Arguments go to Playwright.
# With `--serve` it only starts the server and waits, for looking at the page by hand.
set -euo pipefail
cd "$(dirname "$0")/../.."

name=photos-web-test-db
port="${PHOTOS_WEB_TEST_PORT:-8097}"
data="$(mktemp -d)"
server=
clean_up() {
    [[ -n "$server" ]] && kill "$server" 2>/dev/null || true
    docker rm -f "$name" >/dev/null 2>&1 || true
    rm -rf "$data"
}
trap clean_up EXIT

[[ -f web/src/wasm/photo_bg.wasm ]] || scripts/build-wasm.sh >/dev/null
(cd web && pnpm build >/dev/null)
# As in the image of the server.
node server/compress.mjs web/dist
cargo build -p photo-server -p web-seed -j 3
web/tests/make-fixtures.sh

docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --name "$name" -p 127.0.0.1:55441:5432 \
    -e POSTGRES_USER=photos -e POSTGRES_PASSWORD=photos -e POSTGRES_DB=photos \
    postgres:16 -c fsync=off >/dev/null
until docker exec "$name" pg_isready -q -h 127.0.0.1 -U photos; do sleep 0.5; done

export PHOTOS_TEST_URL="http://localhost:$port" PHOTOS_TEST_LOG="$data/server.log"
export PHOTOS_TEST_SEED="$PWD/target/debug/web-seed"
PHOTOS_DATABASE_URL=postgres://photos:photos@127.0.0.1:55441/photos \
    PHOTOS_LISTEN="127.0.0.1:$port" PHOTOS_PUBLIC_URL="$PHOTOS_TEST_URL" \
    PHOTOS_STORAGE="$data/storage" PHOTOS_REGISTRATION=open PHOTOS_WEB_DIR=web/dist \
    PHOTOS_SOURCE_URL=https://example.org/source PHOTOS_IMPRINT_URL=https://example.org/imprint \
    PHOTOS_DEV_LOG_CODES=true PHOTOS_DEV_RATE_LIMIT_FACTOR=1000 NO_COLOR=1 \
    target/debug/server >"$PHOTOS_TEST_LOG" 2>&1 &
server=$!
until curl -fsS "$PHOTOS_TEST_URL/healthz" >/dev/null 2>&1; do
    kill -0 "$server" || { cat "$PHOTOS_TEST_LOG"; exit 1; }
    sleep 0.3
done

if [[ "${1:-}" == "--serve" ]]; then
    echo "$PHOTOS_TEST_URL $PHOTOS_TEST_LOG"
    wait "$server"
else
    cd web && pnpm exec playwright test "$@"
fi
