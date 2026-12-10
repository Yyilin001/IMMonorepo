import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


class GatewayExtensionTests(unittest.TestCase):
    def test_retired_or_invalid_topology_options_are_rejected_before_writing_keys(self):
        script = Path(__file__).with_name("prepare_room_actor_configuration.py")
        with tempfile.TemporaryDirectory() as path:
            output = Path(path) / "deployment"
            command = [sys.executable, script, "--output-dir", output,
                       "--host", "core=localhost:7337", "--shards", "rooms"]
            for extra in (
                ["--host", "second-core=localhost:7338"],  # 2 hosts with only 1 shard
                ["--placement-voter", "voter=localhost:7338"],
                ["--user-buckets", "users,users"],
                ["--user-buckets", "users,,users-second"],
                ["--host-shards", "core=rooms,other"],
            ):
                with self.subTest(extra=extra):
                    result = subprocess.run([*command, *extra], capture_output=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(output.exists())

    def test_multi_core_and_multi_shard_generation_and_extension(self):
        script = Path(__file__).with_name("prepare_room_actor_configuration.py")
        with tempfile.TemporaryDirectory() as path:
            root = Path(path)
            auto_dir = root / "multi-auto"
            subprocess.run(
                [
                    sys.executable,
                    script,
                    "--output-dir",
                    auto_dir,
                    "--host",
                    "core-a=core-a:7000",
                    "--host",
                    "core-b=core-b:7000",
                    "--gateway",
                    "gw-a=gw-a:7000",
                    "--caller",
                    "account=account:7001",
                    "--shards",
                    "rooms-00,rooms-01,rooms-02,rooms-03",
                    "--user-buckets",
                    "users-00,users-01",
                    "--policy-partitions",
                    "16",
                ],
                check=True,
                capture_output=True,
            )
            core_a = json.loads((auto_dir / "core-a/configuration.json").read_text())
            core_b = json.loads((auto_dir / "core-b/configuration.json").read_text())
            peers_by_service = {peer["serviceID"]: peer for peer in core_a["peers"]}
            self.assertEqual(peers_by_service["core-a"]["shardIDs"], ["rooms-00", "rooms-01"])
            self.assertEqual(peers_by_service["core-b"]["shardIDs"], ["rooms-02", "rooms-03"])
            owners = core_a["policyPlacement"]["owners"]
            self.assertEqual(len(owners), 2)
            self.assertEqual(
                sorted(p for owner in owners for p in owner["partitions"]),
                list(range(16)),
            )
            self.assertEqual(core_a["policyPlacement"], core_b["policyPlacement"])

            explicit_dir = root / "multi-explicit"
            subprocess.run(
                [
                    sys.executable,
                    script,
                    "--output-dir",
                    explicit_dir,
                    "--host",
                    "core-a=core-a:7000",
                    "--host",
                    "core-b=core-b:7000",
                    "--host-shards",
                    "core-a=rooms-00",
                    "--host-shards",
                    "core-b=rooms-01,rooms-02",
                    "--shards",
                    "rooms-00,rooms-01,rooms-02",
                    "--user-buckets",
                    "users-00,users-01",
                ],
                check=True,
                capture_output=True,
            )
            explicit_doc = json.loads((explicit_dir / "core-a/configuration.json").read_text())
            explicit_peers = {peer["serviceID"]: peer["shardIDs"] for peer in explicit_doc["peers"]}
            self.assertEqual(explicit_peers["core-a"], ["rooms-00"])
            self.assertEqual(explicit_peers["core-b"], ["rooms-01", "rooms-02"])

            expanded_dir = root / "multi-expanded"
            subprocess.run(
                [
                    sys.executable,
                    script,
                    "--extend-from",
                    explicit_dir,
                    "--output-dir",
                    expanded_dir,
                    "--host",
                    "core-a=core-a:7000",
                    "--host",
                    "core-b=core-b:7000",
                    "--gateway",
                    "gw-new=gw-new:7000",
                    "--shards",
                    "rooms-00,rooms-01,rooms-02",
                    "--user-buckets",
                    "users-00,users-01",
                ],
                check=True,
                capture_output=True,
            )
            expanded_doc = json.loads((expanded_dir / "core-a/configuration.json").read_text())
            self.assertEqual(explicit_doc["peers"], expanded_doc["peers"])
            self.assertEqual(explicit_doc["policyPlacement"], expanded_doc["policyPlacement"])
            self.assertEqual(len(expanded_doc["realtimePeers"]), 3)

    def test_extension_preserves_identity_and_refuses_authority_changes(self):
        script = Path(__file__).with_name("prepare_room_actor_configuration.py")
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


if __name__ == "__main__":
    unittest.main()
