#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GENERATED="$ROOT_DIR/IMCore/Sources/IMRealtimeProtocol/Generated"
python3 "$ROOT_DIR/scripts/check_protocol_documentation.py"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
IM_PROTOBUF_OUT="$TMP_DIR/Generated" \
IM_PROTOBUF_PLUGIN_SCRATCH_PATH="$TMP_DIR/protoc-gen-swift-build" \
"$ROOT_DIR/scripts/generate_protobuf.sh"
diff -ru "$TMP_DIR/Generated" "$GENERATED"
echo "protobuf generated check passed."
