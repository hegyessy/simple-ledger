# syntax=docker/dockerfile:1

# Build the release on Linux, using the same Debian version as the runtime.
FROM erlang:28.5.0.11 AS build
WORKDIR /build
COPY . .
RUN bin/zev release

FROM debian:trixie-slim AS runtime
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libncurses6 libssl3t64 libstdc++6 tzdata \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 1000 app \
    && useradd --uid 1000 --gid app --create-home app

WORKDIR /app
COPY --from=build --chown=app:app /build/_build/prod/rel/simple_ledger/ ./
COPY --chmod=755 config/container-start.sh ./bin/container-start
ENV HOME=/home/app LANG=C.UTF-8 PORT=8080 BIND_IP=0.0.0.0 ZEV_DATABASE=/app/data/ledger.sqlite3
EXPOSE 8080
# Starts as root only to claim the disk, then runs everything as app.
ENTRYPOINT ["/app/bin/container-start"]
