#!/usr/bin/env bash

# SPDX-FileCopyrightText: Copyright (c) 2025-2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

# Simple test script to run OpenShell gateway with Podman

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${OPENSHELL_SERVER_PORT:-18080}"
GATEWAY_NAME="${OPENSHELL_GATEWAY_NAME:-podman-dev}"
STATE_DIR="${ROOT}/.cache/gateway-podman"
SANDBOX_IMAGE="${OPENSHELL_SANDBOX_IMAGE:-localhost/openshell/supervisor:dev}"
LOG_LEVEL="${OPENSHELL_LOG_LEVEL:-debug}"
GATEWAY_BIN="${ROOT}/target/debug/openshell-gateway"
SUPERVISOR_BIN="${ROOT}/target/x86_64-unknown-linux-musl/release/openshell-sandbox"

# Check prerequisites
if ! command -v podman >/dev/null 2>&1; then
  echo "ERROR: podman CLI is required" >&2
  exit 2
fi

if ! podman info >/dev/null 2>&1; then
  echo "ERROR: podman daemon is not reachable" >&2
  exit 2
fi

# Build gateway if needed
if [[ ! -f "${GATEWAY_BIN}" ]]; then
  echo "Building openshell-gateway..."
  cargo build -p openshell-server --bin openshell-gateway
fi

# Build supervisor if needed
if [[ ! -f "${SUPERVISOR_BIN}" ]]; then
  echo "Building openshell-sandbox..."
  mise x -- cargo zigbuild --release -p openshell-sandbox --bin openshell-sandbox --target x86_64-unknown-linux-musl
fi

# Generate TLS certs
TLS_DIR="${STATE_DIR}/tls"
mkdir -p "${TLS_DIR}"
if [[ ! -f "${TLS_DIR}/jwt/signing.pem" ]]; then
  echo "Generating local gateway credentials..."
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
signing_key_path = "${TLS_DIR}/jwt/signing.pem"
public_key_path = "${TLS_DIR}/jwt/public.pem"
kid_path = "${TLS_DIR}/jwt/kid"
gateway_id = "${GATEWAY_NAME}"
ttl_secs = 3600

[openshell.drivers.podman]
supervisor_image = "${SANDBOX_IMAGE}"
image_pull_policy = "missing"
grpc_endpoint = "http://host.containers.internal:${PORT}"
EOF

# Register gateway metadata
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

echo "Starting standalone Podman gateway..."
echo "  gateway:   ${GATEWAY_NAME}"
echo "  endpoint:  ${GATEWAY_ENDPOINT}"
echo "  state dir: ${STATE_DIR}"
echo "  supervisor image: ${SANDBOX_IMAGE}"
echo
echo "Point the CLI at this gateway with one of:"
echo "  openshell --gateway ${GATEWAY_NAME} status"
echo "  openshell gateway select ${GATEWAY_NAME}"
echo

exec "${GATEWAY_BIN}" \
  --config "${CONFIG_PATH}" \
  --port "${PORT}" \
  --bind-address "0.0.0.0" \
  --log-level "${LOG_LEVEL}" \
  --drivers podman \
  --disable-tls \
  --db-url "sqlite:${STATE_DIR}/gateway.db?mode=rwc"
