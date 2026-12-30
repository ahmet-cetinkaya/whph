#!/usr/bin/env bash
# Starts a throwaway relay container from IMAGE (default whph-sync-relay:local) on 127.0.0.1 and runs
# test/container_e2e_test.dart against it, including a container restart. Needs docker and the Dart SDK.
# Build the image first: docker build -f packages/whph_sync_relay/Dockerfile -t whph-sync-relay:local .
set -euo pipefail
# The key and token are written to a temp dir; keep them private from the first byte.
umask 077

IMAGE="${IMAGE:-whph-sync-relay:local}"
PORT="${PORT:-18788}"
NAME="relaytest-e2e-$$"
VOLUME="$NAME-state"
RELAY_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$(mktemp -d)"

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker volume rm "$VOLUME" >/dev/null 2>&1 || true
  docker run --rm --user 0 --entrypoint rm -v "$WORK_DIR:/work" "$IMAGE" -rf /work/static.key /work/tokens.txt >/dev/null 2>&1 || true
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# The relay refuses a key file that is not 0600, and the container user is uid 10001.
KEY_OUTPUT="$(docker run --rm "$IMAGE" --gen-key)"
echo "$KEY_OUTPUT" | sed -n 's/^static-key: //p' >"$WORK_DIR/static.key"
FINGERPRINT="$(echo "$KEY_OUTPUT" | sed -n 's/^fingerprint: //p')"
TOKEN="$(openssl rand -hex 32)"
echo "$TOKEN" >"$WORK_DIR/tokens.txt"
chmod 0600 "$WORK_DIR/static.key" "$WORK_DIR/tokens.txt"
docker run --rm --user 0 --entrypoint chown -v "$WORK_DIR:/work" "$IMAGE" 10001 /work/static.key /work/tokens.txt

# Every test connection reaches the relay from the Docker gateway, so the per-source accept rate is raised to cover
# the health checks below and the suite's connections.
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:8787" \
  -v "$VOLUME:/data/relay-state" \
  -v "$WORK_DIR/static.key:/run/secrets/static_key:ro" \
  -v "$WORK_DIR/tokens.txt:/run/secrets/tokens_txt:ro" \
  "$IMAGE" --port 8787 --state-dir /data/relay-state --token-file /run/secrets/tokens_txt \
  --static-key-file /run/secrets/static_key --handshake-interval-seconds 0 --max-accepts-per-source 64 >/dev/null

for _ in $(seq 1 30); do
  if curl -fs "http://127.0.0.1:$PORT/health" >/dev/null; then break; fi
  sleep 1
done
curl -fs "http://127.0.0.1:$PORT/health" >/dev/null || { docker logs "$NAME"; exit 1; }

cd "$RELAY_DIR"
WHPH_RELAY_PORT="$PORT" WHPH_RELAY_TOKEN="$TOKEN" WHPH_RELAY_FINGERPRINT="$FINGERPRINT" \
  WHPH_RELAY_RESTART_COMMAND="docker restart $NAME" \
  dart test --tags container test/container_e2e_test.dart

echo "--- container log (reason categories only) ---"
docker logs "$NAME" 2>&1 | tail -20
