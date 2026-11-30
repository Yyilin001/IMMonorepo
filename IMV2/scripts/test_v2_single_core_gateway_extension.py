import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class GatewayExtensionTests(unittest.TestCase):
    def test_retired_topology_options_are_rejected_before_writing_keys(self):
        script = Path(__file__).with_name("prepare_v2_room_actor_configuration.py")
        with tempfile.TemporaryDirectory() as path:
            output = Path(path) / "deployment"
            command = [sys.executable, script, "--output-dir", output,
                       "--host", "core=localhost:7337", "--shards", "rooms"]
            for extra in (["--host", "second-core=localhost:7338"],
                          ["--placement-voter", "voter=localhost:7338"],
                          ["--user-buckets", "users,users-second"]):
                with self.subTest(extra=extra):
                    result = subprocess.run([*command, *extra], capture_output=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(output.exists())

    def test_extension_preserves_identity_and_refuses_authority_changes(self):
        script = Path(__file__).with_name("prepare_v2_room_actor_configuration.py")
        with tempfile.TemporaryDirectory() as path:
            root = Path(path)
            before, after = root / "initial", root / "expanded"
            base = [
                sys.executable,
                script,
                "--single-core",
                "--shards",
                "rooms",
                "--host",
                "room-core=room-core:7000",
                "--gateway",
                "gw-a=gw-a:7000",
            ]
            subprocess.run([*base, "--output-dir", before], check=True, capture_output=True)
            subprocess.run(
                [*base, "--extend-from", before, "--output-dir", after, "--gateway", "gw-b=gw-b:7000"],
                check=True,
                capture_output=True,
            )
            for node in ("room-core", "gw-a"):
                for asset in ("signing.key", "tls.key", "tls.pem", "ca.pem"):
                    self.assertEqual((before / node / asset).read_bytes(), (after / node / asset).read_bytes())
            initial = json.loads((before / "room-core/configuration.json").read_text())
            expanded = json.loads((after / "room-core/configuration.json").read_text())
            for field in ("peers", "policyPlacement", "hostID"):
                self.assertEqual(initial[field], expanded[field])
            self.assertEqual(len(expanded["realtimePeers"]), 3)
            rejected = subprocess.run(
                [*base, "--extend-from", after, "--output-dir", root / "invalid"], check=False, capture_output=True
            )
            self.assertNotEqual(rejected.returncode, 0)
            self.assertFalse((root / "invalid").exists())
