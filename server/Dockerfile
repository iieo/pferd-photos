# Build from the root of the repository: docker build -f server/Dockerfile .
# The digests fix what the tags mean. Renew both together to get security updates.
FROM node:22.24.0-trixie-slim@sha256:45721e27b64d8e502e2f73c1662ecc4ec1e21da6c750402cbff7b508b4e42298 AS node

FROM rust:1.96-slim-trixie@sha256:31ee7fc65186be7e0e0ccb3f2ca305f14e4739e7642a1ae65753aa5d7b874523 AS source
RUN apt-get update && apt-get install -y --no-install-recommends cmake g++ make
WORKDIR /src
# The whole workspace, because Cargo.lock belongs to all of it.
COPY Cargo.toml Cargo.lock ./
COPY core core
COPY server server
COPY client client
COPY ffi ffi
COPY wasm wasm
COPY web/tests/seed web/tests/seed

FROM source AS server
RUN cargo build --release --locked -p photo-server && mkdir /data

# The pages for shared links and televisions, from the same source.
FROM source AS web
COPY --from=node /usr/local/bin/node /usr/local/bin/
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && npm install -g pnpm@12.15.0
COPY scripts/build-wasm.sh scripts/
RUN scripts/build-wasm.sh /wasm
COPY web/package.json web/pnpm-lock.yaml web/
RUN cd web && pnpm install --frozen-lockfile
COPY web web
RUN cp -R /wasm web/src/wasm && cd web && pnpm build
COPY server/compress.mjs server/
RUN node server/compress.mjs web/dist
COPY scripts/license-texts scripts/license-texts
RUN node server/licenses.mjs /licenses.txt

FROM gcr.io/distroless/cc-debian13:nonroot@sha256:147226966a55b5d45e282d5c504872f2b0abcc2ef2a3a7eba44f8e175f872bdd
COPY --from=server /src/target/release/server /server
COPY --from=web /src/web/dist /web
COPY --from=web /licenses.txt /licenses.txt
COPY LICENSE /LICENSE
COPY --from=server --chown=65532:65532 /data /data
ENV PHOTOS_LISTEN=0.0.0.0:8080 PHOTOS_STORAGE=/data PHOTOS_WEB_DIR=/web
USER 65532:65532
EXPOSE 8080
VOLUME /data
HEALTHCHECK --interval=30s --timeout=6s --start-period=20s CMD ["/server", "healthcheck"]
ENTRYPOINT ["/server"]
