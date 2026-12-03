# Multi-stage Dockerfile for whph-sync-relay
FROM dart:stable AS build

WORKDIR /app

# Copy sync core and relay packages
COPY packages/whph_sync_core /app/packages/whph_sync_core
COPY packages/whph_sync_relay /app/packages/whph_sync_relay

WORKDIR /app/packages/whph_sync_relay
RUN dart pub get
RUN dart compile exe bin/relay.dart -o relay

# Minimal runtime image
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN useradd -u 10001 -m relayuser \
    && mkdir -p /data/relay-state \
    && chown relayuser /data/relay-state

WORKDIR /home/relayuser
COPY --from=build /app/packages/whph_sync_relay/relay /usr/local/bin/relay

USER relayuser

EXPOSE 8787

ENTRYPOINT ["relay"]
CMD ["--port", "8787", "--state-dir", "/data/relay-state", "--token-file", "/run/secrets/tokens.txt", "--static-key-file", "/run/secrets/static.key"]
