#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
GO_DOCKERFILE="$ROOT_DIR/Dockerfile"
ROUTER_DOCKERFILE="$ROOT_DIR/Dockerfile.9router"
GENERIC_DOCKERFILE="$ROOT_DIR/Dockerfile.generic"
ENTRYPOINT="$ROOT_DIR/entrypoint.sh"
LITESTREAM_CONFIG="$ROOT_DIR/litestream.yml"
DELETE_PATCH="$ROOT_DIR/patches/litestream-delete-fallback.patch"
RESTORE_PATCH="$ROOT_DIR/patches/litestream-restore-parallel.patch"

assert_contains() {
    EXPECTED=$1
    FILE=$2
    if ! grep -Fqx "$EXPECTED" "$FILE"; then
        echo "Expected '$EXPECTED' in $FILE" >&2
        exit 1
    fi
}

assert_includes() {
    EXPECTED=$1
    FILE=$2
    if ! grep -Fq "$EXPECTED" "$FILE"; then
        echo "Expected '$EXPECTED' in $FILE" >&2
        exit 1
    fi
}

# Both profiles must use the same application and Litestream database path.
assert_contains "ENV LITESTREAM_MODE=required \\" "$GO_DOCKERFILE"
assert_contains "ENV LITESTREAM_MODE=required \\" "$ROUTER_DOCKERFILE"
assert_contains "    DB_PATH=/data/db/data.sqlite \\" "$GO_DOCKERFILE"
assert_contains "    LITESTREAM_DB_PATH=/data/db/data.sqlite \\" "$GO_DOCKERFILE"
assert_contains "    LITESTREAM_EXPECTED_DB_PATH=/data/db/data.sqlite \\" "$GO_DOCKERFILE"
assert_contains "    DB_PATH=/data/db/data.sqlite \\" "$ROUTER_DOCKERFILE"
assert_contains "    LITESTREAM_DB_PATH=/data/db/data.sqlite \\" "$ROUTER_DOCKERFILE"
assert_contains "    LITESTREAM_EXPECTED_DB_PATH=/data/db/data.sqlite \\" "$ROUTER_DOCKERFILE"
assert_contains "  - path: \${LITESTREAM_DB_PATH}" "$LITESTREAM_CONFIG"
assert_contains "      url: \${LITESTREAM_REPLICA_URL}" "$LITESTREAM_CONFIG"

# The shared entrypoint must expose the supported mode and URL compatibility.
assert_contains "MODE=\${LITESTREAM_MODE:-auto}" "$ENTRYPOINT"
assert_contains "REPLICA=\${LITESTREAM_REPLICA_URL:-\${REPLICA_URL:-}}" "$ENTRYPOINT"
assert_contains '    auto|required|disabled)' "$ENTRYPOINT"
assert_contains 'logging:' "$LITESTREAM_CONFIG"
assert_contains '  level: info' "$LITESTREAM_CONFIG"
assert_contains '  source: true' "$LITESTREAM_CONFIG"
assert_contains "EFFECTIVE_LOG_LEVEL=\${LITESTREAM_LOG_LEVEL:-\${LOG_LEVEL:-info}}" "$ENTRYPOINT"

# Profile ports, application images, and pinned digests are explicit.
assert_contains 'EXPOSE 20130' "$GO_DOCKERFILE"
assert_contains 'EXPOSE 20128' "$ROUTER_DOCKERFILE"
if grep -Fq 'VOLUME ["/data"]' "$GO_DOCKERFILE" ||
   grep -Fq 'VOLUME ["/data"]' "$ROUTER_DOCKERFILE"; then
    echo '9Router profiles must not require a local Docker volume; Litestream is the durable store.' >&2
    exit 1
fi
assert_contains 'CMD ["9router-go"]' "$GO_DOCKERFILE"
assert_contains 'CMD ["node", "custom-server.js"]' "$ROUTER_DOCKERFILE"
assert_contains "    APP_USER=node \\" "$ROUTER_DOCKERFILE"
assert_contains '    APP_GROUP=node' "$ROUTER_DOCKERFILE"
assert_contains 'FROM golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS litestream_bin' "$GO_DOCKERFILE"
assert_contains 'FROM golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS litestream_bin' "$ROUTER_DOCKERFILE"
assert_contains 'FROM golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS litestream_bin' "$GENERIC_DOCKERFILE"
assert_includes 'ADD https://github.com/benbjohnson/litestream/archive/e641bf355a6d0242970f55a5cb60677f890e85a1.tar.gz' "$GO_DOCKERFILE"
assert_includes 'COPY patches/litestream-delete-fallback.patch' "$GO_DOCKERFILE"
assert_includes 'COPY patches/litestream-restore-parallel.patch' "$GO_DOCKERFILE"
assert_includes 'go build -trimpath' "$GO_DOCKERFILE"
for PROFILE_DOCKERFILE in "$GO_DOCKERFILE" "$ROUTER_DOCKERFILE" "$GENERIC_DOCKERFILE"; do
    assert_includes 'COPY patches/litestream-delete-fallback.patch' "$PROFILE_DOCKERFILE"
    assert_includes 'COPY patches/litestream-restore-parallel.patch' "$PROFILE_DOCKERFILE"
    assert_includes 'go build -trimpath' "$PROFILE_DOCKERFILE"
done
assert_contains 'FROM luqmenul/9router-go:1.9.20@sha256:990268b016ae3acbb573012c4a9b2053e5d974289e99f84ff082494645aa6be8' "$GO_DOCKERFILE"
assert_contains 'FROM decolua/9router:0.6.5@sha256:3bca9fc1dfde6986ec6b018b079c66a49848d2b372d68501c6a9793ee3790bb5' "$ROUTER_DOCKERFILE"
if ! grep -Fq 'DeleteObject' "$DELETE_PATCH" || ! grep -Fq 'DeleteObjects' "$DELETE_PATCH"; then
    echo 'Delete fallback patch must cover both S3 delete APIs' >&2
    exit 1
fi
if ! grep -Fq 'errgroup' "$RESTORE_PATCH"; then
    echo 'Restore patch must use errgroup for parallel level scans' >&2
    exit 1
fi

# The generic example has an explicit app contract but requires the operator to
# provide LITESTREAM_DB_PATH when replication is enabled.
assert_contains 'FROM python:3.15-alpine@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b' "$GENERIC_DOCKERFILE"
assert_contains "    DATA_DIR=/var/lib/generic-sqlite \\" "$GENERIC_DOCKERFILE"
assert_contains "    APP_USER=sqlite \\" "$GENERIC_DOCKERFILE"
assert_contains 'EXPOSE 8080' "$GENERIC_DOCKERFILE"
assert_contains 'CMD ["python", "/opt/generic-sqlite/app.py"]' "$GENERIC_DOCKERFILE"
if grep -Fq 'LITESTREAM_DB_PATH=' "$GENERIC_DOCKERFILE"; then
    echo "Generic Dockerfile must not provide a silent database path" >&2
    exit 1
fi

# Keep a recent full snapshot so a fresh instance does not need to replay a
# long remote history before the application can bind its health-check port.
assert_contains 'snapshot:' "$LITESTREAM_CONFIG"
assert_contains '  interval: 1h' "$LITESTREAM_CONFIG"
assert_contains '  retention: 1h' "$LITESTREAM_CONFIG"
# Retention is enabled through the custom single-object delete fallback; the
# L0 listing check is throttled to reduce requests against capped providers.
assert_contains 'retention:' "$LITESTREAM_CONFIG"
assert_contains '  enabled: true' "$LITESTREAM_CONFIG"
assert_contains 'l0-retention-check-interval: 1h' "$LITESTREAM_CONFIG"

echo 'configuration tests: PASS'
