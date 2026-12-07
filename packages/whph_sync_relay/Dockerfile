# Multi-stage Dockerfile for whph-sync-relay
# dart:stable, pinned by digest so a rebuild cannot change the toolchain silently.
FROM dart:stable@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591 AS build

WORKDIR /app

# Copy sync core and relay packages
COPY packages/whph_sync_core /app/packages/whph_sync_core
COPY packages/whph_sync_relay /app/packages/whph_sync_relay

WORKDIR /app/packages/whph_sync_relay
RUN dart pub get
RUN dart compile exe bin/relay.dart -o relay

# Minimal runtime image
# debian:bookworm-slim, pinned by digest like the build image.
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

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

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 CMD ["relay", "--healthcheck"]

ENTRYPOINT ["relay"]
CMD ["--port", "8787", "--state-dir", "/data/relay-state", "--token-file", "/run/secrets/tokens_txt", "--static-key-file", "/run/secrets/static_key"]
