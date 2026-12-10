#!/usr/bin/env python3

import base64
import hashlib
import hmac
import importlib.util
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import uuid


SCRIPT = Path(__file__).with_name("generate_disposable_load_tokens.py")
SPEC = importlib.util.spec_from_file_location("generate_disposable_load_tokens", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC is not None and SPEC.loader is not None
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)


class DisposableLoadTokenGeneratorTests(unittest.TestCase):
    def test_generates_stateless_imst1_tickets_and_optional_hmac_audit_rows(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.tsv"
            credentials = root / "credentials.jsonl"
            database = root / "database.tsv"
            key_file = root / "token-key"
            source.write_text(
                "00000000-0000-0000-0000-000000000001\t"
                "00000000-0000-0000-0000-000000000002\t"
                "00000000-0000-0000-0000-000000000003\t"
                "00000000-0000-0000-0000-000000000004\n",
                encoding="utf-8",
            )
            key = bytes(range(32))
            key_file.write_text(base64.b64encode(key).decode(), encoding="utf-8")
            environment = os.environ | {
                "IM_DISPOSABLE_LOAD_TOKEN_GENERATION": "1",
            }
            subprocess.run([
                str(SCRIPT), "--input", str(source),
                "--credentials-output", str(credentials),
                "--database-output", str(database),
                "--count", "1", "--lifetime-seconds", "3600",
                "--credential-control-version", "7",
                "--token-key-file", str(key_file),
            ], check=True, env=environment)

            credential = json.loads(credentials.read_text(encoding="utf-8"))
            ticket = credential["accessToken"]
            self.assertTrue(ticket.startswith("imst1."))
            self.assertEqual(len(ticket), len("imst1.") + 120)

            claims = MODULE.verify_session_ticket(ticket, key)
            self.assertEqual(claims["userID"], "00000000-0000-0000-0000-000000000001")
            self.assertEqual(claims["deviceID"], "00000000-0000-0000-0000-000000000002")
            self.assertEqual(claims["credentialControlVersion"], 7)
            self.assertEqual(
                claims["expiresAtMicroseconds"] - claims["issuedAtMicroseconds"],
                3600 * 1_000_000,
            )

            database_columns = database.read_text(encoding="utf-8").rstrip().split("\t")
            expected_hmac = hmac.new(
                key, ticket.encode(), hashlib.sha256
            ).hexdigest()
            self.assertEqual(database_columns[0], expected_hmac)
            self.assertNotIn(ticket, database.read_text(encoding="utf-8"))
            self.assertEqual(len(credential["targetRoomIDs"]), 2)
            self.assertEqual(credentials.stat().st_mode & 0o777, 0o600)
            self.assertEqual(database.stat().st_mode & 0o777, 0o600)

    def test_stateless_generation_succeeds_without_database_output(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.tsv"
            credentials = root / "credentials.jsonl"
            source.write_text(
                "00000000-0000-0000-0000-000000000011\t"
                "00000000-0000-0000-0000-000000000012\t"
                "00000000-0000-0000-0000-000000000013\t"
                "00000000-0000-0000-0000-000000000014\n",
                encoding="utf-8",
            )
            key = bytes([0x5A] * 32)
            environment = os.environ | {
                "IM_DISPOSABLE_LOAD_TOKEN_GENERATION": "1",
                "IM_ACCESS_TOKEN_HMAC_KEY_BASE64": base64.b64encode(key).decode(),
            }
            subprocess.run([
                str(SCRIPT), "--input", str(source),
                "--credentials-output", str(credentials),
                "--count", "1", "--lifetime-seconds", "600",
            ], check=True, env=environment)
            credential = json.loads(credentials.read_text(encoding="utf-8"))
            claims = MODULE.verify_session_ticket(credential["accessToken"], key)
            self.assertEqual(claims["userID"], "00000000-0000-0000-0000-000000000011")
            self.assertEqual(claims["deviceID"], "00000000-0000-0000-0000-000000000012")
            self.assertEqual(claims["credentialControlVersion"], 0)

    def test_wire_format_matches_session_ticket_codec_and_rejects_tampering(self):
        key = bytes(range(1, 33))
        user_id = "11223344-5566-7788-99aa-bbccddeeff00"
        device_id = "00ffeedd-ccbb-aa99-8877-665544332211"
        issued_us = 803_315_200_123_456
        expires_us = 803_316_100_123_456
        ticket = MODULE.issue_session_ticket(
            user_id=user_id,
            device_id=device_id,
            issued_at_microseconds=issued_us,
            expires_at_microseconds=expires_us,
            credential_control_version=42,
            key=key,
        )
        raw = base64.urlsafe_b64decode(ticket[len("imst1."):])
        self.assertEqual(len(raw), 90)
        version, flags, u_bytes, d_bytes, i_us, e_us, cv = struct.unpack(">BB16s16sqqq", raw[:58])
        self.assertEqual((version, flags), (1, 0))
        self.assertEqual(uuid.UUID(bytes=u_bytes), uuid.UUID(user_id))
        self.assertEqual(uuid.UUID(bytes=d_bytes), uuid.UUID(device_id))
        self.assertEqual((i_us, e_us, cv), (issued_us, expires_us, 42))
        expected_mac = hmac.new(
            key, b"im-session-ticket-v1\x00" + raw[:58], hashlib.sha256
        ).digest()
        self.assertEqual(raw[58:], expected_mac)

        # Flip one bit in body -> rejected
        tampered_raw = bytearray(raw)
        tampered_raw[10] ^= 0x01
        tampered_ticket = "imst1." + base64.urlsafe_b64encode(bytes(tampered_raw)).decode("ascii")
        with self.assertRaises(ValueError):
            MODULE.verify_session_ticket(tampered_ticket, key)

        # Wrong key -> rejected
        with self.assertRaises(ValueError):
            MODULE.verify_session_ticket(ticket, bytes([0xFF] * 32))

    def test_rejects_duplicate_devices_without_creating_outputs(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "source.tsv"
            row = (
                "00000000-0000-0000-0000-000000000001\t"
                "00000000-0000-0000-0000-000000000002\t"
                "00000000-0000-0000-0000-000000000003\t"
                "00000000-0000-0000-0000-000000000004\n"
            )
            source.write_text(row + row, encoding="utf-8")
            credentials = root / "credentials.jsonl"
            database = root / "database.tsv"
            environment = os.environ | {
                "IM_DISPOSABLE_LOAD_TOKEN_GENERATION": "1",
                "IM_ACCESS_TOKEN_HMAC_KEY_BASE64": base64.b64encode(bytes(32)).decode(),
            }
            result = subprocess.run([
                str(SCRIPT), "--input", str(source),
                "--credentials-output", str(credentials),
                "--database-output", str(database),
                "--count", "2", "--lifetime-seconds", "3600",
            ], env=environment, capture_output=True, text=True)

            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(credentials.exists())
            self.assertFalse(database.exists())
            self.assertNotIn("accessToken", result.stderr)


if __name__ == "__main__":
    unittest.main()
