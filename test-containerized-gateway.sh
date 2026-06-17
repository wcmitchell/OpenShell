#!/usr/bin/env bash

# Test script to run OpenShell gateway IN A CONTAINER with Podman
# This tests the actual Red Hat base image we built

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${OPENSHELL_SERVER_PORT:-18080}"
GATEWAY_NAME="${OPENSHELL_GATEWAY_NAME:-podman-dev}"
STATE_DIR="${ROOT}/.cache/gateway-containerized"
SUPERVISOR_IMAGE="${OPENSHELL_SUPERVISOR_IMAGE:-localhost/openshell/supervisor:dev}"
GATEWAY_IMAGE="${OPENSHELL_GATEWAY_IMAGE:-localhost/openshell/gateway:dev}"
LOG_LEVEL="${OPENSHELL_LOG_LEVEL:-debug}"

# Check prerequisites
if ! command -v podman >/dev/null 2>&1; then
  echo "ERROR: podman CLI is required" >&2
  exit 2
fi

if ! podman info >/dev/null 2>&1; then
  echo "ERROR: podman daemon is not reachable" >&2
  exit 2
fi

# Generate TLS certs (need to do this on host since we need to mount them)
TLS_DIR="${STATE_DIR}/tls"
mkdir -p "${TLS_DIR}"

# Generate certs using native binary (simpler than dealing with container permissions)
GATEWAY_BIN="${ROOT}/target/debug/openshell-gateway"
if [[ ! -f "${TLS_DIR}/jwt/signing.pem" ]]; then
  echo "Generating local gateway credentials..."
  if [[ ! -f "${GATEWAY_BIN}" ]]; then
    echo "ERROR: Gateway binary not found at ${GATEWAY_BIN}" >&2
    echo "Run: mise run build:gateway" >&2
    exit 2
  fi
  "${GATEWAY_BIN}" generate-certs \
    --output-dir "${TLS_DIR}" \
    --server-san "127.0.0.1" \
    --server-san "localhost" \
    --server-san "host.openshell.internal"
fi

# Create gateway config
mkdir -p "${STATE_DIR}"
CONFIG_PATH="${STATE_DIR}/gateway.toml"
cat >"${CONFIG_PATH}" <<EOF
[openshell]
version = 1

[openshell.gateway]
compute_drivers = ["podman"]
disable_tls = true

[openshell.gateway.auth]
allow_unauthenticated_users = true

[openshell.gateway.gateway_jwt]
signing_key_path = "/config/tls/jwt/signing.pem"
public_key_path = "/config/tls/jwt/public.pem"
kid_path = "/config/tls/jwt/kid"
gateway_id = "${GATEWAY_NAME}"
ttl_secs = 3600

[openshell.drivers.podman]
supervisor_image = "${SUPERVISOR_IMAGE}"
image_pull_policy = "missing"
grpc_endpoint = "http://host.containers.internal:${PORT}"
EOF

# Register gateway metadata for CLI
config_home="${XDG_CONFIG_HOME:-${HOME}/.config}"
gateway_dir="${config_home}/openshell/gateways/${GATEWAY_NAME}"
mkdir -p "${gateway_dir}"
cat >"${gateway_dir}/metadata.json" <<EOF
{
  "name": "${GATEWAY_NAME}",
  "gateway_endpoint": "http://127.0.0.1:${PORT}",
  "is_remote": false,
  "gateway_port": ${PORT},
  "auth_mode": "plaintext"
}
EOF

GATEWAY_ENDPOINT="http://127.0.0.1:${PORT}"

echo "Starting containerized Podman gateway..."
echo "  gateway image: ${GATEWAY_IMAGE}"
echo "  gateway name:  ${GATEWAY_NAME}"
echo "  endpoint:      ${GATEWAY_ENDPOINT}"
echo "  state dir:     ${STATE_DIR}"
echo "  supervisor image: ${SUPERVISOR_IMAGE}"
echo
echo "Point the CLI at this gateway with one of:"
echo "  openshell --gateway ${GATEWAY_NAME} status"
echo "  openshell gateway select ${GATEWAY_NAME}"
echo

# Run the gateway container
# Key points:
# - Mount Podman socket so gateway can talk to Podman
# - Mount config and TLS dirs (read-only)
# - Use host network so published ports work
# - Privileged to allow gateway to create containers with capabilities
# - Use in-memory DB (no volume permission issues)
# - Run as image default user (1000:1000)
exec podman run --rm -it \
  --name openshell-gateway-${GATEWAY_NAME} \
  --network host \
  --security-opt label=disable \
  --userns=keep-id \
  --user=$(id -u):$(id -g) \
  -v "${STATE_DIR}/gateway.toml:/config/gateway.toml:ro" \
  -v "${TLS_DIR}:/config/tls:ro" \
  -v /run/user/$(id -u)/podman/podman.sock:/var/run/podman.sock \
  -e OPENSHELL_DRIVERS=podman \
  -e OPENSHELL_PODMAN_SOCKET=/var/run/podman.sock \
  -e OPENSHELL_DB_URL=sqlite::memory: \
  -e OPENSHELL_DISABLE_TLS=true \
  "${GATEWAY_IMAGE}" \
  --config /config/gateway.toml \
  --port "${PORT}" \
  --bind-address "0.0.0.0" \
  --log-level "${LOG_LEVEL}"
