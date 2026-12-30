# Multi-stage Dockerfile for whph-sync-relay
# Pinned by version and digest so a rebuild cannot change the toolchain silently. Dependabot proposes updates to
# both image pins. The relay tests in CI read the Dart version from this line, so keep the dart:<version>@ form.
FROM dart:3.14.5@sha256:c2fab5fa611722bc911f4efb2f9d10d2460cd9ce78c47d3a84039833ddd258ef AS build

WORKDIR /app

# Copy sync core and relay packages
COPY packages/whph_sync_core /app/packages/whph_sync_core
COPY packages/whph_sync_relay /app/packages/whph_sync_relay

WORKDIR /app/packages/whph_sync_relay
RUN dart pub get --enforce-lockfile
RUN dart compile exe bin/relay.dart -o relay

# Minimal runtime image
# debian:bookworm-slim, pinned by digest like the build image.
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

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
