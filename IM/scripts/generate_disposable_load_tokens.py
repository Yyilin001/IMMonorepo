#!/usr/bin/env python3
"""Generate short-lived, device-bound stateless access tickets (`imst1.`) for disposable load tests.

Input is a tab-separated file with four columns per row:

    user_uuid<TAB>device_uuid<TAB>first_room_uuid<TAB>second_room_uuid

The credentials output contains signed `imst1.` tickets matching Swift's
`SessionTicketCodec` byte-for-byte and must exist only on the load host with
mode 0600. No database installation step is required because gateway session
authentication verifies stateless tickets without `im.device_access_tokens`.
An optional `--database-output` path writes an HMAC-only audit TSV (mode 0600)
never containing clear tickets.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import struct
import tempfile
import time
import uuid

TOKEN_KEY_ENV = "IM_ACCESS_TOKEN_HMAC_KEY_BASE64"
DISPOSABLE_FENCE_ENV = "IM_DISPOSABLE_LOAD_TOKEN_GENERATION"

WIRE_PREFIX = "imst1."
ENCODED_PAYLOAD_LENGTH = 120
RAW_BYTE_COUNT = 90
BODY_BYTE_COUNT = 58
TICKET_VERSION = 1
TICKET_FLAGS = 0
DOMAIN_SEPARATOR = b"im-session-ticket-v1\x00"
POSTGRES_EPOCH_UNIX_SECONDS = 946_684_800
POSTGRES_MIN_MICROSECONDS = -211_813_488_000_000_000
POSTGRES_MAX_MICROSECONDS_EXCLUSIVE = 9_223_371_331_200_000_000
CANONICAL_BASE64URL_RE = re.compile(r"^[A-Za-z0-9_-]{120}$")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", required=True, type=Path)
    parser.add_argument("--credentials-output", required=True, type=Path)
    parser.add_argument("--database-output", required=False, type=Path)
    parser.add_argument("--count", required=True, type=int)
    parser.add_argument("--lifetime-seconds", required=True, type=int)
    parser.add_argument("--credential-control-version", type=int, default=0)
    parser.add_argument("--token-key-file", type=Path)
    return parser.parse_args()


def load_key(path: Path | None) -> bytes:
    try:
        encoded = path.read_text(encoding="utf-8").strip() if path else os.environ[TOKEN_KEY_ENV]
        key = base64.b64decode(encoded, validate=True)
    except (KeyError, OSError, ValueError) as error:
        source = str(path) if path else TOKEN_KEY_ENV
        raise ValueError(f"{source} must contain valid Base64") from error
    if len(key) < 32:
        raise ValueError(f"{TOKEN_KEY_ENV} must decode to at least 32 bytes")
    return key


def validated_uuid(raw: str) -> str:
    return str(uuid.UUID(raw))


def unix_seconds_to_postgres_microseconds(unix_seconds: int) -> int:
    offset = (unix_seconds - POSTGRES_EPOCH_UNIX_SECONDS) * 1_000_000
    if not (POSTGRES_MIN_MICROSECONDS <= offset < POSTGRES_MAX_MICROSECONDS_EXCLUSIVE):
        raise ValueError("timestamp out of PostgreSQL finite range")
    return offset


def issue_session_ticket(
    *,
    user_id: str,
    device_id: str,
    issued_at_microseconds: int,
    expires_at_microseconds: int,
    credential_control_version: int,
    key: bytes,
) -> str:
    if len(key) < 32:
        raise ValueError("HMAC key must contain at least 32 bytes")
    if not (POSTGRES_MIN_MICROSECONDS <= issued_at_microseconds < POSTGRES_MAX_MICROSECONDS_EXCLUSIVE):
        raise ValueError("issued_at_microseconds out of PostgreSQL finite range")
    if not (POSTGRES_MIN_MICROSECONDS <= expires_at_microseconds < POSTGRES_MAX_MICROSECONDS_EXCLUSIVE):
        raise ValueError("expires_at_microseconds out of PostgreSQL finite range")
    if expires_at_microseconds <= issued_at_microseconds:
        raise ValueError("expires_at_microseconds must exceed issued_at_microseconds")
    if credential_control_version < 0:
        raise ValueError("credential_control_version must be non-negative")

    user_bytes = uuid.UUID(user_id).bytes
    device_bytes = uuid.UUID(device_id).bytes
    body = struct.pack(
        ">BB16s16sqqq",
        TICKET_VERSION,
        TICKET_FLAGS,
        user_bytes,
        device_bytes,
        issued_at_microseconds,
        expires_at_microseconds,
        credential_control_version,
    )
    assert len(body) == BODY_BYTE_COUNT
    mac = hmac.new(key, DOMAIN_SEPARATOR + body, hashlib.sha256).digest()
    raw = body + mac
    assert len(raw) == RAW_BYTE_COUNT
    encoded = base64.urlsafe_b64encode(raw).decode("ascii")
    assert len(encoded) == ENCODED_PAYLOAD_LENGTH and "=" not in encoded
    return WIRE_PREFIX + encoded


def verify_session_ticket(ticket: str, key: bytes) -> dict[str, int | str]:
    if len(key) < 32:
        raise ValueError("HMAC key must contain at least 32 bytes")
    if not ticket.startswith(WIRE_PREFIX):
        raise ValueError("invalid session ticket prefix")
    encoded = ticket[len(WIRE_PREFIX):]
    if not CANONICAL_BASE64URL_RE.match(encoded):
        raise ValueError("non-canonical session ticket base64url payload")
    raw = base64.urlsafe_b64decode(encoded)
    if len(raw) != RAW_BYTE_COUNT:
        raise ValueError("unexpected decoded byte length")
    body, mac = raw[:BODY_BYTE_COUNT], raw[BODY_BYTE_COUNT:]
    expected_mac = hmac.new(key, DOMAIN_SEPARATOR + body, hashlib.sha256).digest()
    if not hmac.compare_digest(mac, expected_mac):
        raise ValueError("invalid session ticket HMAC")
    version, flags, user_bytes, device_bytes, issued_us, expires_us, control_version = struct.unpack(
        ">BB16s16sqqq", body
    )
    if version != TICKET_VERSION or flags != TICKET_FLAGS:
        raise ValueError("unsupported session ticket version or flags")
    if not (POSTGRES_MIN_MICROSECONDS <= issued_us < POSTGRES_MAX_MICROSECONDS_EXCLUSIVE):
        raise ValueError("issued_at_microseconds out of PostgreSQL finite range")
    if not (POSTGRES_MIN_MICROSECONDS <= expires_us < POSTGRES_MAX_MICROSECONDS_EXCLUSIVE):
        raise ValueError("expires_at_microseconds out of PostgreSQL finite range")
    if expires_us <= issued_us or control_version < 0:
        raise ValueError("invalid session ticket claims")
    return {
        "userID": str(uuid.UUID(bytes=user_bytes)),
        "deviceID": str(uuid.UUID(bytes=device_bytes)),
        "issuedAtMicroseconds": issued_us,
        "expiresAtMicroseconds": expires_us,
        "credentialControlVersion": control_version,
    }


def load_rows(path: Path, expected_count: int) -> list[tuple[str, str, str, str]]:
    if expected_count <= 0:
        raise ValueError("count must be positive")
    rows: list[tuple[str, str, str, str]] = []
    devices: set[str] = set()
    with path.open("r", encoding="utf-8") as source:
        for line_number, line in enumerate(source, start=1):
            columns = line.rstrip("\n").split("\t")
            if len(columns) != 4:
                raise ValueError(f"line {line_number} must contain four TSV columns")
            user_id, device_id, first_room_id, second_room_id = map(validated_uuid, columns)
            if first_room_id == second_room_id:
                raise ValueError(f"line {line_number} repeats one target room")
            if device_id in devices:
                raise ValueError(f"line {line_number} repeats one device")
            devices.add(device_id)
            rows.append((user_id, device_id, first_room_id, second_room_id))
    if len(rows) != expected_count:
        raise ValueError(f"expected {expected_count} rows, found {len(rows)}")
    return rows


def temporary_output(destination: Path):
    destination.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, raw_path = tempfile.mkstemp(
        prefix=f".{destination.name}.", dir=destination.parent, text=True
    )
    os.fchmod(descriptor, 0o600)
    return os.fdopen(descriptor, "w", encoding="utf-8"), Path(raw_path)


def generate(args: argparse.Namespace) -> None:
    if os.environ.get(DISPOSABLE_FENCE_ENV) != "1":
        raise ValueError(f"{DISPOSABLE_FENCE_ENV}=1 is required")
    if args.lifetime_seconds < 300 or args.lifetime_seconds > 86_400:
        raise ValueError("lifetime-seconds must be between 300 and 86400")
    if args.credential_control_version < 0:
        raise ValueError("credential-control-version must be non-negative")
    if args.database_output is not None and args.credentials_output == args.database_output:
        raise ValueError("credential and database outputs must differ")
    if args.credentials_output.exists() or (args.database_output is not None and args.database_output.exists()):
        raise ValueError("refusing to overwrite an existing output")

    key = load_key(args.token_key_file)
    rows = load_rows(args.input, args.count)
    issued_at = int(time.time())
    expires_at = issued_at + args.lifetime_seconds
    issued_us = unix_seconds_to_postgres_microseconds(issued_at)
    expires_us = unix_seconds_to_postgres_microseconds(expires_at)

    credentials_file, credentials_temporary = temporary_output(args.credentials_output)
    database_pair = temporary_output(args.database_output) if args.database_output is not None else None
    try:
        with credentials_file:
            database_file = database_pair[0] if database_pair is not None else None
            try:
                for user_id, device_id, first_room_id, second_room_id in rows:
                    ticket = issue_session_ticket(
                        user_id=user_id,
                        device_id=device_id,
                        issued_at_microseconds=issued_us,
                        expires_at_microseconds=expires_us,
                        credential_control_version=args.credential_control_version,
                        key=key,
                    )
                    token_hmac = hmac.new(key, ticket.encode("utf-8"), hashlib.sha256).hexdigest()
                    credentials_file.write(json.dumps({
                        "userID": user_id,
                        "deviceID": device_id,
                        "accessToken": ticket,
                        "accessTokenExpiresAtMilliseconds": expires_at * 1_000,
                        "targetRoomIDs": [first_room_id, second_room_id],
                    }, separators=(",", ":")) + "\n")
                    if database_file is not None:
                        database_file.write(
                            f"{token_hmac}\t{user_id}\t{device_id}\t{issued_at}\t{expires_at}\n"
                        )
            finally:
                if database_file is not None:
                    database_file.close()
        os.replace(credentials_temporary, args.credentials_output)
        os.chmod(args.credentials_output, 0o600)
        if database_pair is not None and args.database_output is not None:
            os.replace(database_pair[1], args.database_output)
            os.chmod(args.database_output, 0o600)
    except BaseException:
        credentials_temporary.unlink(missing_ok=True)
        if database_pair is not None:
            database_pair[1].unlink(missing_ok=True)
        args.credentials_output.unlink(missing_ok=True)
        if args.database_output is not None:
            args.database_output.unlink(missing_ok=True)
        raise


def main() -> int:
    try:
        generate(parse_args())
    except (OSError, ValueError) as error:
        print(f"load-token generation failed: {error}", file=os.sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
