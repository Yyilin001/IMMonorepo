#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GENERATED="$ROOT_DIR/IMV2Core/Sources/IMV2RealtimeProtocol/Generated"
python3 "$ROOT_DIR/scripts/check_v2_protocol_documentation.py"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
V2_PROTOBUF_OUT="$TMP_DIR/Generated" \
V2_PROTOBUF_PLUGIN_SCRATCH_PATH="$TMP_DIR/protoc-gen-swift-build" \
"$ROOT_DIR/scripts/generate_v2_protobuf.sh"
diff -ru "$TMP_DIR/Generated" "$GENERATED"
echo "V2 protobuf generated check passed."
