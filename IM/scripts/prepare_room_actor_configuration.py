#!/usr/bin/env python3
"""Generate a private local/test Room Actor deployment; never overwrites keys."""
from __future__ import annotations

import argparse
import base64
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import uuid


SHARD_ID_PATTERN = re.compile(r"[A-Za-z0-9_.-]{1,128}")


def command(*args: str) -> bytes:
    result = subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return result.stdout


def node(value: str) -> tuple[str, str, int]:
    try:
        name, endpoint = value.split("=", 1)
        address, port_text = endpoint.rsplit(":", 1)
        port = int(port_text)
    except ValueError as error:
        raise argparse.ArgumentTypeError("expected NAME=DNS:PORT") from error
    if not re.fullmatch(r"[a-z][a-z0-9_-]{0,62}", name):
        raise argparse.ArgumentTypeError("node name must use lowercase letters, digits, _ or -")
    if not re.fullmatch(r"[a-zA-Z0-9.-]{1,253}", address) or not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError("invalid address or port")
    if all(part.isdigit() for part in address.split(".")):
        raise argparse.ArgumentTypeError("Cluster TLS requires a DNS name; use localhost for local processes")
    return name, address, port


def host_shard_assignment(value: str) -> tuple[str, list[str]]:
    try:
        host_name, raw_shards = value.split("=", 1)
    except ValueError as error:
        raise argparse.ArgumentTypeError("expected HOST=SHARD1,SHARD2") from error
    if not re.fullmatch(r"[a-z][a-z0-9_-]{0,62}", host_name):
        raise argparse.ArgumentTypeError("invalid host name in --host-shards")
    items = raw_shards.split(",")
    if not items or any(not SHARD_ID_PATTERN.fullmatch(item) or item.startswith("user:") for item in items):
        raise argparse.ArgumentTypeError("invalid shard list in --host-shards")
    if len(set(items)) != len(items):
        raise argparse.ArgumentTypeError("duplicate shard in --host-shards")
    return host_name, items


def parse_identifier_list(raw: str, *, allow_user_prefix: bool, label: str, parser: argparse.ArgumentParser) -> list[str]:
    values = raw.split(",")
    if not 1 <= len(values) <= 64 or len(set(values)) != len(values):
        parser.error(f"configure 1..64 unique {label} IDs")
    for item in values:
        if not SHARD_ID_PATTERN.fullmatch(item) or (not allow_user_prefix and item.startswith("user:")):
            parser.error(f"invalid {label} ID: {item!r}")
    return values


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
    path.chmod(0o600)


def logical_ids(names, role, seed=None):
    """Freeze benchmark placement without reusing keys or process incarnations."""
    return {name: str(uuid.uuid5(seed, role + ':' + name) if seed else uuid.uuid4())
            for name in sorted(names)}


def distribute_balanced(items: list, bucket_count: int) -> list[list]:
    base, extra = divmod(len(items), bucket_count)
    result = []
    cursor = 0
    for index in range(bucket_count):
        width = base + (1 if index < extra else 0)
        result.append(items[cursor:cursor + width])
        cursor += width
    return result


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core-send-window-requests", type=int, metavar="COUNT",
                        help="maximum message writes shared by all Gateways on each Core")
    parser.add_argument("--core-send-window-bytes", type=int, metavar="BYTES",
                        help="maximum charged bytes shared by all Gateways on each Core")
    parser.add_argument("--actor-threads", type=int, choices=range(1, 65), metavar="1...64",
                        help="Explicit RPC event loops; omitted uses the CPU allocation of each running service")
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--host", action="append", type=node, required=True, dest="hosts")
    parser.add_argument("--host-shards", action="append", type=host_shard_assignment, default=[], dest="host_shards",
                        help="Explicit disjoint shard assignment per Room Core: HOST=SHARD1,SHARD2")
    parser.add_argument("--single-core", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--gateway", action="append", type=node, default=[], dest="gateways",
                        help="Connection-only Gateway for a fixed-Core deployment")
    parser.add_argument("--caller", action="append", type=node, default=[], dest="callers")
    parser.add_argument("--worker-caller", action="append", default=[],
                        help="Caller identity also running authorized room maintenance/safety workers")
    parser.add_argument("--shards", required=True, help="Comma-separated room shard IDs (1..64)")
    parser.add_argument("--user-buckets", default="users-primary", help="Comma-separated user bucket IDs (1..64)")
    parser.add_argument("--mount-root", help="Path of this node's own directory inside its container")
    parser.add_argument("--policy-partitions", type=int, default=16,
                        help="Memory policy owner partition count: power of two (1..4096); default 16")
    parser.add_argument("--policy-endpoint", help="Configured shard alias used for a single policy control endpoint")
    parser.add_argument("--maximum-rooms-per-host", type=int, default=10000,
                        help="Advertised and actual active room capacity of each Host")
    parser.add_argument("--identity-seed", type=uuid.UUID,
                        help="Test-only namespace for repeatable logical Core ID; keys stay fresh")
    parser.add_argument("--extend-from", type=Path, help="Existing private deployment to extend without rotating identities or CA")
    args = parser.parse_args()

    if args.core_send_window_requests is not None and not 1 <= args.core_send_window_requests <= 1_000_000:
        parser.error("invalid Core send window request limit")
    if args.core_send_window_bytes is not None and not 1 <= args.core_send_window_bytes <= 1 << 40:
        parser.error("invalid Core send window byte limit")
    if not 1 <= len(args.hosts) <= 64:
        parser.error("1..64 Room Core hosts are supported")
    if not 128 <= args.maximum_rooms_per_host <= 65536:
        parser.error("maximum rooms must be within 128..65536")

    nodes = args.hosts + args.gateways + args.callers
    shards = parse_identifier_list(args.shards, allow_user_prefix=False, label="room store", parser=parser)
    user_buckets = parse_identifier_list(args.user_buckets, allow_user_prefix=False, label="user bucket", parser=parser)

    if len(args.hosts) > len(shards):
        parser.error("each Room Core host must own at least one disjoint room shard")
    if (len(nodes) > 64 or len({n[0] for n in nodes}) != len(nodes)
            or len({(n[1], n[2]) for n in nodes}) != len(nodes)):
        parser.error("node identities and endpoints must be unique with at most 64 nodes")

    ordered_host_names = [item[0] for item in args.hosts]
    host_names = set(ordered_host_names)

    explicit_host_shards: dict[str, list[str]] = {}
    if args.host_shards:
        assigned_union: set[str] = set()
        for host_name, assigned in args.host_shards:
            if host_name not in host_names or host_name in explicit_host_shards:
                parser.error("--host-shards must name each configured Room Core host at most once")
            if assigned_union & set(assigned):
                parser.error("--host-shards assignments must be pairwise disjoint")
            assigned_union.update(assigned)
            explicit_host_shards[host_name] = assigned
        if set(explicit_host_shards.keys()) != host_names or assigned_union != set(shards):
            parser.error("--host-shards must partition all configured --shards across every --host")

    previous = None
    previous_docs = {}
    previous_root = args.extend_from.resolve() if args.extend_from else None
    if previous_root:
        previous = json.loads((previous_root / "topology.json").read_text())
        if (previous.get("voters") or set(args.hosts) != set(map(tuple, previous["hosts"]))
                or set(args.callers) != set(map(tuple, previous["callers"]))
                or not set(map(tuple, previous.get("gateways", []))).issubset(args.gateways)):
            parser.error("a fixed-Core deployment extension may only add Gateways")
        for name, _, _ in previous["hosts"] + previous.get("gateways", []) + previous["callers"]:
            document = json.loads((previous_root / name / "configuration.json").read_text())
            if document.get("singleCore") is not True or document.get("placementControl") is not None:
                parser.error("extension requires an existing fixed-Core deployment")
            previous_docs[name] = document

    if not set(args.worker_caller).issubset({n[0] for n in args.callers}):
        parser.error("worker-caller must name an explicitly configured caller")

    count = args.policy_partitions
    if count < 1 or count > 4096 or count & (count - 1):
        parser.error("policy partitions must be a power of two (1..4096)")
    if args.policy_endpoint is not None and args.policy_endpoint not in shards:
        parser.error("policy endpoint must be a configured shard alias")

    if previous:
        if shards != previous["shards"] or count != previous["policyPlacement"]["partitionCount"]:
            parser.error("extension must retain the room store list and policy partition count")
        reference_services = next(iter(previous_docs.values()))["services"]
        if any(doc["services"] != reference_services for doc in previous_docs.values()):
            parser.error("existing deployment configurations disagree on trust")
        if any(service.get("userBucketIDs", []) != user_buckets for service in reference_services
               if service["id"] in previous_docs):
            parser.error("extension must retain user buckets")
        if args.policy_endpoint is not None and any(
                owner["endpoint"] != args.policy_endpoint for owner in previous["policyPlacement"]["owners"]):
            parser.error("extension cannot change existing policy endpoints")
        previous_peers_by_service = {
            peer["serviceID"]: peer["shardIDs"]
            for peer in next(iter(previous_docs.values()))["peers"]
        }
        if explicit_host_shards and any(
            set(explicit_host_shards[h]) != set(previous_peers_by_service.get(h, []))
            for h in ordered_host_names
        ):
            parser.error("extension cannot change existing host shard ownership")
        host_shard_map = {h: previous_peers_by_service[h] for h in ordered_host_names}
    elif explicit_host_shards:
        host_shard_map = explicit_host_shards
    else:
        slices = distribute_balanced(shards, len(ordered_host_names))
        host_shard_map = dict(zip(ordered_host_names, slices))

    # An explicit new output directory prevents accidental rotation of a live
    # host's signing identity or modification of an existing private CA.
    root = args.output_dir.resolve()
    if root.exists():
        parser.error("output directory already exists; keep existing identities or choose a new directory")
    os.umask(0o077)
    root.mkdir(parents=True, mode=0o700)
    ca = root / "ca"
    ca.mkdir(mode=0o700)
    if previous_root:
        for filename in ["key.pem", "cert.pem"]:
            shutil.copyfile(previous_root / "ca" / filename, ca / filename)
    else:
        command("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                "-nodes", "-keyout", str(ca / "key.pem"), "-out", str(ca / "cert.pem"),
                "-days", "365", "-subj", "/CN=IM local Room Actor CA",
                "-addext", "basicConstraints=critical,CA:TRUE",
                "-addext", "keyUsage=critical,keyCertSign,cRLSign")

    host_ids = logical_ids(host_names, 'host', args.identity_seed)
    if previous:
        host_ids = previous["hostIDs"]
    services = [service for service in reference_services if service["id"] in {n[0] for n in nodes}] if previous else []
    for name, address, _ in nodes:
        directory = root / name
        directory.mkdir(mode=0o700)
        if name in previous_docs:
            old_services = {service["id"]: service for service in previous_docs[name]["services"]}
            service = old_services[name]
            for filename in ["signing.key", "tls.key", "tls.pem", "ca.pem"]:
                shutil.copyfile(previous_root / name / filename, directory / filename)
            key = (directory / "signing.key").read_bytes()
            if len(key) != 32 or (directory / "ca.pem").read_bytes() != (ca / "cert.pem").read_bytes():
                raise RuntimeError("existing identity assets are inconsistent")
            # Reconstruct the public key without retaining a second private key file.
            der = directory / "signing-verify.der"
            der.write_bytes(bytes.fromhex("302e020100300506032b657004220420") + key)
            try:
                public_der = command("openssl", "pkey", "-inform", "DER", "-in", str(der), "-pubout", "-outform", "DER")
            finally:
                der.unlink()
            if base64.b64encode(public_der[-32:]).decode() != service["publicKeyBase64"]:
                raise RuntimeError("existing signing key does not match trusted identity")
            command("openssl", "verify", "-CAfile", str(ca / "cert.pem"), str(directory / "tls.pem"))
            if command("openssl", "x509", "-in", str(directory / "tls.pem"), "-pubkey", "-noout") != command(
                    "openssl", "pkey", "-in", str(directory / "tls.key"), "-pubout"):
                raise RuntimeError("existing TLS key does not match certificate")
            continue
        command("openssl", "genpkey", "-algorithm", "ED25519", "-out", str(directory / "signing.pem"))
        private_der = command("openssl", "pkey", "-in", str(directory / "signing.pem"), "-outform", "DER")
        public_der = command("openssl", "pkey", "-in", str(directory / "signing.pem"), "-pubout", "-outform", "DER")
        if (len(private_der) != 48 or private_der[:16] != bytes.fromhex("302e020100300506032b657004220420")
                or len(public_der) != 44 or public_der[:12] != bytes.fromhex("302a300506032b6570032100")):
            raise RuntimeError("OpenSSL emitted an unsupported Ed25519 DER encoding")
        (directory / "signing.key").write_bytes(private_der[-32:])
        (directory / "signing.pem").unlink()
        try:
            ipaddress.ip_address(address)
            san = "IP:" + address
        except ValueError:
            san = "DNS:" + address
        extensions = directory / "extensions.cnf"
        extensions.write_text("basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\n"
                              "extendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=" + san + "\n")
        command("openssl", "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                "-nodes", "-keyout", str(directory / "tls.key"), "-out", str(directory / "tls.csr"),
                "-subj", "/CN=" + address)
        command("openssl", "x509", "-req", "-in", str(directory / "tls.csr"),
                "-CA", str(ca / "cert.pem"), "-CAkey", str(ca / "key.pem"), "-set_serial", "0x" + uuid.uuid4().hex,
                "-out", str(directory / "tls.pem"), "-days", "365", "-extfile", str(extensions))
        (directory / "tls.csr").unlink()
        extensions.unlink()
        shutil.copyfile(ca / "cert.pem", directory / "ca.pem")
        permissions = ["userRoomCalls", "roomCoordination", "realtimePublish", "realtimeReceive"]
        if name in host_names or name in args.worker_caller:
            permissions += ["roomMaintenance", "trustedSafety", "specialAccountAudit"]
        permissions += ["policyMutation"]
        if name in host_names:
            permissions += ["policyRegistration"]
        services.append(dict(id=name, publicKeyBase64=base64.b64encode(public_der[-32:]).decode(),
                             permissions=permissions, hostIDs=[host_ids[name]] if name in host_names else [],
                             shardIDs=shards, userBucketIDs=user_buckets, gatewayNodeIDs=[name]))

    peers = [dict(hostID=host_ids[name], serviceID=name, address=address, port=port,
                  shardIDs=host_shard_map[name], maximumRooms=args.maximum_rooms_per_host)
             for name, address, port in args.hosts]
    if previous:
        old_peers = {peer["serviceID"]: peer for peer in next(iter(previous_docs.values()))["peers"]}
        peers = [old_peers.get(peer["serviceID"], peer) for peer in peers]

    realtime_peers = [dict(nodeID=name, serviceID=name, address=address, port=port)
                      for name, address, port in sorted(args.hosts + args.gateways)]
    gateway_names = {peer["nodeID"] for peer in realtime_peers}

    if previous:
        placement = previous["policyPlacement"]
    elif args.policy_endpoint is not None:
        owning_host = next(h for h in ordered_host_names if args.policy_endpoint in host_shard_map[h])
        placement = dict(revision=1, partitionCount=count, owners=[
            dict(hostID=host_ids[owning_host], endpoint=args.policy_endpoint, partitions=list(range(count)))
        ])
    else:
        active_policy_hosts = ordered_host_names[:min(len(ordered_host_names), count)]
        partition_slices = distribute_balanced(list(range(count)), len(active_policy_hosts))
        owners = [
            dict(hostID=host_ids[host_name], endpoint=host_shard_map[host_name][0], partitions=part_slice)
            for host_name, part_slice in zip(active_policy_hosts, partition_slices)
            if part_slice
        ]
        placement = dict(revision=1, partitionCount=count, owners=owners)

    for name, address, port in nodes:
        directory = root / name
        visible = Path(args.mount_root) if args.mount_root else directory
        # Gateway configurations share a realtime roster. Other callers keep
        # a local entry for configuration validation.
        local_realtime_peers = realtime_peers if name in gateway_names else realtime_peers + [
            dict(nodeID=name, serviceID=name, address=address, port=port)]
        document = dict(previous_docs.get(name, {}))
        for obsolete in ("serviceMembershipShard", "trustAdmissionAuthorityServiceID", "trustAdmissionDirectory"):
            document.pop(obsolete, None)
        document.update(dict(name="im-room-actors", address=address,
            port=port, serviceID=name, hostID=host_ids.get(name),
            signingKeyPath=str(visible / "signing.key"), certificatePath=str(visible / "tls.pem"),
            privateKeyPath=str(visible / "tls.key"), trustRootPath=str(visible / "ca.pem"),
            services=services, peers=peers, realtimePeers=local_realtime_peers))
        if name in host_ids:
            if args.core_send_window_requests is not None:
                document["maximumSendWindowRequests"] = args.core_send_window_requests
            if args.core_send_window_bytes is not None:
                document["maximumSendWindowBytes"] = args.core_send_window_bytes
        if args.actor_threads is not None:
            document["threadPoolSize"] = args.actor_threads
        document.update(singleCore=True, policyPlacement=placement)
        write_json(directory / "configuration.json", document)

    write_json(root / "topology.json", dict(hosts=args.hosts, gateways=args.gateways, callers=args.callers,
        shards=shards, hostIDs=host_ids, identitySeed=str(args.identity_seed) if args.identity_seed else None,
        policyPlacement=placement))
    print(f"Created {len(nodes)} local/test node configurations in {root}")
    print("Mount only each process's own node directory; keep the CA private key outside application containers.")


if __name__ == "__main__":
    main()
