#!/usr/bin/env python3
"""Run a marked disposable PostgreSQL benchmark with one frozen direct-ring fixture.

The same algorithm binary uses a measurement-only wire45 reference adapter and
current-protocol candidate adapter; production endpoints retain their strict protocols.

This creates new databases only, starts only owned child processes, and retains
all logs/reports and databases by default. No build, shared-service restart or
system tuning is performed. Both revisions use the same Release load generator.
"""
import argparse
from contextlib import ExitStack
import base64
from concurrent.futures import ThreadPoolExecutor
import ctypes
import hashlib
import importlib
import json
import os
import stat
from pathlib import Path
import platform
import resource
import re
import secrets
import shutil
import signal
import socket
import subprocess
import threading
import time
import uuid
import urllib.request
import v2_benchmark_ingress as ingress
from v2_benchmark_external_loaders import CLOCK_BOUND_MS, ExternalLoaders
from v2_benchmark_capacity_10k import (capacity_10k_report, capacity_window_offset,
                                       CONNECTIONS, MESSAGES_PER_SECOND, ROOM_CDC_DRAIN_SQL, WINDOW_SECONDS)
from v2_benchmark_remote_process import (COLIMA_HOST_ENDPOINT, colima_loader_command, endpoint, gateway_metrics,
    hostname, management_endpoint, remote_command, stop_colima_loaders, validate_deployment)
from v2_benchmark_diagnostic_scope import loader_failure_guard_percent


class LoaderFailureReportDrain:
    """Keep owned services alive for peer reports, without accepting a failed run."""

    def __init__(self, seconds):
        if not 1 <= seconds <= 600:
            raise ValueError('loader report drain must be between 1 and 600 seconds')
        self.seconds = seconds
        self.started = None
        self.failed_ordinals = set()
        self.timed_out = False

    def observe(self, codes, now):
        failed = {index for index, code in enumerate(codes) if code not in (None, 0)}
        if failed and self.started is None:
            self.started = now
        self.failed_ordinals.update(failed)
        self.timed_out = (self.started is not None and now >= self.started + self.seconds
                          and any(code is None for code in codes))
        return self.timed_out

    def evidence(self, reported_ordinals, expected):
        missing = sorted(set(range(expected)) - set(reported_ordinals))
        return dict(firstFailureObserved=self.started is not None,
                    failedLoaderOrdinals=sorted(self.failed_ordinals),
                    deadlineSeconds=self.seconds, timedOut=self.timed_out,
                    reportCount=expected-len(missing), missingReportOrdinals=missing,
                    allReportsPresent=not missing,
                    semantics='report collection only; any failed loader still fails quality')

ROOT = Path(__file__).resolve().parents[2]
NODES = 6
PARTS = 12
DEFAULT_LOADER_LOCAL_PORT_BASE = 25_000
LOADER_LOCAL_PORT_SPAN = 10_000
LOADER_LOCAL_PORT_COUNT = ((PARTS + NODES - 1) // NODES) * LOADER_LOCAL_PORT_SPAN


def configure_topology(nodes, loader_partitions, *, automatic_source_ports=False):
    """Explicit simulation topology; legacy six-node runs keep their defaults."""
    global NODES, PARTS, LOADER_LOCAL_PORT_COUNT
    if nodes not in (1, 2, 4, 6, 8) or not nodes <= loader_partitions <= 16 or loader_partitions % nodes:
        raise ValueError('nodes must be 1/2/4/6/8 and evenly divide 1...16 loader partitions')
    count = (loader_partitions // nodes) * LOADER_LOCAL_PORT_SPAN
    if not automatic_source_ports and count > 64_512:
        raise ValueError('loader source ranges exceed the available TCP ports; use fewer partitions')
    NODES, PARTS, LOADER_LOCAL_PORT_COUNT = nodes, loader_partitions, count

def current_candidate_wire_version():
    source = (ROOT / 'IMV2Server/Sources/IMV2ServerGateway/Generated/IMV2ProtocolVersion.swift').read_text()
    match = re.search(r'current: UInt32 = (\d+)', source)
    if match is None:
        raise ValueError('generated server protocol version is missing')
    return int(match.group(1))

CANDIDATE_WIRE_VERSION = current_candidate_wire_version()


def app_canary_enabled(args):
    return any(getattr(args, flag, False) for flag in
        ('app_outbox_canary', 'app_multi_device_canary', 'app_room_progress_canary'))


def app_canary_selection(args):
    choices = [('app_outbox_canary', 'v2_app_outbox_canary', 'app-outbox-canary.json'),
               ('app_multi_device_canary', 'v2_app_multi_device_canary', 'app-multi-device-canary.json'),
               ('app_room_progress_canary', 'v2_app_room_progress_canary', 'app-room-progress-canary.json')]
    selected = [choice for choice in choices if getattr(args, choice[0], False)]
    if len(selected) != 1: raise ValueError('exactly one App canary mode is required')
    return selected[0]


def run_app_canary(args, directory, query, gateway_crash=None):
    flag, module, _ = app_canary_selection(args)
    runner = importlib.import_module(module).run_canary
    if flag == 'app_room_progress_canary':
        return runner(args, directory, query, gateway_crash=gateway_crash)
    return runner(args, directory) if flag == 'app_multi_device_canary' else runner(args, directory, query)


def preflight_app_canary(args, manifest):
    _, module, _ = app_canary_selection(args)
    importlib.import_module(module).preflight(args, manifest)


def settle_app_cleanup_result(result, *, postgres_passed):
    result['ownedPostgresCleanupPending'] = False
    result['ownedPostgresCleanupPassed'] = postgres_passed
    result['fixtureCleanupPassed'] = (result.get('appFixtureCleanupPassed') is True
        and result.get('ownedServicesCleanupPassed') is True and postgres_passed)
    result['qualityPassed'] = result.get('productQualityPassed') is True and result['fixtureCleanupPassed']


def sample_host_resources(previous=None):
    """Read host-wide pressure separately from the benchmark's owned processes."""
    sample = dict(time=time.time(), cpuCount=os.cpu_count(), loadAverage=list(os.getloadavg()))
    if platform.system() == 'Linux':
        sample['resourceScope'] = 'linux_procfs'
        counters = ('user', 'nice', 'system', 'idle', 'ioWait', 'interrupt', 'softInterrupt', 'steal')
        try:
            row = Path('/proc/stat').read_text().splitlines()[0].split()
            if row[0] != 'cpu' or len(row) < len(counters) + 1:
                raise ValueError('aggregate CPU counters unavailable')
            # Guest counters are already included in user/nice.
            sample['cpuTicks'] = dict(zip(counters, map(int, row[1:len(counters) + 1])))
            old = (previous or {}).get('cpuTicks', {})
            if all(key in old for key in counters):
                deltas = {key: value - old[key] for key, value in sample['cpuTicks'].items()}
                total = sum(deltas.values())
                if total > 0 and min(deltas.values()) >= 0:
                    sample['cpuPercent'] = {key: 100 * value / total for key, value in deltas.items()}
                    sample['cpuIntervalStartedAt'] = previous['time']
        except (OSError, ValueError, IndexError) as error:
            sample['cpuError'] = type(error).__name__
        for key, path in (('memory', '/proc/meminfo'), ('networkBuffers', '/proc/net/sockstat'),
                          ('fileHandles', '/proc/sys/fs/file-nr')):
            try:
                sample[key] = dict(returnCode=0, output=Path(path).read_text().strip())
            except OSError as error:
                sample[key] = dict(error=type(error).__name__)
        return sample
    if platform.system() != 'Darwin':
        sample['status'] = 'unsupported_host_platform'
        return sample
    for name, command in (
        ('virtualMemory', ['vm_stat']),
        ('swapUsage', ['sysctl', '-n', 'vm.swapusage']),
        ('memoryPressureLevel', ['sysctl', '-n', 'kern.memorystatus_vm_pressure_level']),
        ('networkBuffers', ['netstat', '-m']),
        ('fileHandles', ['sysctl', 'kern.num_files', 'kern.maxfiles', 'kern.maxfilesperproc']),
    ):
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=2)
            sample[name] = dict(returnCode=result.returncode, output=result.stdout.strip())
        except (OSError, subprocess.TimeoutExpired) as error:
            sample[name] = dict(error=type(error).__name__)
    try:
        if not hasattr(sample_host_resources, '_mach'):
            mach = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
            mach.mach_host_self.restype = ctypes.c_uint
            mach.host_statistics.argtypes = [ctypes.c_uint, ctypes.c_int,
                                             ctypes.POINTER(ctypes.c_uint), ctypes.POINTER(ctypes.c_uint)]
            mach.host_statistics.restype = ctypes.c_int
            sample_host_resources._mach = (mach, mach.mach_host_self())
        mach, host = sample_host_resources._mach
        ticks, count = (ctypes.c_uint * 4)(), ctypes.c_uint(4)
        status = mach.host_statistics(host, 3, ticks, ctypes.byref(count))  # HOST_CPU_LOAD_INFO
        if status != 0 or count.value != 4:
            sample['cpuError'] = dict(returnCode=status, count=count.value)
        else:
            sample['cpuTicks'] = dict(zip(('user', 'system', 'idle', 'nice'), ticks))
            if previous and 'cpuTicks' in previous:
                deltas = {key: (value-previous['cpuTicks'][key]) % (1 << 32)
                          for key, value in sample['cpuTicks'].items()}
                total = sum(deltas.values())
                if total:
                    sample['cpuPercent'] = {key: 100*value/total for key, value in deltas.items()}
                    sample['cpuIntervalStartedAt'] = previous['time']
    except (OSError, AttributeError) as error:
        sample['cpuError'] = type(error).__name__
    return sample


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run_command(args, log, env=None):
    with log.open('ab') as stream:
        subprocess.run(args, check=True, stdout=stream, stderr=stream, env=env)


def private_json(path, body):
    with path.open('x') as stream:
        os.fchmod(stream.fileno(), 0o600)
        json.dump(body, stream, indent=2)
        stream.write('\n')


def private_json_snapshot(path, body):
    """Atomically replace one progress snapshot in the owned evidence directory.

    Unique immutable artifacts continue to use private_json(create-only).
    This synchronous writer keeps at most one bounded same-directory temporary;
    it does not reset any caller deadline or promise crash-durable SQL evidence.
    """
    data = (json.dumps(body, indent=2) + '\n').encode('utf-8')
    if len(data) > 32 * 1024 * 1024:
        raise RuntimeError('snapshot_size_bound')
    if path.is_symlink():
        raise RuntimeError('snapshot_target_invalid')
    if path.exists():
        info = path.stat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise RuntimeError('snapshot_target_invalid')
    temporary = path.with_name(path.name + '.snapshot.tmp')
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(descriptor, 'wb') as stream:
            os.fchmod(stream.fileno(), 0o600)
            stream.write(data)
            stream.flush()
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def verify_fixture(path):
    manifest = json.loads((path/'manifest.json').read_text())
    if manifest['topology'] not in ('direct-ring', 'direct-ring-with-hot-group') or manifest['targetsPerConnection'] != 2:
        raise ValueError('requires a two-target fixture from the direct-ring generator')
    if manifest['topology'] == 'direct-ring-with-hot-group':
        group = manifest['hotGroup']
        uuid.UUID(group['roomID'])
        if type(group['members']) is not int or not 33 <= group['members'] <= manifest['users']:
            raise ValueError('invalid hot-group member count')
    for name, digest in manifest['filesSHA256'].items():
        if sha(path/name) != digest:
            raise ValueError(f'fixture hash mismatch: {name}')
    return manifest


def candidate_message_write_socket(args):
    if getattr(args, 'candidate_message_write_transport', 'tcp') == 'tcp':
        return None
    if args.kind != 'candidate' or args.shared_postgres:
        raise ValueError('Unix message writes require an owned candidate-only PostgreSQL cluster')
    return owned_postgres_socket_path(args)


def owned_postgres_socket_path(args):
    path = args.output_dir / 'pg-socket' / f'.s.PGSQL.{args.pg_port}'
    if len(str(path).encode('utf-8')) > 103:
        raise ValueError('owned PostgreSQL Unix socket path exceeds 103 bytes')
    return path


def postgres_evidence_environment(args, **settings):
    environment = dict(os.environ, PGHOST=args.pg_host, PGPORT=str(args.pg_port), PGUSER=args.pg_user, **settings)
    if (getattr(args, 'pg_connectivity_diagnostics', False) or getattr(args, 'prepared_durable_send', False)
            or (getattr(args, 'volatile_send_benchmark', False) and not getattr(args, 'shared_postgres', False))):
        environment['PGHOST'] = str(owned_postgres_socket_path(args).parent)
        environment.pop('PGHOSTADDR', None)
        environment.pop('PGSERVICE', None)
    return environment


def external_address(args):
    target = getattr(args, 'external_loaders', None)
    return target[2] if target else None


def client_listener(args, name):
    return external_address(args) or management_endpoint(args, name)


def gateway_env(args, kind, database, index, actors, manifest, *, node_name=None):
    values = {}
    defaults_checkout = args.baseline_checkout or ROOT
    for line in (defaults_checkout/'IMV2Server/.env.example').read_text().splitlines():
        if line.startswith('IM_V2_') and '=' in line:
            key, value = line.split('=', 1)
            values[key] = value
    node_name = node_name or f'gateway-{index}'
    actor = actors/node_name
    public_tls = actors/'public-ingress' if ingress.enabled(args) else actor
    connections_per_gateway = max(20_000, (manifest.get('users', 0) + NODES - 1) // NODES)
    database_host = json.loads(args.server_deployment.read_text())['postgresHost'] if getattr(args, 'server_deployment', None) else args.pg_host
    values.update(
        IM_V2_DATABASE_URL=f'postgresql://{args.pg_user}@{database_host}:{args.pg_port}/{database}?sslmode=disable',
        IM_V2_TLS_HOST=('0.0.0.0' if getattr(args, 'server_deployment', None) else
                        external_address(args) if external_address(args) and node_name.startswith('gateway-') else '127.0.0.1'),
        IM_V2_TLS_PORT=str(args.gateway_port+index),
        IM_V2_TLS_CERTIFICATE_CHAIN_PATH=str(public_tls/'tls.pem'), IM_V2_TLS_PRIVATE_KEY_PATH=str(public_tls/'tls.key'),
        IM_V2_ACCESS_TOKEN_HMAC_KEY_BASE64=(args.fixture/'access-token-hmac-key.base64').read_text().strip(),
        IM_V2_GROUP_INVITE_TOKEN_HMAC_KEY_BASE64=base64.b64encode(bytes([7])*32).decode(),
        IM_V2_GATEWAY_NODE_ID=node_name, IM_V2_USER_SHARD_BUCKET=manifest['userBucket'],
        IM_V2_DIRECT_ROOM_SHARD_ID=manifest['shardID'],
        IM_V2_GROUP_ROOM_SHARD_ID=manifest['shardID'], IM_V2_CAPACITY_PROFILE_ID=manifest['capacityProfileID'],
        IM_V2_MAX_COMMANDS_PER_WINDOW=str(manifest['commandWindowLimit']), IM_V2_CONTENT_REVIEW_MODE='disabled',
        IM_V2_METRICS_HOST='127.0.0.1', IM_V2_METRICS_PORT=str(args.metrics_port+index),
        IM_V2_MAX_CONNECTIONS=str(connections_per_gateway),
        IM_V2_RATE_LIMIT_MAX_TRACKED_IDENTITIES=str(2 * connections_per_gateway),
        IM_V2_FOREGROUND_WRITE_DATABASE_WORK_LIMIT='5', IM_V2_INTERACTIVE_READ_DATABASE_WORK_LIMIT='3',
        IM_V2_SYNC_DATABASE_WORK_LIMIT='3', IM_V2_DATABASE_EVENT_LOOP_THREADS='1',
        IM_V2_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP='11', IM_V2_DATABASE_MAX_TOTAL_CONNECTIONS='100',
        IM_V2_DATABASE_WORKLOAD_POOL_ISOLATION_ENABLED='false',
        IM_V2_FOREGROUND_WRITE_DATABASE_WORK_MAX_QUEUED='1152', IM_V2_INTERACTIVE_READ_DATABASE_WORK_MAX_QUEUED='384',
        IM_V2_SYNC_DATABASE_WORK_MAX_QUEUED='1536', IM_V2_DATABASE_WORK_ADMISSION_TIMEOUT_MS='5000',
        IM_V2_LISTEN_BACKLOG='4096', IM_V2_ACCEPT_BATCH_SIZE='256', IM_V2_GATEWAY_REPLICA_COUNT=str(NODES),
        IMV2_ROOM_ACTOR_CONFIGURATION_FILE=str(actor/f'{kind}.json'),
        IM_V2_IDLE_TIMEOUT_MS='600000', IM_V2_LOG_LEVEL=getattr(args, 'server_log_level', None) or ('notice' if app_canary_enabled(args) else 'warning'))
    if kind == 'candidate':
        tcp_loops = getattr(args, 'candidate_tcp_event_loop_threads', None)
        if tcp_loops is not None: values['IM_V2_TCP_EVENT_LOOP_THREADS'] = str(tcp_loops)
        else: values.pop('IM_V2_TCP_EVENT_LOOP_THREADS', None)
        if getattr(args, 'candidate_heartbeat_diagnostics', False):
            values['IM_V2_GATEWAY_HEARTBEAT_DIAGNOSTICS'] = 'true'
        if getattr(args, 'candidate_coverage_diagnostics', False):
            values['IM_V2_GATEWAY_COVERAGE_DIAGNOSTICS'] = 'true'
        values['IM_V2_MESSAGE_SEND_MAX_IN_FLIGHT_PER_CONNECTION'] = str(getattr(args, 'candidate_message_send_inflight_per_connection', 4))
        values['IM_V2_SEND_PATH_TRACE_MODE'] = getattr(args, 'candidate_send_path_trace_mode', 'off')
        if getattr(args, 'candidate_actor_binary_invocations', 'enabled') != 'enabled':
            raise ValueError('candidate Actor transport requires binary invocations')
        values['IM_V2_ACTOR_BINARY_INVOCATIONS_ENABLED'] = 'true'
        values['IM_V2_MESSAGE_WRITE_PREPARED_QUERIES_ENABLED'] = 'true' if getattr(args, 'candidate_message_write_prepared_queries', 'enabled') == 'enabled' else 'false'
        values['IM_V2_DATABASE_MESSAGE_WRITE_PIPELINE_DEPTH'] = str(getattr(args, 'candidate_message_write_pipeline_depth', 2))
        socket = candidate_message_write_socket(args)
        values.pop('IM_V2_DATABASE_MESSAGE_WRITE_UNIX_SOCKETS_JSON', None)
        if socket is not None:
            values['IM_V2_DATABASE_MESSAGE_WRITE_UNIX_SOCKETS_JSON'] = json.dumps({values['IM_V2_DATABASE_URL']: str(socket)})
        # Keep non-message workload roles fixed; the dedicated policy pool can vary independently.
        node_message_connections = getattr(args, 'candidate_message_write_connections', 8)
        loops = getattr(args, 'candidate_event_loop_threads', 4)
        message_connections = node_message_connections // loops
        sync_connections = getattr(args, 'candidate_sync_connections', 1)
        values.update(IM_V2_DATABASE_POLICY_CONTROL_CONNECTIONS_PER_EVENT_LOOP=str(getattr(args, 'candidate_policy_control_connections', 4)),
                      IM_V2_DATABASE_EVENT_LOOP_THREADS=str(loops),
                      IM_V2_DATABASE_NON_MESSAGE_POOL_EVENT_LOOP_THREADS='1',
                      IM_V2_DATABASE_WORKLOAD_POOL_ISOLATION_ENABLED='true',
                      IM_V2_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP=str(message_connections),
                      IM_V2_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP=str(8 + message_connections + sync_connections),
                      IM_V2_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP='4',
                      IM_V2_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP=str(sync_connections),
                      IM_V2_DATABASE_DELIVERY_CONNECTIONS_PER_EVENT_LOOP='1',
                      IM_V2_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP='2',
                      IM_V2_DATABASE_MAINTENANCE_CONNECTIONS_PER_EVENT_LOOP='1',
                      IM_V2_INTERACTIVE_READ_DATABASE_WORK_LIMIT='2',
                      IM_V2_SYNC_DATABASE_WORK_LIMIT=str(sync_connections),
                      IM_V2_USER_PROJECTION_CONCURRENCY='1')
    else:
        values.pop('IM_V2_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP', None)
        values.update(IM_V2_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP='4',
                      IM_V2_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP='1')
    if kind == 'baseline':
        values.update(IM_V2_GROUP_WAKE_NATS_URL=f'nats://localhost:{args.nats_port}',
                      IM_V2_GROUP_WAKE_NATS_SUBJECT_PREFIX='imv2.actor.baseline',
                      IM_V2_GROUP_WAKE_ROUTING_KEY_BASE64=base64.b64encode(bytes([9])*32).decode())
    if app_canary_enabled(args):
        values.update(IM_V2_TLS_CERTIFICATE_CHAIN_PATH=str(args.app_tls_certificate),
                      IM_V2_TLS_PRIVATE_KEY_PATH=str(args.app_tls_key))
    inherited = {k:v for k,v in os.environ.items() if not k.startswith(('IM_V2_', 'IMV2_ROOM_'))}
    return dict(inherited, **values)



def account_env(args, kind, database, actors, manifest):
    # Match the checked-in native acceptance harness's literal Account policy.
    text=(ROOT/'IMV2/docker-compose.local-account.yml').read_text()
    block=re.split(r'\n  [a-z][\w-]*:\n',text.split('\n  account:\n',1)[1],maxsplit=1)[0]
    values=gateway_env(args,kind,database,0,actors,manifest)
    for key,raw in re.findall(r'^      (IM_V2_[A-Z0-9_]+): (.+)$',block,re.M):
        if any(part in key for part in ('LOCAL_MEDIA','DATABASE','SHARD','SECRET','HMAC_KEY','ENVELOPE_KEY','CAPACITY','MAX_COMMANDS')):
            continue
        values[key]=raw.strip('"\'')
    for key in ('CREDENTIAL_REPLAY_ENVELOPE_KEY','PUSH_ENDPOINT_ENVELOPE_KEY',
                'ACCOUNT_EDGE_AUTHORIZATION_SECRET','ACCOUNT_CLIENT_RATE_LIMIT_HMAC_KEY','ACCOUNT_ASSERTION_HMAC_KEY'):
        values['IM_V2_'+key+'_BASE64']=base64.b64encode(secrets.token_bytes(32)).decode()
    values.update(IM_V2_DATABASE_EVENT_LOOP_THREADS='1',
                  IM_V2_DATABASE_NON_MESSAGE_POOL_EVENT_LOOP_THREADS='1',
                  IMV2_ROOM_ACTOR_CONFIGURATION_FILE=str(actors/'account'/f'{kind}.json'),
                  IM_V2_DATABASE_MAX_CONNECTIONS_PER_EVENT_LOOP='8',
                  IM_V2_ACCOUNT_LISTEN_HOST='127.0.0.1',IM_V2_ACCOUNT_LISTEN_PORT=str(args.account_port),
                  IM_V2_ACCOUNT_CLIENT_RATE_LIMIT_MAX_REQUESTS='10000000',IM_V2_MAX_USER_SHARD_STORES='1')
    values.pop('IM_V2_DATABASE_MESSAGE_WRITE_CONNECTIONS_PER_EVENT_LOOP', None)
    if kind == 'candidate':
        # The gateway's sync budget does not change the Account pool.
        values.update(IM_V2_DATABASE_SYNC_CONNECTIONS_PER_EVENT_LOOP='1', IM_V2_SYNC_DATABASE_WORK_LIMIT='1')
    values.update(IM_V2_DATABASE_WORKLOAD_POOL_ISOLATION_ENABLED='false',
                  IM_V2_DATABASE_FOREGROUND_CONNECTIONS_PER_EVENT_LOOP='4',
                  IM_V2_DATABASE_PROJECTION_CONNECTIONS_PER_EVENT_LOOP='1')
    database_url=values['IM_V2_DATABASE_URL']
    values['IM_V2_ROOM_SHARD_STORES_JSON']=json.dumps([dict(shard_id=manifest['shardID'],database_url=database_url,schema='im_v2')])
    values['IM_V2_USER_SHARD_STORES_JSON']=json.dumps([dict(bucket=manifest['userBucket'],database_url=database_url,schema='im_v2')])
    return values


def select_paired_senders(lines, requested_rooms, partitions):
    """Preserve the verified fixture's user-room pairings and every connection."""
    rows = [json.loads(line) for line in lines]
    try:
        targets = [str(uuid.UUID(row['targetRoomIDs'][0])) for row in rows]
        users = {uuid.UUID(row['userID']) for row in rows}
    except (ValueError, TypeError, KeyError, IndexError) as error:
        raise ValueError('invalid paired credential or foreground room') from error
    counts = {}
    for target in targets:
        counts[target] = counts.get(target, 0) + 1
    if len(users) != len(rows) or any(n != 2 for n in counts.values()):
        raise ValueError('paired foreground rooms require exactly two distinct fixture users')
    if not 1 <= requested_rooms <= len(counts) or not 1 <= partitions <= len(rows):
        raise ValueError('active room count or loader partition count exceeds the paired fixture')
    selected = set(sorted(counts)[:requested_rooms])
    for row, target in zip(rows, targets):
        row['benchmarkSendEligible'] = target in selected
    if not all(any(r['benchmarkSendEligible'] for r in rows[i::partitions]) for i in range(partitions)):
        raise ValueError('too few active pairs for every load partition to drive its assigned rate')
    return [json.dumps(row, separators=(',', ':')) + '\n' for row in rows], dict(
        online=len(rows), eligibleSenders=2 * len(selected), activeRooms=len(selected), fixtureRooms=len(counts))


def prepare(args, manifest):
    actors = args.output_dir/f'actors{NODES}'
    command = ['python3',str(ROOT/'IMV2/scripts/prepare_v2_room_actor_configuration.py'),
               '--output-dir',str(actors),'--shards',manifest['shardID'],'--user-buckets',manifest['userBucket'],
               '--maximum-rooms-per-host',str(getattr(args, 'maximum_rooms_per_host', None)
                   or 62_500),
               '--caller',f'account={hostname(args, "account")}:{args.actor_port+NODES}']
    if getattr(args, 'actor_identity_seed', None):
        command += ['--identity-seed', args.actor_identity_seed]
    # Exercise the redesigned candidate through the real local benchmark
    # entrypoint. Baseline files below retain their original authorization.
    command += ['--policy-partitions', '16']
    node_names = [f'gateway-{index}' for index in range(NODES)]
    dedicated_core = getattr(args, 'dedicated_room_core', False)
    if dedicated_core:
        command += ['--host', f'room-core={hostname(args, "room-core")}:{args.actor_port+NODES+1}']
    for index, name in enumerate(node_names):
        role = '--host' if index == 0 and not dedicated_core else '--gateway'
        command += [role, f'{name}={hostname(args, name)}:{args.actor_port+index}']
    run_command(command, args.output_dir/'prepare.log')
    ingress.prepare(args, actors)
    if getattr(args, 'colima_loaders', None):
        ingress.create_server_certificate(actors, actors/'loader-https', COLIMA_HOST_ENDPOINT)
    elif external_address(args):
        ingress.create_server_certificate(actors, actors/'loader-https', external_address(args))
    if dedicated_core:
        node_names.append('room-core')
    for name in node_names+['account']:
        node = actors/name
        config = json.loads((node/'configuration.json').read_text())
        private_json(node/'candidate.json',config)
        # Frozen binaries cannot decode new policy/realtime permissions.
        config.setdefault('threadPoolSize', 2)
        config.pop('policyPlacement', None)
        for service in config['services']:
            service['permissions'] = [x for x in service['permissions']
                                      if not x.startswith(('realtime', 'policy', 'placement'))]
        private_json(node/'baseline.json',config)
    parts = [[] for _ in range(PARTS)]
    lines = (args.fixture/'credentials.jsonl').read_text().splitlines(True)
    if len(lines) != manifest['users']:
        raise ValueError('fixture credential cardinality mismatch')
    requested_rooms = getattr(args, 'volatile_active_rooms', None)
    if requested_rooms is not None:
        if not getattr(args, 'volatile_send_benchmark', False):
            raise ValueError('volatile-active-rooms requires the prepared volatile benchmark')
        lines, working_set = select_paired_senders(lines, requested_rooms, PARTS)
        private_json(args.output_dir/'working-set.json', working_set)
    for index, line in enumerate(lines):
        parts[index % PARTS].append(line)
    for index, part in enumerate(parts):
        path = args.output_dir/f'part-{index}.jsonl'
        with path.open('x') as stream:
            os.fchmod(stream.fileno(),0o600)
            stream.write(''.join(part))
    return actors, [len(p) for p in parts]


def verify_candidate_authorization_mode(args, kind, query):
    mode = 'legacy' if kind == 'baseline' else getattr(args, 'candidate_authorization_mode', 'memory')
    if kind == 'baseline':
        return dict(mode=mode, memoryDeploymentChecked=False)
    if mode != 'memory':
        raise ValueError('candidate requires memory policy owners')
    observed = json.loads(query("SELECT json_build_object('activeDeployments',count(*),"
        "'revision',max(revision)) FROM im_v2.policy_owner_deployment WHERE deployment_id='active'"))
    if observed.get('activeDeployments') != 1 or observed.get('revision') != 1:
        raise RuntimeError('candidate_memory_policy_deployment_not_active')
    return dict(mode=mode, memoryDeploymentChecked=True, **observed)


def required_benchmark_binaries(args):
    if args.kind != 'candidate' and any(value is None for value in
        (args.baseline_checkout, args.baseline_binary, args.baseline_account_binary)):
        raise ValueError('baseline/both requires baseline checkout, gateway binary and account binary')
    binaries = [args.candidate_binary, args.candidate_account_binary, args.loader_binary]
    if args.kind != 'candidate':
        binaries += [args.baseline_binary, args.baseline_account_binary]
    return binaries


def seed(args, kind, database, directory, manifest):
    pg_env = dict(os.environ, PGHOST=args.pg_host, PGPORT=str(args.pg_port), PGUSER=args.pg_user)
    log = directory/'seed.log'
    # createdb fails if the name exists; never reuse or truncate an existing DB.
    run_command(['createdb', database],log,pg_env)
    checkout = args.baseline_checkout if kind == 'baseline' else ROOT
    psql = ['psql','-X','-v','ON_ERROR_STOP=1','-d',database]
    run_command(psql+['-f',str(checkout/'IMV2/sql/schema.sql')],log,pg_env)
    if kind == 'candidate':
        # Runtime's durable source identity/control capture is installed before
        # fixture writes. Baseline uses its frozen schema and identical inputs.
        run_command(['bash',str(checkout/'IMV2/scripts/install_v2_realtime_journal.sh'),
                     '--','-d',database],log,pg_env)
        run_command(psql+['-f',str(checkout/'IMV2/sql/room-dispatch-cdc.sql')],log,pg_env)
    fid = str(uuid.UUID(manifest['fixtureID']))
    run_command(psql+['-c',f"CREATE TABLE public.imv2_disposable_fixture_guard(fixture_id uuid PRIMARY KEY); INSERT INTO public.imv2_disposable_fixture_guard VALUES ('{fid}');"],log,pg_env)
    if getattr(args, 'volatile_send_benchmark', False):
        run_command(psql+['-c', 'CREATE ROLE imv2_volatile_sink NOLOGIN; CREATE EXTENSION pg_stat_statements; CREATE TABLE public.imv2_volatile_send_benchmark AS TABLE public.imv2_disposable_fixture_guard'],log,pg_env)
    for name in ('common.sql','auth-control.sql','control.sql','owner.sql'):
        run_command(psql+['-f',str(args.fixture/name)],log,pg_env)
    run_command(psql+['-c','ANALYZE'],log,pg_env)


def connection_coverage_proof(report):
    if report.get('benchmarkWireVersion') != CANDIDATE_WIRE_VERSION or report.get('coverageProofRequired') is not True:
        return False
    snapshots = report.get('connectionCoverageSnapshots', [])
    requested = report.get('requestedConnections')
    if type(requested) is not int or requested <= 0 or len(snapshots) != requested:
        return False
    indices = [item.get('connectionIndex') for item in snapshots]
    physical_ids = [item.get('physicalConnectionID') for item in snapshots]
    if len(set(indices)) != requested or len(set(physical_ids)) != requested or not all(physical_ids):
        return False
    active_rooms = {item.get('connectionIndex'): item.get('roomID')
                    for item in report.get('roomCursorSnapshots', []) if item.get('activeForeground') is True}
    for item in snapshots:
        if item.get('wireVersion') != CANDIDATE_WIRE_VERSION or item.get('passed') is not True:
            return False
        scopes = item.get('requestedScopes', [])
        expected = {'account', 'room'} if item['connectionIndex'] in active_rooms else {'account'}
        if len(scopes) != len(expected) or {scope.get('scope') for scope in scopes} != expected:
            return False
        for scope in scopes:
            if (not scope.get('scopeID') or scope.get('state') != 'ready'
                    or type(scope.get('scopeGeneration')) is not int or scope['scopeGeneration'] <= 0
                    or type(scope.get('revision')) is not int or scope['revision'] <= 0
                    or type(scope.get('highWatermark')) is not int or scope['highWatermark'] < 0
                    or type(scope.get('appliedCursor')) is not int
                    or scope['appliedCursor'] < scope['highWatermark'] or scope.get('passed') is not True):
                return False
            if scope['scope'] == 'room' and scope['scopeID'] != active_rooms[item['connectionIndex']]:
                return False
    return report.get('coverageProofPassed') is True


def room_notification_loss_proof(reports, foreground):
    discarded = sum(r.get('roomNotificationsDiscarded', 0) for r in reports)
    signals = sum(r.get('roomProgressRecoverySignals', 0) for r in reports)
    enabled = bool(reports) and all(r.get('roomNotificationLossCanary') is True for r in reports)
    return dict(passed=enabled and discarded > 0 and signals > 0 and foreground.get('passed') is True,
                injectionEnabledOnEveryLoader=enabled, discardedNotificationFrames=discarded,
                heartbeatRecoverySignals=signals, finalForegroundCursorsPassed=foreground.get('passed') is True,
                clientPersistenceProven=False,
                scope='actual TCP notification discard and simulated Loader application; not App SQLite persistence')


def room_notification_loss_constraints(args, manifest):
    if not getattr(args, 'room_notification_loss_canary', False):
        return
    if (args.kind != 'candidate' or not args.allow_small_canary or manifest['users'] > 500
            or args.shared_postgres or args.allow_scaled_diagnostic
            or args.planned_reconnect_inflight_canary
            or app_canary_enabled(args) or args.preclose_recovery_witness):
        raise ValueError('notification loss requires an owned candidate-only small fixture and no other fault')


def merge_latency_histograms(snapshots):
    """Merge sample counts, never shard percentiles; preserve the 1ms uncertainty."""
    if not snapshots or any('histogramBuckets' not in sample for sample in snapshots):
        return None
    merged = {}
    for sample in snapshots:
        seen = set()
        count = 0
        for bucket in sample['histogramBuckets']:
            lower, samples = bucket['lowerBoundMilliseconds'], bucket['count']
            if (type(lower) is not int or not 0 <= lower <= 10000
                    or type(samples) is not int or samples <= 0 or lower in seen):
                raise ValueError('invalid bounded latency histogram')
            seen.add(lower)
            count += samples
            merged[lower] = merged.get(lower, 0) + samples
        if count != sample['count']:
            raise ValueError('latency histogram sample count mismatch')
    total = sum(merged.values())
    def percentile(percent):
        rank, cumulative = (total * percent + 99) // 100, 0
        for lower, samples in sorted(merged.items()):
            cumulative += samples
            if cumulative >= rank:
                return lower
        return 0
    p99 = percentile(99)
    return dict(count=total, p50=percentile(50), p95=percentile(95), p99=p99,
        p99UpperBoundExclusiveMilliseconds=p99 + 1 if total and p99 < 10000 else None,
        bucketWidthMilliseconds=1, overflowLowerBoundMilliseconds=10000,
        maximum=max(sample['maximum'] for sample in snapshots))


def summarize(reports, codes, requested, reconnect_canary=False, measurement_phase='rate-5000', online_only=False):
    fields = ('authenticated','peakActive','failed','workloadFailed','messagesSent','messagesAcknowledged',
              'scenarioMessageQueueOverflowed','scenarioMessageQueueAbandoned','queuedScenarioMessagesAtEnd',
              'roomEventAvailabilityHintsReceived','roomEventRecordsReceived','roomEventLivePayloadsApplied',
              'roomEventLiveGapFramesDetected','roomEventLiveMissingSequences',
              'roomEventMetadataGapsObserved','roomEventMetadataMissingSequences','heartbeatMissed',
              'roomProgressReportsSent','roomProgressStatesAccepted','roomProgressStatesIgnored',
              'roomProgressRecoverySignals','roomNotificationsDiscarded')
    result = {key:sum(r.get(key,0) for r in reports) for key in fields}
    result.update(requestedConnections=requested, exitCodes=codes, reportCount=len(reports))
    result['requestedMessageTransport'] = 'tcp'
    result['messageTransport'] = 'tcp' if reports and all(r.get('messageTransport') == 'tcp' for r in reports) else 'unknown_or_mixed'
    result['messageRecoveryTransport'] = 'tcp_query'
    result['messageSendNegotiatedConnections'] = sum(r.get('messageSendNegotiatedConnections', 0) for r in reports)
    result['plannedReconnects'] = sum(r.get('plannedReconnects', 0) for r in reports)
    result['plannedReconnectInflightCanary'] = any(r.get('plannedReconnectInflightCanary', False) for r in reports)
    result['messageTransportEvents'] = {}
    for report in reports:
        for code, count in report.get('messageTransportEvents', {}).items():
            result['messageTransportEvents'][code] = result['messageTransportEvents'].get(code, 0) + count
    # Observed coverage frames are diagnostics, not proof that clients caught up.
    result['realtimeCoverageEvents'] = {}
    for report in reports:
        for code, count in report.get('realtimeCoverageEvents', {}).items():
            result['realtimeCoverageEvents'][code] = result['realtimeCoverageEvents'].get(code, 0) + count
    # Candidate coverage is a current physical-channel/scope witness, not a
    # Ready-frame count. Keep durable DB head/cursor validation independent.
    result['coverageProofRequired'] = any(r.get('benchmarkWireVersion') == CANDIDATE_WIRE_VERSION for r in reports)
    result['coverageProofConnections'] = sum(len(r.get('connectionCoverageSnapshots', [])) for r in reports)
    result['coverageProofPassed'] = not result['coverageProofRequired'] or (
        len(reports) == PARTS and all(connection_coverage_proof(report) for report in reports))
    result['messageTransportVerified'] = len(reports) == PARTS and all(
        r.get('messageTransport') == 'tcp' and r.get('messageRecoveryTransport') == 'tcp_query'
        and r.get('messageSendNegotiatedConnections', 0) == r.get('authenticated', -1)
        and r.get('messageTransportEvents', {}).get('WIRE_SUBMIT', 0) >= r.get('messagesSent', 0)
        and r.get('messageTransportEvents', {}).get('ACCEPTED', 0) == r.get('messagesAcknowledged', -1)
        for r in reports)

    result['measurementPhase'] = measurement_phase
    phases = [p for r in reports for p in r.get('scenarioPhases',[]) if p.get('name')==measurement_phase]
    # An absent/partial distribution cannot prove a global percentile. The
    # original quality gates below remain independent of latency reporting.
    result['measurementWindowLatency'] = {kind: merge_latency_histograms([p.get(kind, {}) for p in phases])
        if len(phases) == PARTS else None for kind in ('messageLatency', 'messageEndToEndLatency',
            'heartbeatLatency', 'syncPullLatency', 'roomEventPullLatency', 'readReceiptLatency')}
    result['measurementLatency'] = dict(result['measurementWindowLatency'])
    # Messages belong to their original scheduled phase, including queued work
    # and ACKs arriving during subsequent phases/drain. Never silently substitute
    # completion-window percentiles for an absent or incomplete send cohort.
    cohorts = [r.get('messageSendCohorts', {}).get(measurement_phase) for r in reports]
    complete = (len(reports) == PARTS and len(phases) == PARTS and all(
        c is not None and type(c.get('messagesSent')) is int and c['messagesSent'] >= 0
        and type(c.get('messagesAcknowledged')) is int
        and c['messagesAcknowledged'] == c['messagesSent']
        and all(c.get(kind, {}).get('count') == c['messagesSent']
                for kind in ('messageLatency', 'messageEndToEndLatency')) for c in cohorts))
    result['measurementMessageCohort'] = dict(complete=complete,
        messagesSent=sum(c.get('messagesSent', 0) for c in cohorts if c),
        messagesAcknowledged=sum(c.get('messagesAcknowledged', 0) for c in cohorts if c),
        attribution='original_scheduled_phase')
    for kind in ('messageLatency', 'messageEndToEndLatency'):
        result['measurementLatency'][kind] = merge_latency_histograms([c.get(kind, {}) for c in cohorts]) if complete else None
    # Reconnects may make authenticated cumulative counts exceed the population.
    result['capacityCompleted'] = len(reports)==PARTS and not any(codes) and result['peakActive']==requested and all(not r.get('terminalError') for r in reports)
    result['steadyStateCompleted'] = len(phases)==PARTS and all(p['completed'] for p in phases)
    result['acknowledgedMessagesPerSecond'] = None
    result['measurementWallWindowSeconds'] = None
    if len(phases)==PARTS and all('startedAtUnixMilliseconds' in p and 'endedAtUnixMilliseconds' in p for p in phases):
        starts = [p['startedAtUnixMilliseconds'] for p in phases]
        ends = [p['endedAtUnixMilliseconds'] for p in phases]
        result['steadyStateCommonWindowSeconds'] = max(0, min(ends) - max(starts)) / 1000
        wall_seconds = (max(ends) - min(starts)) / 1000
        if wall_seconds > 0:
            # Every shard contributes only ACKs received during its own phase.
            # A shard that exits early contributes zero for the remaining wall time.
            result['measurementWallWindowSeconds'] = wall_seconds
            result['acknowledgedMessagesPerSecond'] = sum(p['messagesAcknowledged'] for p in phases) / wall_seconds
        result['steadyStateCommonWindowPassed']=result['steadyStateCommonWindowSeconds']>=.9*min(p['durationSeconds'] for p in phases)
    else:
        result['steadyStateCommonWindowSeconds']=0
        result['steadyStateCommonWindowPassed']=False
    result['drained'] = len(reports)==PARTS and all(r.get('scenarioDrain',{}).get('drained',False) for r in reports)
    result['reconnectCanaryRequested'] = reconnect_canary
    result['reconnectCanaryVerified'] = not reconnect_canary or (len(reports) == PARTS and all(
        r.get('plannedReconnectInflightCanary') is True
        and r.get('messageTransportEvents', {}).get('CANARY_RECEIPT_HELD') == 1
        and all(r.get('messageTransportEvents', {}).get(key, 0) >= 1
                for key in ('TRANSFERRED', 'RESTORED', 'RECOVERED_AFTER_RECONNECT', 'TRANSFERRED_QUEUE', 'RESTORED_QUEUE'))
        and all(r.get('messageTransportEvents', {}).get(key, 0) == 0
                for key in ('OUTCOME_UNKNOWN', 'OUTCOME_UNKNOWN_CONNECTION_CLOSED'))
        for r in reports))
    result['qualityPassed'] = result['coverageProofPassed'] and result['reconnectCanaryVerified'] and result['messageTransportVerified'] and result['capacityCompleted'] and result['steadyStateCompleted'] and result['steadyStateCommonWindowPassed'] and result['drained'] and result['failed']==0 and result['workloadFailed']==0 and result['scenarioMessageQueueOverflowed']==0 and result['scenarioMessageQueueAbandoned']==0 and result['queuedScenarioMessagesAtEnd']==0 and result['messagesAcknowledged']>0 and (result['roomEventRecordsReceived']+result['roomEventLivePayloadsApplied'])>0
    if online_only:
        result['workloadKind'] = 'authenticated_tcp_online_only'
        result['onlineOnlyVerified'] = len(reports) == PARTS and all(
            r.get('onlineOnly') is True and r.get('directRoomAttempted', -1) == 0
            and r.get('messagesSent', -1) == 0 and r.get('syncPullsSent', -1) == 0
            and r.get('roomEventPullsSent', -1) == 0 and r.get('plannedReconnects', -1) == 0
            for r in reports)
        result['heartbeatAcknowledged'] = sum(p.get('heartbeatLatency', {}).get('count', 0) for p in phases)
        result['qualityPassed'] = (result['onlineOnlyVerified'] and result['capacityCompleted']
            and result['steadyStateCompleted'] and result['steadyStateCommonWindowPassed']
            and result['drained'] and result['failed'] == 0 and result['workloadFailed'] == 0
            and result['heartbeatMissed'] == 0 and result['heartbeatAcknowledged'] > 0)
    return result


def capture_foreground_progress_witness(args, database, directory, lagging_rooms):
    """Best-effort read-only evidence, independent of delivery acceptance."""
    try:
        selected = sorted({str(uuid.UUID(room)) for room in lagging_rooms})[:256]
    except (ValueError, TypeError, AttributeError):
        try:
            private_json(directory/'foreground-progress-witness.json',
                         dict(formatVersion=1, status='missing', errorCode='invalid_room_identity'))
        except OSError:
            pass
        return
    if not selected:
        return
    witness = dict(formatVersion=1, status='missing', selectedRooms=len(selected),
                   totalLaggingRooms=len(set(lagging_rooms)),
                   truncated=len(set(lagging_rooms)) > len(selected),
                   scope='at_most_256_unique_lagging_rooms',
                   snapshotRelationship='separate_statement_after_committed_heads; not_atomic_with_client_reports',
                   clientObservedBeforeUnixSeconds=time.time())
    # UUID parsing above is the sole source of SQL literals; no credential,
    # payload, SQL text or lease token is recorded in the witness.
    values = ','.join("('%s'::uuid)" % room for room in selected)
    query = f"""
        WITH selected(room_id) AS (VALUES {values}),
        observed AS MATERIALIZED (SELECT clock_timestamp() AS observed_at),
        evidence AS (
            SELECT selected.room_id, room.room_sequence AS committed_head,
                   CASE WHEN room.room_id IS NULL THEN 'room_missing' ELSE 'room_found' END AS status,
                   room.membership_revision, room.owner_epoch,
                   dispatch.delivered_through, dispatch.pending_through, dispatch.active_sequence
            FROM selected CROSS JOIN observed
            LEFT JOIN im_v2.rooms AS room ON room.room_id = selected.room_id
            LEFT JOIN im_v2.room_dispatch_progress AS dispatch ON dispatch.room_id = selected.room_id
        )
        SELECT json_build_object(
            'databaseObservedAt', (SELECT observed_at FROM observed),
            'rooms', (SELECT json_agg(evidence ORDER BY room_id) FROM evidence))::text
        """
    try:
        pg_env = postgres_evidence_environment(args)
        pg_env['PGOPTIONS'] = (pg_env.get('PGOPTIONS', '') +
                               ' -c default_transaction_read_only=on -c statement_timeout=4000').strip()
        result = subprocess.run(['psql', '-X', '-A', '-t', '-v', 'ON_ERROR_STOP=1',
                                 '-d', database, '-c', query], env=pg_env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=5)
        if result.returncode:
            witness['errorCode'] = 'database_read_failed'
        else:
            data = json.loads(result.stdout)
            if not isinstance(data, dict) or len(data.get('rooms', [])) != len(selected):
                raise ValueError('witness cardinality')
            witness.update(data)
            witness['status'] = 'observed'
    except subprocess.TimeoutExpired:
        witness['errorCode'] = 'database_read_timeout'
    except (OSError, ValueError, TypeError):
        witness['errorCode'] = 'diagnostic_read_failed'
    witness['clientObservedAfterUnixSeconds'] = time.time()
    try:
        private_json(directory/'foreground-progress-witness.json', witness)
    except OSError:
        # Diagnostics must not replace the original quality result or failure.
        pass


def preclose_witness_request(directory, counts):
    """One bounded sample request; no protocol traffic or workload changes."""
    nonce = str(uuid.uuid4())
    requested_at = int(time.time()*1000)
    selections = [[(index*count)//min(32,count) for index in range(min(32,count))]
                  for count in counts]
    for part, indices in enumerate(selections):
        private_json_snapshot(directory/f'checkpoint-request-{part}.json',
            dict(nonce=nonce, requestedAtUnixMilliseconds=requested_at, connectionIndices=indices))
    return dict(nonce=nonce, requestedAtUnixMilliseconds=requested_at, selections=selections)


def preclose_closure_diagnostic_ok(directory):
    for part in range(PARTS):
        path = directory/f'load-{part}.log'
        if path.exists():
            with path.open('rb') as log:
                log.seek(max(0, path.stat().st_size-65536))
                if b'checkpoint closure diagnostic failed' in log.read(65536): return False
    return True


def capture_preclose_witness(args, database, directory, loaders, counts, request):
    """None means not yet sampled; final incomplete never affects quality."""
    output = directory/'preclose-recovery-witness.json'
    if output.exists(): return True
    if not all(process.poll() is None for process in loaders): return None
    if any((directory/f'checkpoint-response-{part}.json.closed').exists() for part in range(PARTS)): return None
    responses = []
    for part, (count, indices) in enumerate(zip(counts, request['selections'])):
        path = directory/f'checkpoint-response-{part}.json'
        if not path.exists(): return None
        if path.stat().st_size > 1024*1024: raise ValueError('checkpoint_response_budget')
        response = json.loads(path.read_text())
        if uuid.UUID(response['nonce']) != uuid.UUID(request['nonce']): return None
        slots = response.get('slots', [])
        if (response.get('diagnosticFailureCode') is not None
                or response.get('requestedAtUnixMilliseconds') != request['requestedAtUnixMilliseconds']
                or response.get('requestedConnections') != count
                or response.get('selectedConnectionIndices') != indices
                or [slot.get('connectionIndex') for slot in slots] != indices
                or response['samplingStartedAtUnixMilliseconds'] < request['requestedAtUnixMilliseconds']
                or response['samplingCompletedAtUnixMilliseconds'] < response['samplingStartedAtUnixMilliseconds']):
            raise ValueError('checkpoint_response_invalid')
        responses.append(response)
    selected_rooms = set()
    for part, response in enumerate(responses):
        credentials = [json.loads(line) for line in (args.output_dir/f'part-{part}.jsonl').read_text().splitlines()]
        for slot in response['slots']:
            foreground = str(uuid.UUID(credentials[slot['connectionIndex']]['targetRoomIDs'][0]))
            selected_rooms.add(foreground)
            slot['rooms'] = [room for room in slot.get('rooms', [])
                             if str(uuid.UUID(room['roomID'])) == foreground]
            slot['foregroundRoomID'] = foreground
    assert len(selected_rooms) <= 384
    values = ','.join("('%s'::uuid)" % room for room in sorted(selected_rooms))
    query = f"""
        WITH selected(room_id) AS (VALUES {values}),
        observed AS MATERIALIZED (SELECT clock_timestamp() AS observed_at)
        SELECT json_build_object('databaseObservedAt',(SELECT observed_at FROM observed),
          'rooms',(SELECT json_agg(json_build_object(
            'roomID',selected.room_id,'committedHead',room.room_sequence,
            'status',CASE WHEN room.room_id IS NULL THEN 'room_missing' ELSE 'room_found' END,
            'membershipRevision',room.membership_revision,'ownerEpoch',room.owner_epoch,
            'deliveredThrough',dispatch.delivered_through,'pendingThrough',dispatch.pending_through,
            'activeSequence',dispatch.active_sequence)
            ORDER BY selected.room_id)
            FROM selected LEFT JOIN im_v2.rooms room USING(room_id)
            LEFT JOIN im_v2.room_dispatch_progress dispatch USING(room_id)))::text
        """
    sampled_live = all(slot.get('state') == 'active' and slot.get('physicalConnectionID')
                       and slot.get('coverage') is not None and len(slot.get('rooms', [])) == 1
                       for response in responses for slot in response['slots'])
    # Credential parsing and checkpoint decoding can outlast the original
    # alive check. Recheck immediately before the only diagnostic SQL call.
    if not all(process.poll() is None for process in loaders):
        finish_preclose_witness(directory, 'loader_exited_before_database_snapshot')
        return True
    if any((directory/f'checkpoint-response-{part}.json.closed').exists() for part in range(PARTS)):
        finish_preclose_witness(directory, 'checkpoint_stopped_before_database_snapshot')
        return True
    if not preclose_closure_diagnostic_ok(directory):
        finish_preclose_witness(directory, 'checkpoint_close_marker_failed')
        return True
    started = time.time()
    data = json.loads(fault_read_query(args, database, query))
    if not isinstance(data, dict) or len(data.get('rooms', [])) != len(selected_rooms):
        raise ValueError('database_witness_cardinality')
    processes_live = all(process.poll() is None for process in loaders)
    workers_live = not any((directory/f'checkpoint-response-{part}.json.closed').exists() for part in range(PARTS))
    closure_diagnostic_ok = preclose_closure_diagnostic_ok(directory)
    still_live = processes_live and workers_live and closure_diagnostic_ok
    private_json(output, dict(formatVersion=2, status='observed' if still_live and sampled_live else 'incomplete',
        reason=('loader_exited_during_database_snapshot' if not processes_live
                else 'checkpoint_stopped_during_database_snapshot' if not workers_live
                else 'checkpoint_close_marker_failed' if not closure_diagnostic_ok
                else None if sampled_live else 'sampled_connection_not_live'),
        capacityEvidence=False, changesQuality=False, allLoadersLiveBeforeRead=True,
        allLoadersLiveAfterRead=processes_live, checkpointWorkersNotStoppedAfterRead=workers_live,
        checkpointClosureDiagnosticOK=closure_diagnostic_ok, databaseReadStartedAtUnixSeconds=started,
        databaseReadCompletedAtUnixSeconds=time.time(),
        snapshotRelationship='separate_client_and_database_snapshots_before_close; not_atomic',
        request=request, responses=responses, database=data))
    return True


def finish_preclose_witness(directory, reason):
    path = directory/'preclose-recovery-witness.json'
    if not path.exists():
        private_json(path, dict(formatVersion=2, status='incomplete', reason=reason,
                                capacityEvidence=False, changesQuality=False))


def verify_foreground_cursors(args, database, directory, hot_group=None):
    """Compare each actual foreground viewer with independent committed room heads."""
    pg_env=postgres_evidence_environment(args)
    heads_path=directory/'committed-room-heads.txt'
    with heads_path.open('x') as output:
        subprocess.run(['psql','-X','-A','-t','-v','ON_ERROR_STOP=1','-d',database,'-c',
                        'SELECT room_id::text,room_sequence FROM im_v2.rooms ORDER BY room_id'],
                       env=pg_env,stdout=output,stderr=subprocess.PIPE,check=True)
    heads={room:int(sequence) for room,sequence in (line.split('|') for line in heads_path.read_text().splitlines())}
    checked=missing=behind=ahead=0
    lagging_rooms=set()
    group_id = str(uuid.UUID(hot_group['roomID'])) if hot_group else None
    group_viewers = dict(checked=0, missing=0, behind=0, ahead=0)
    for part in range(PARTS):
        report_path=directory/f'report-{part}.json'
        if not report_path.exists():continue
        report=json.loads(report_path.read_text())
        cursors={(c['connectionIndex'],c['roomID'].lower()):c['appliedRoomSequence'] for c in report.get('roomCursorSnapshots',[])}
        credentials=[json.loads(line) for line in (args.output_dir/f'part-{part}.jsonl').read_text().splitlines()]
        for index,credential in enumerate(credentials):
            room=credential['targetRoomIDs'][0].lower()
            applied=cursors.get((index,room));head=heads.get(room)
            checked+=1
            group_viewer = room == group_id
            if group_viewer: group_viewers['checked'] += 1
            if applied is None or head is None:
                missing+=1
                if group_viewer: group_viewers['missing'] += 1
            elif applied<head:
                behind+=1
                lagging_rooms.add(room)
                if group_viewer: group_viewers['behind'] += 1
            elif applied>head:
                ahead+=1
                if group_viewer: group_viewers['ahead'] += 1
    proof=dict(checkedForegroundViewers=checked,missing=missing,behindCommittedHead=behind,
               aheadOfCommittedHead=ahead,passed=checked==sum(1 for _ in (args.fixture/'credentials.jsonl').open()) and missing==0 and behind==0 and ahead==0)
    if hot_group:
        proof['hotGroup'] = dict(group_viewers, members=hot_group['members'], committedRoomSequence=heads.get(group_id))
        try:
            proof['hotGroup']['cdcProgress'] = json.loads(fault_read_query(args, database,
                "SELECT COALESCE((SELECT json_build_object('deliveredThrough',delivered_through,"
                "'pendingThrough',pending_through,'activeSequence',active_sequence) "
                f"FROM im_v2.room_dispatch_progress WHERE room_id='{group_id}'::uuid),'null'::json)"))
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
            proof['hotGroup']['cdcProgressUnavailable'] = True
    private_json(directory/'foreground-delivery-proof.json',proof)
    if lagging_rooms:
        capture_foreground_progress_witness(args, database, directory, lagging_rooms)
    return proof


def postgres_admission_statement_categories():
    """Leading static SQL markers survive pg_stat_activity query truncation."""
    return [
        (r'^[[:space:]]*/\*[[:space:]]*imv2_admission_fast_update[[:space:]]*\*/[[:space:]]*UPDATE([[:space:]]|$)', 'admission_fast_update'),
        (r'^[[:space:]]*/\*[[:space:]]*imv2_admission_lock_select[[:space:]]*\*/[[:space:]]*WITH([[:space:]]|$)', 'admission_lock_select'),
        (r'^[[:space:]]*/\*[[:space:]]*imv2_admission_gate_update[[:space:]]*\*/[[:space:]]*WITH([[:space:]]|$)', 'admission_gate_update'),
    ]


def postgres_statement_category_case(column):
    """Fixed output vocabulary; the sampler and SQL probe use this exact CASE."""
    if not re.fullmatch(r'[a-z_][a-z0-9_.]*', column):
        raise ValueError('invalid internal SQL column')
    operation = f"{column} ~* '^[[:space:]]*(SELECT|UPDATE|INSERT|DELETE|WITH)([[:space:]]|$)'"
    admission_cases = '\n'.join(
        f"   WHEN {column} ~* '{pattern}' THEN '{category}'"
        for pattern, category in postgres_admission_statement_categories())
    return rf"""CASE
   WHEN {column} ~* '^[[:space:]]*/\*[[:space:]]*imv2_plain_direct_append[[:space:]]*\*/[[:space:]]*WITH([[:space:]]|$)' THEN 'message_append'
{admission_cases}
   WHEN {column} ~* '^[[:space:]]*/\*[[:space:]]*imv2_sync_pull_page[[:space:]]*\*/[[:space:]]*WITH([[:space:]]|$)' THEN 'sync_pull_page'
   WHEN {column} ~* '^[[:space:]]*/\*[[:space:]]*imv2_sync_issue_capabilities[[:space:]]*\*/[[:space:]]*WITH([[:space:]]|$)' THEN 'sync_issue_capabilities'
   WHEN {column} ~* '^[[:space:]]*/\*[[:space:]]*imv2_sync_ack[[:space:]]*\*/[[:space:]]*WITH([[:space:]]|$)' THEN 'sync_ack'
   WHEN {operation} AND {column} ~* '(shard_admission_pools|room_admission)' THEN 'admission_credit'
   WHEN {operation} AND {column} ~* 'realtime_partition_leases' THEN 'realtime_partition_control'
   WHEN {operation} AND {column} ~* 'user_live_presence_leases' THEN 'presence'
   WHEN {operation} AND {column} ~* 'room_dispatch_progress' THEN 'room_cdc_progress'
   WHEN {operation} AND {column} ~* 'user_state_event_receipts' AND {column} ~* 'room_head' THEN 'room_cdc_account_append'
   WHEN {operation} AND {column} ~* 'user_sync_sequences' THEN 'account_sequence'
   WHEN {operation} AND {column} ~* 'user_projection_ready' THEN 'account_snapshot_projection'
   WHEN {operation} AND {column} ~* '(messages|message_send_completions)' THEN 'message_append'
   WHEN {operation} AND {column} ~* '(FROM|UPDATE)[[:space:]]+[^[:space:]]*rooms([[:space:]]|$)' AND
        {column} ~* 'FOR[[:space:]]+(NO[[:space:]]+KEY[[:space:]]+UPDATE|UPDATE|SHARE|KEY[[:space:]]+SHARE)' THEN 'room_state_lock'
   WHEN {column} ~* '^[[:space:]]*(BEGIN|COMMIT|END|ROLLBACK|ABORT|SET|START)([[:space:];]|$)' THEN 'transaction_control'
   WHEN {column} ~* '^[[:space:]]*SELECT[[:space:]]+' AND
        {column} ~* '(clock_timestamp|set_config)[[:space:]]*\(' THEN 'transaction_control'
   ELSE 'other' END"""


def postgres_statement_category_probe_sql():
    samples = [
        ('plain_direct_append', '/* imv2_plain_direct_append */ WITH input AS (SELECT 1)', 'message_append'),
        ('embedded_append_marker', "SELECT '/* imv2_plain_direct_append */'", 'other'),
        ('wrong_append_marker_operation', '/* imv2_plain_direct_append */ SELECT 1', 'other'),
        ('fast_update', '/* imv2_admission_fast_update */ UPDATE im_v2.shard_admission_pools AS pool SET command_window_used=pool.command_window_used+1 RETURNING pool.lease_id', 'admission_fast_update'),
        ('lock_select', '/* imv2_admission_lock_select */ WITH input AS MATERIALIZED (SELECT 1) SELECT pool.room_shard_id FROM im_v2.shard_admission_pools pool FOR NO KEY UPDATE OF pool', 'admission_lock_select'),
        ('gate_update', '/* imv2_admission_gate_update */ WITH input AS MATERIALIZED (SELECT 1), applied AS (UPDATE im_v2.shard_admission_pools SET command_window_used=1 RETURNING lease_id) SELECT * FROM applied', 'admission_gate_update'),
        ('embedded_marker', "SELECT '/* imv2_admission_fast_update */'", 'other'),
        ('wrong_marker_operation', '/* imv2_admission_fast_update */ SELECT 1', 'other'),
        ('update_admission', 'UPDATE im_v2.shard_admission_pools SET command_window_used=1', 'admission_credit'),
        ('update_presence', 'UPDATE im_v2.user_live_presence_leases SET expires_at=clock_timestamp()', 'presence'),
        ('locked_room_state', 'SELECT room_sequence FROM im_v2.rooms FOR UPDATE', 'room_state_lock'),
        ('cdc_progress', 'SELECT pending_through FROM im_v2.room_dispatch_progress', 'room_cdc_progress'),
        ('cdc_account_append', "WITH input AS (SELECT 'room_head') SELECT * FROM im_v2.user_state_event_receipts", 'room_cdc_account_append'),
        ('sync_pull_page', '/* imv2_sync_pull_page */ WITH active AS (SELECT 1) SELECT * FROM active', 'sync_pull_page'),
        ('sync_issue_capabilities', '/* imv2_sync_issue_capabilities */ WITH tokens AS (SELECT 1) SELECT * FROM tokens', 'sync_issue_capabilities'),
        ('sync_ack', '/* imv2_sync_ack */ WITH active AS (SELECT 1) SELECT * FROM active', 'sync_ack'),
        ('begin', 'BEGIN', 'transaction_control'),
        ('commit', 'COMMIT', 'transaction_control'),
        ('set_config', "SELECT set_config('lock_timeout','1s',true)", 'transaction_control'),
        ('ordinary_select', 'SELECT 1', 'other'),
    ]
    quote = lambda value: "'" + value.replace("'", "''") + "'"
    values = ','.join('(' + ','.join(map(quote, sample)) + ')' for sample in samples)
    return f"""WITH samples(name, statement_text, expected) AS (VALUES {values}),
 classified AS (SELECT name, expected, {postgres_statement_category_case('statement_text')} AS actual FROM samples)
 SELECT json_agg(json_build_object('name',name,'expected',expected,'actual',actual,'passed',expected=actual)) FROM classified;"""


def postgres_hotspot_sample_sql(hot_group=None):
    group_progress = 'NULL'
    if hot_group:
        room = str(uuid.UUID(hot_group['roomID']))
        group_progress = f"""(SELECT json_build_object('room_sequence',r.room_sequence,
      'delivered_through',p.delivered_through,'pending_through',p.pending_through,'active_sequence',p.active_sequence)
     FROM im_v2.rooms r LEFT JOIN im_v2.room_dispatch_progress p USING(room_id) WHERE r.room_id='{room}'::uuid)"""
    return f"""
WITH activity_snapshot AS MATERIALIZED (
 SELECT pid, datname, state, wait_event_type, wait_event, xact_start, query_start,
 {postgres_statement_category_case("query")} AS query_category
 FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid()
), lock_snapshot AS MATERIALIZED (
 SELECT lock.*, relation.relname, namespace.nspname
 FROM pg_locks lock
 JOIN activity_snapshot activity ON activity.pid = lock.pid
 LEFT JOIN pg_class relation ON relation.oid = lock.relation
      AND lock.database = (SELECT oid FROM pg_database WHERE datname = current_database())
 LEFT JOIN pg_namespace namespace ON namespace.oid = relation.relnamespace
), waiters AS MATERIALIZED (
 SELECT activity.*, pg_blocking_pids(activity.pid) AS blocker_pids
 FROM activity_snapshot activity WHERE activity.wait_event_type = 'Lock'
 ORDER BY activity.pid LIMIT 128
), lock_object_groups AS MATERIALIZED (
 SELECT owned.pid, json_agg(json_build_object(
   'locktype', owned.locktype, 'mode', owned.mode, 'schema', owned.nspname,
   'relation', owned.relname, 'transaction_id', owned.transactionid::text,
   'virtual_xid', owned.virtualxid, 'page', owned.page, 'tuple', owned.tuple)) AS objects
 FROM lock_snapshot owned WHERE owned.granted AND owned.locktype IN ('transactionid','virtualxid','tuple')
 GROUP BY owned.pid
), held_locks AS MATERIALIZED (
 SELECT lock.pid, lock.locktype, lock.mode, count(*) AS locks,
 CASE lock.relname
   WHEN 'rooms' THEN 'room_state_lock'
   WHEN 'shard_admission_pools' THEN 'admission_credit'
   WHEN 'room_admission' THEN 'admission_credit'
   WHEN 'messages' THEN 'message_append'
   WHEN 'message_send_completions' THEN 'message_append'
   WHEN 'realtime_partition_leases' THEN 'realtime_partition_control'
   WHEN 'user_live_presence_leases' THEN 'presence'
   ELSE 'other' END AS category
 FROM lock_snapshot lock
 WHERE lock.granted AND lock.database = (SELECT oid FROM pg_database WHERE datname = current_database())
       AND (lock.locktype = 'tuple' OR (lock.locktype = 'relation' AND
         lock.mode IN ('RowShareLock','RowExclusiveLock','ShareRowExclusiveLock','ExclusiveLock','AccessExclusiveLock')))
 GROUP BY lock.pid, lock.locktype, lock.mode, lock.relname
)
SELECT json_build_object(
 'activity', (SELECT coalesce(json_agg(a), '[]'::json) FROM (
   SELECT state, wait_event_type, wait_event, query_category, count(*) AS backends
   FROM activity_snapshot
   WHERE datname = current_database() AND pid <> pg_backend_pid()
   GROUP BY state, wait_event_type, wait_event, query_category
   ORDER BY state, wait_event_type, wait_event, query_category) a),
 'locks', (SELECT coalesce(json_agg(l), '[]'::json) FROM (
   SELECT lock.locktype, lock.nspname AS schema, lock.relname AS relation,
          lock.mode, lock.granted, count(*) AS locks
   FROM lock_snapshot lock
   GROUP BY lock.locktype, lock.nspname, lock.relname, lock.mode, lock.granted
   ORDER BY lock.locktype, lock.nspname, lock.relname, lock.mode, lock.granted) l),
 'blocked_total', (SELECT count(*) FROM activity_snapshot WHERE wait_event_type = 'Lock'),
 'blocked_limit', 128,
 'blocked', (SELECT coalesce(json_agg(b), '[]'::json) FROM (
   SELECT activity.pid, activity.state, activity.wait_event_type, activity.wait_event, activity.query_category,
          extract(epoch FROM clock_timestamp() - activity.xact_start) AS transaction_age_seconds,
          extract(epoch FROM clock_timestamp() - activity.query_start) AS statement_age_seconds,
          activity.blocker_pids,
          (SELECT coalesce(json_agg(json_build_object(
              'locktype', requested.locktype, 'schema', requested.nspname, 'relation', requested.relname,
              'mode', requested.mode, 'transaction_id', requested.transactionid::text,
              'virtual_xid', requested.virtualxid, 'page', requested.page, 'tuple', requested.tuple,
              'wait_age_seconds', extract(epoch FROM clock_timestamp() - requested.waitstart))), '[]'::json)
           FROM lock_snapshot requested WHERE requested.pid = activity.pid AND NOT requested.granted) AS requested_locks,
          (SELECT coalesce(json_agg(json_build_object(
             'pid', blocker.pid, 'state', blocker.state, 'query_category', blocker.query_category,
             'held_locks', (SELECT coalesce(json_agg(json_build_object(
                  'category', held.category, 'locktype', held.locktype, 'mode', held.mode, 'locks', held.locks)), '[]'::json)
                  FROM held_locks held WHERE held.pid = blocker.pid),
             'lock_objects', coalesce((SELECT objects FROM lock_object_groups WHERE pid=blocker.pid), '[]'::json),
             'wait_event_type', blocker.wait_event_type, 'wait_event', blocker.wait_event,
             'transaction_age_seconds', extract(epoch FROM clock_timestamp() - blocker.xact_start))), '[]'::json)
           FROM activity_snapshot blocker WHERE blocker.pid = ANY(activity.blocker_pids)) AS blockers
   FROM waiters activity ORDER BY activity.pid) b),
 'tables', (SELECT coalesce(json_agg(t), '[]'::json) FROM (
   SELECT schemaname, relname, n_tup_ins, n_tup_upd, n_tup_del, n_tup_hot_upd,
          n_live_tup, n_dead_tup, seq_scan, idx_scan, autovacuum_count, autoanalyze_count
   FROM pg_stat_user_tables WHERE relname IN (
     'user_live_presence_leases','realtime_partition_leases',
     'rooms','room_admission','shard_admission_pools','messages','message_send_completions',
     'user_sync_wake_outbox','room_dispatch_progress',
     'user_state_event_receipts','user_sync_log','user_projection_effects','user_projection_ready',
     'account_notification_outbox','sync_tokens','sync_receipts') ORDER BY schemaname,relname) t),
 'room_cdc', (SELECT json_build_object('active',active,'wal_status',wal_status,
      'restart_lsn',restart_lsn,'confirmed_flush_lsn',confirmed_flush_lsn,
      'retained_wal_bytes',pg_wal_lsn_diff(pg_current_wal_lsn(),restart_lsn),
      'unconfirmed_wal_bytes',pg_wal_lsn_diff(pg_current_wal_lsn(),confirmed_flush_lsn),
      'safe_wal_bytes',safe_wal_size)
     FROM pg_replication_slots WHERE database=current_database() AND slot_name='imv2_room_dispatch'),
 'hot_group_progress', {group_progress},
 'database', (SELECT row_to_json(d) FROM (
   SELECT numbackends, xact_commit, xact_rollback, blks_read, blks_hit,
          blk_read_time, blk_write_time, deadlocks, conflicts,
          temp_files, temp_bytes, stats_reset
   FROM pg_stat_database WHERE datname = current_database()) d),
 'wal', (SELECT row_to_json(w) FROM (
   SELECT wal_records, wal_fpi, wal_bytes, wal_buffers_full, wal_write,
          wal_sync, wal_write_time, wal_sync_time, stats_reset FROM pg_stat_wal) w));
"""


def postgres_sampler_failure_category(returncode, stderr):
    """Closed diagnostic labels only; never retain hosts, SQL, or credentials."""
    message = stderr.lower()
    patterns = (
        ('timeout expired', 'connection_timeout'),
        ('connection refused', 'connection_refused'),
        ("can't assign requested address", 'source_address_unavailable'),
        ('cannot assign requested address', 'source_address_unavailable'),
        ('too many clients', 'connection_capacity'),
        ('remaining connection slots', 'connection_capacity'),
        ('authentication failed', 'authentication'),
        ('server closed the connection', 'connection_closed'),
        ('connection reset', 'connection_closed'),
        ('could not receive data', 'connection_closed'),
        ('statement timeout', 'statement_timeout'),
        ('lock timeout', 'lock_timeout'),
    )
    for pattern, category in patterns:
        if pattern in message:
            return category
    return 'connection_error' if returncode == 2 else 'statement_error'


def probe_postgres_connectivity(args, database, stop, destination):
    """Read-only SQL probes on both transports, with independent deadlines."""
    def probe(host):
        start = time.monotonic()
        environment = dict(os.environ, PGHOST=str(host), PGPORT=str(args.pg_port), PGUSER=args.pg_user,
                           PGCONNECT_TIMEOUT='2', PGAPPNAME='imv2_benchmark_connectivity',
                           PGOPTIONS='-c statement_timeout=1500')
        environment.pop('PGHOSTADDR', None)
        environment.pop('PGSERVICE', None)
        try:
            result = subprocess.run([str(args.pg_bin_directory/'psql'), '-XAt', '-v', 'ON_ERROR_STOP=1',
                                     '-d', database, '-c', 'SELECT 1'], env=environment,
                                    text=True, capture_output=True, timeout=3)
            if result.returncode:
                status = postgres_sampler_failure_category(result.returncode, result.stderr)
            else:
                status = 'ok' if result.stdout.strip() == '1' else 'invalid_response'
        except subprocess.TimeoutExpired:
            status = 'probe_deadline'
        except OSError:
            status = 'probe_error'
        return dict(status=status, elapsedSeconds=time.monotonic()-start)

    with destination.open('x') as evidence, ThreadPoolExecutor(max_workers=2) as pool:
        while not stop.wait(2):
            started = time.time()
            tcp = pool.submit(probe, args.pg_host)
            unix = pool.submit(probe, owned_postgres_socket_path(args).parent)
            evidence.write(json.dumps(dict(time=started, tcp=tcp.result(), unix=unix.result()))+'\n')
            evidence.flush()


def sample_owned_postgres(args, database, hot_group=None):
    """Sample a disposable test cluster without retaining SQL text or client inputs."""
    sampled_at = time.time()
    environment = postgres_evidence_environment(args, PGCONNECT_TIMEOUT='2',
                       PGAPPNAME='imv2_benchmark_metrics', PGOPTIONS='-c statement_timeout=1500')
    statement = postgres_hotspot_sample_sql(hot_group)
    sample = dict(time=sampled_at, postmasterPID=args.owned_postgres_pid,
                  samplerVersion='pg-hotspot-v6', queryCategoryVersion='message-append-v6',
                  walScope='owned_cluster' if args.owned_postgres_pid is not None else 'external_test_cluster',
                  statisticsScope='current_database')
    statistics_started = time.monotonic()
    try:
        result = subprocess.run([str(args.pg_bin_directory/'psql'), '-X', '-At',
                                 '-v', 'ON_ERROR_STOP=1', '-d', database, '-c', statement],
                                env=environment, capture_output=True, text=True, timeout=3)
        if result.returncode:
            sample['statisticsError'] = f'psql exit {result.returncode}'
            sample['statisticsFailureCategory'] = postgres_sampler_failure_category(result.returncode, result.stderr)
        else:
            sample.update(json.loads(result.stdout))
    except Exception as error:
        sample['statisticsError'] = type(error).__name__
        sample['statisticsFailureCategory'] = 'sampler_deadline' if isinstance(error, subprocess.TimeoutExpired) else 'sampler_error'
    sample['statisticsElapsedSeconds'] = time.monotonic() - statistics_started
    sample['blockerAnalysis'] = analyze_postgres_blockers(sample)
    if args.owned_postgres_pid is None:
        sample['processResourcesScope'] = 'remote PostgreSQL container sampled separately'
        return sample
    try:
        # Follow the exact owned postmaster's descendants, including WAL/checkpoint
        # processes. Numeric columns avoid postgres process titles or SQL text.
        rows = subprocess.run(['ps', '-axo', 'pid=,ppid=,rss=,time='],
                              capture_output=True, text=True, timeout=2).stdout.splitlines()
        parsed = [(int(fields[0]), int(fields[1]), line)
                  for line in rows if len(fields := line.split()) == 4]
        owned = {args.owned_postgres_pid}
        while True:
            children = {pid for pid, parent, _ in parsed if parent in owned}
            if children.issubset(owned):
                break
            owned.update(children)
        sample['processResources'] = '\n'.join(line for pid, _, line in parsed if pid in owned)
        sample['processResourceColumns'] = ['pid', 'ppid', 'rssKiB', 'cpuTime']
    except Exception as error:
        sample['processResourcesError'] = type(error).__name__
    return sample


def analyze_postgres_blockers(sample):
    """Describe observed objects/edges, never infer a relation's row holder."""
    waiters = sample.get('blocked', [])
    waiting = {item['pid'] for item in waiters}
    fan_in = {}
    edges = []
    unresolved = set()
    for waiter in waiters:
        blockers = {item['pid']: item for item in waiter.get('blockers', [])}
        for pid in waiter.get('blocker_pids', blockers.keys()):
            fan_in.setdefault(pid, set()).add(waiter['pid'])
            blocker = blockers.get(pid)
            if blocker is None:
                unresolved.add(pid)
            evidence = set()
            for requested in waiter.get('requested_locks', []):
                for owned in (blocker or {}).get('lock_objects', []):
                    if requested['locktype'] != owned['locktype']:
                        continue
                    if requested['locktype'] == 'transactionid' and requested.get('transaction_id') is not None:
                        if requested['transaction_id'] == owned.get('transaction_id') and owned['mode'] == 'ExclusiveLock':
                            evidence.add('matching_transaction_id')
                    elif requested['locktype'] == 'tuple' and requested.get('relation') is not None:
                        keys = ('schema', 'relation', 'page', 'tuple')
                        if all(requested.get(key) == owned.get(key) for key in keys):
                            evidence.add('matching_observed_tuple_object')
                    elif requested['locktype'] == 'virtualxid' and requested.get('virtual_xid') is not None:
                        if requested['virtual_xid'] == owned.get('virtual_xid'):
                            evidence.add('matching_virtual_transaction')
            edges.append(dict(waiterPID=waiter['pid'], blockerPID=pid,
                              evidence=sorted(evidence) or ['blocking_pid_only']))
    return dict(edges=edges, distinctBlockers=len(fan_in),
                maximumObservedFanIn=max(map(len, fan_in.values()), default=0),
                blockersNotInObservedWaiters=sorted(set(fan_in)-waiting),
                unresolvedBlockerPIDs=sorted(unresolved),
                truncated=sample.get('blocked_total', len(waiters)) > len(waiters),
                consistency='non_atomic_activity_lock_and_blocking_snapshots')


def derive_postgres_rates(current, previous):
    """Adjacent-sample deltas; cumulative counters are not message throughput."""
    if previous is None:
        return dict(status='first_sample')
    elapsed = current['time'] - previous['time']
    if elapsed <= 0:
        return dict(status='invalid_interval')
    rates = dict(status='sample_deltas', observedSeconds=elapsed)
    for section, fields in (('database', ('xact_commit', 'xact_rollback', 'blks_read', 'blks_hit')),
                            ('wal', ('wal_bytes', 'wal_records', 'wal_buffers_full'))):
        now = current.get(section, {}); before = previous.get(section, {})
        if not now or not before or now.get('stats_reset') != before.get('stats_reset'):
            rates[section] = dict(status='missing_or_reset')
            continue
        rates[section] = {name+'PerSecond': (now[name]-before[name])/elapsed for name in fields
                          if name in now and name in before and now[name] >= before[name]}
    before_tables = {(item['schemaname'], item['relname']): item for item in previous.get('tables', [])}
    table_rates = []
    for item in current.get('tables', []):
        before = before_tables.get((item['schemaname'], item['relname']))
        if before is None:
            continue
        row = dict(schema=item['schemaname'], relation=item['relname'])
        for field in ('n_tup_ins', 'n_tup_upd', 'n_tup_del', 'n_tup_hot_upd'):
            if item[field] >= before[field]:
                row[field+'PerSecond'] = (item[field]-before[field])/elapsed
        table_rates.append(row)
    rates['tables'] = table_rates
    def cpu_seconds(value):
        days, sep, rest = value.partition('-')
        base = int(days)*86400 if sep else 0
        components = list(map(float, (rest if sep else days).split(':')))
        return base + sum(part*60**index for index, part in enumerate(reversed(components)))
    def resources(sample):
        result = {}
        for line in sample.get('processResources', '').splitlines():
            pid, _, rss, cpu = line.split()
            result[int(pid)] = (int(rss), cpu_seconds(cpu))
        return result
    try:
        now = resources(current); before = resources(previous)
        cpu = sum(max(0, value[1]-before[pid][1]) for pid, value in now.items() if pid in before)
        rates['postgresCPUCoreEquivalents'] = cpu/elapsed
        rates['postgresRSSKiB'] = sum(value[0] for value in now.values())
        rates['cpuDeltaCoverage'] = 'only_pids_present_in_both_samples'
    except (ValueError, TypeError):
        rates['resourceCode'] = 'resource_decode_failed'
    return rates


def wait_for_database_client_drain(args, database):
    environment = postgres_evidence_environment(args, PGCONNECT_TIMEOUT='2', PGOPTIONS='-c statement_timeout=1500')
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        result = subprocess.run([str(args.pg_bin_directory/'psql'), '-X', '-At', '-d', database, '-c',
            "SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() "
            "AND backend_type='client backend' AND pid<>pg_backend_pid()"],
            env=environment, capture_output=True, text=True, timeout=3)
        if result.returncode: return False
        if int(result.stdout.strip()) == 0: return True
        time.sleep(.25)
    return False


def trim_owned_app_journal(args, database):
    """Retention fault on the run-owned journal; clients must prove recovery independently."""
    if not re.fullmatch(r'imv2_va_actor_(candidate|baseline)_[0-9a-f]{12}', database):
        raise RuntimeError('app_journal_trim_database_not_owned')
    sql = """
    BEGIN;
    LOCK TABLE im_v2.realtime_journal_partitions IN SHARE ROW EXCLUSIVE MODE;
    CREATE TEMP TABLE app_trim_result ON COMMIT DROP AS
    WITH locked AS MATERIALIZED (
      SELECT partition_id, published_through, trimmed_through
      FROM im_v2.realtime_journal_partitions FOR UPDATE
    ), cuts AS (
      SELECT p.partition_id, p.published_through AS cut
      FROM locked p
    ), advanced AS (
      UPDATE im_v2.realtime_journal_partitions p SET trimmed_through=c.cut
      FROM cuts c WHERE p.partition_id=c.partition_id AND c.cut>p.trimmed_through
      RETURNING p.partition_id,p.trimmed_through
    ), removed AS (
      DELETE FROM im_v2.realtime_change_journal j USING advanced p
      WHERE j.partition_id=p.partition_id AND j.sequence<=p.trimmed_through
      RETURNING j.partition_id
    ) SELECT (SELECT count(*) FROM advanced) AS advanced_partitions,
      (SELECT count(*) FROM removed) AS removed_entries;
    SELECT json_build_object('advancedPartitions',r.advanced_partitions,
      'removedEntries',r.removed_entries)
    FROM app_trim_result r;
    COMMIT;
    """
    environment = dict(os.environ, PGHOST=args.pg_host, PGPORT=str(args.pg_port),
        PGUSER=args.pg_user, PGCONNECT_TIMEOUT='2',
        PGOPTIONS='-c statement_timeout=3000 -c lock_timeout=1000')
    completed = subprocess.run([str(args.pg_bin_directory/'psql'), '-X', '-qAt',
        '-v', 'ON_ERROR_STOP=1', '-d', database, '-c', sql], env=environment,
        capture_output=True, text=True, timeout=5)
    if completed.returncode: raise RuntimeError('app_journal_trim_failed')
    evidence = json.loads(completed.stdout.strip())
    if evidence.get('advancedPartitions',0)<=0 or evidence.get('removedEntries',0)<=0:
        raise RuntimeError('app_journal_trim_no_history_removed')
    return evidence


def fault_read_query(args, database, sql, *, statement_timeout_ms=1500, process_timeout=3):
    # Only this bounded reader changes connection policy; writer environments do not.
    environment = postgres_evidence_environment(args, PGCONNECT_TIMEOUT='2',
                       PGOPTIONS=f'-c default_transaction_read_only=on -c statement_timeout={statement_timeout_ms}')
    result = subprocess.run([str(args.pg_bin_directory/'psql'), '-X', '-At', '-v', 'ON_ERROR_STOP=1',
                             '-d', database, '-c', sql], env=environment,
                            capture_output=True, text=True, timeout=process_timeout)
    if result.returncode:
        raise RuntimeError('canary_read_failed')
    return result.stdout.strip()


def verify_room_cdc_drain(args, database, directory):
    """Compare every room's retained fact head and delivery cursor in one snapshot."""
    path = directory/'room-cdc-drain-proof.json'
    if path.exists():
        return json.loads(path.read_text())
    try:
        proof = json.loads(fault_read_query(args, database, ROOM_CDC_DRAIN_SQL,
                                             statement_timeout_ms=5000, process_timeout=8))
        proof['passed'] = (proof['sourceRooms'] > 0 and proof['slotUsable'] is True
                           and all(proof[key] == 0 for key in ('roomsBehind', 'pendingRooms', 'unfinishedPages')))
    except (OSError, RuntimeError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
        proof = dict(passed=False, failureCode='cdc_drain_read_failed')
    private_json(path, proof)
    return proof


def prepared_durable_snapshot(args, database, directory):
    """A coherent table snapshot. This diagnostic does not assert which requests a client saw."""
    path = directory/'durable-send-facts.json'
    if path.exists():
        return json.loads(path.read_text())
    from v2_actor_realtime_fact_proof import FACT_PROOF_SQL
    try:
        facts = json.loads(fault_read_query(args, database, FACT_PROOF_SQL,
                                            statement_timeout_ms=30000, process_timeout=35))
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
        facts = dict(failureCode='durable_fact_read_failed')
    private_json(path, facts)
    return facts


def prepared_durable_client_audit(args, database, directory, partitions):
    from verify_v2_load_message_audit import verify_owned_run
    try:
        ledgers = [directory / f'report-{i}.json.messages.csv' for i in range(partitions)]
        sent = acknowledged = 0
        for i in range(partitions):
            report = json.loads((directory / f'report-{i}.json').read_text())
            if (report.get('scenarioMessageShardIndex') != i or report.get('scenarioMessageShardCount') != partitions
                    or report.get('benchmarkWireVersion') != CANDIDATE_WIRE_VERSION
                    or report.get('algorithmSourceSHA256') != args.loader_algorithm_source_sha256):
                raise ValueError('incomplete loader identity')
            sent += report['messagesSent']
            acknowledged += report['messagesAcknowledged']
        return verify_owned_run(ledgers, sent, acknowledged, args.pg_bin_directory/'psql',
            postgres_evidence_environment(args, PGDATABASE=database, PGCONNECT_TIMEOUT='2',
                                          PGOPTIONS='-c statement_timeout=45000'))
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        return dict(complete=False, passed=False, failureCode='client_identity_evidence_unavailable')


def benchmark_message_send_window(args, kind):
    if getattr(args, 'planned_reconnect_inflight_canary', False):
        return 1
    return getattr(args, 'candidate_message_send_inflight_per_connection', 4) if kind == 'candidate' else 8


def benchmark_targets_per_connection(*, prefill):
    # Both rounds consume the same frozen two-target credentials. Loader's
    # cardinality guard must remain authoritative even in the prewrite round.
    return 2


def planned_reconnect_fact_proof(args, database, expected_acknowledged, *, initial_facts_empty):
    # Imported by exact owned file path; ordinary capacity runs never execute it.
    import importlib.util
    spec = importlib.util.spec_from_file_location('imv2_realtime_fact_proof',
        ROOT/'IMV2/scripts/v2_actor_realtime_fact_proof.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    guard = json.loads(fault_read_query(args, database,
        "SELECT json_build_object('guards',(SELECT count(*) FROM public.imv2_disposable_fixture_guard),"
        "'fixture',(SELECT fixture_id::text FROM public.imv2_disposable_fixture_guard LIMIT 1))"))
    fresh = initial_facts_empty and guard['guards'] == 1 and guard['fixture'] == str(uuid.UUID(json.loads((args.fixture/'manifest.json').read_text())['fixtureID']))
    return module.prove_message_facts(lambda sql: fault_read_query(args, database, sql),
        expected_acknowledged, fresh_fixture=fresh)


def count_workload_tcp_tuples(text, gateway_port, *, system,
                             local_port_base=DEFAULT_LOADER_LOCAL_PORT_BASE, all_source_ports=False,
                             additional_destination_ports=()):
    if system not in ('Linux', 'Darwin'):
        raise ValueError('unsupported TCP inspection platform: ' + system)
    count = 0
    for line in text.splitlines():
        columns = line.split()
        try:
            if system == 'Linux':
                if len(columns) < 4 or not columns[0].rstrip(':').isdigit():
                    continue
                local = int(columns[1].rsplit(':', 1)[1], 16)
                remote = int(columns[2].rsplit(':', 1)[1], 16)
            elif system == 'Darwin':
                if len(columns) < 6 or not columns[0].startswith('tcp'):
                    continue
                local = int(columns[3].rsplit('.', 1)[1])
                remote = int(columns[4].rsplit('.', 1)[1])
        except (ValueError, IndexError):
            continue
        if ((all_source_ports or local_port_base <= local < local_port_base + LOADER_LOCAL_PORT_COUNT)
                and (gateway_port <= remote < gateway_port + NODES or remote in additional_destination_ports)):
            count += 1
    return count


def workload_tcp_tuple_count(gateway_port, local_port_base, deployment=None):
    if deployment:
        configuration = json.loads(Path(deployment).read_text())
        processes = configuration['processes']
        profiles = {value['profile'] for name, value in processes.items() if name.startswith('load-')}
        count = 0
        for profile in profiles:
            text = subprocess.check_output(['colima', '-p', profile, 'ssh', '--',
                'cat', '/proc/net/tcp', '/proc/net/tcp6'], text=True, timeout=10)
            count += count_workload_tcp_tuples(text, gateway_port, system='Linux', local_port_base=local_port_base,
                all_source_ports=True, additional_destination_ports=(gateway_port+32,) if configuration.get('ingress') else ())
        return count
    system = platform.system()
    if system == 'Linux':
        return sum(count_workload_tcp_tuples(Path('/proc/net/' + name).read_text(),
                   gateway_port, system=system, local_port_base=local_port_base)
                   for name in ('tcp', 'tcp6'))
    if system == 'Darwin':
        text = subprocess.check_output(['netstat', '-an', '-p', 'tcp'], text=True)
        return count_workload_tcp_tuples(text, gateway_port, system=system,
                                        local_port_base=local_port_base)
    raise ValueError('unsupported TCP inspection platform: ' + system)


def run_revision(args, kind, actors, counts, manifest):
    if kind == 'candidate' and args.shared_postgres and args.dedicated_room_core:
        # Each revision creates a new database, but PostgreSQL slot names span the cluster.
        occupied = fault_read_query(args, 'postgres', "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_replication_slots "
                                    "WHERE slot_name = 'imv2_room_dispatch')")
        if occupied != 'f':
            raise RuntimeError('Room CDC slot imv2_room_dispatch is already in use. Run with an isolated PostgreSQL instance.')
    directory = args.output_dir/kind
    directory.mkdir(mode=0o700)
    # A previous revision's local TIME_WAIT tuples cannot be reused immediately.
    # Observe only this workload's source range and Gateway destination ports.
    colima_loaders = getattr(args, 'colima_loaders', None)
    external = getattr(args, 'external_worker', None)
    reports_collected = False
    if colima_loaders is None and external is None:
        origin=time.monotonic()
        while True:
            lingering=workload_tcp_tuple_count(args.gateway_port, args.loader_local_port_base, getattr(args, 'server_deployment', None))
            if not lingering:break
            if time.monotonic()-origin>60:raise TimeoutError('previous owned workload TCP tuples have not retired')
            time.sleep(1)
        private_json(directory/'source-port-wait.json',dict(elapsedSeconds=time.monotonic()-origin,remainingOwnedTuples=0))
    loader_run_id = uuid.uuid4().hex if colima_loaders else None
    database = 'imv2_va_actor_' + kind + '_' + uuid.uuid4().hex[:12]
    private_json(directory/'database.json',dict(name=database,fixtureID=manifest['fixtureID'],disposable=True))
    seed(args,kind,database,directory,manifest)
    initial_facts_empty = False
    if args.planned_reconnect_inflight_canary:
        initial = json.loads(fault_read_query(args, database,
            "SELECT json_build_object('messages',(SELECT count(*) FROM im_v2.messages),"
            "'receipts',(SELECT count(*) FROM im_v2.message_send_completions),"
            "'roomSequenceSum',(SELECT coalesce(sum(room_sequence),0) FROM im_v2.rooms))"))
        private_json(directory/'fact-proof-initial.json', initial)
        initial_facts_empty = all(type(value) is int and value == 0 for value in initial.values()) and len(initial) == 3
        if not initial_facts_empty:
            raise RuntimeError('planned_reconnect_fixture_not_empty')
    processes, streams, loaders, gateways = [], [], [], []
    process_roles = {}
    failure_context = None
    result = None
    failure_stage = 'startup'
    service_stop_deadline = None
    loader_report_drain = LoaderFailureReportDrain(getattr(args, 'loader_report_drain_seconds', 120))
    app_expected_killed = set()
    stop_monitor = threading.Event()
    dedicated_core = getattr(args, 'dedicated_room_core', False)
    def start(command, name, environment=None):
        stream=(directory/(name+'.log')).open('x'); streams.append(stream)
        if getattr(args, 'server_deployment', None) is not None:
            command = remote_command(args.server_deployment, name, command, environment, directory)
        if getattr(args, 'process_launcher_config', None) is not None:
            command = ['python3', str(ROOT/'IMV2/scripts/v2_benchmark_container_process.py'),
                       '--configuration', str(args.process_launcher_config), '--name', name, '--'] + command
        proc=subprocess.Popen(command,env=environment,stdout=stream,stderr=stream)
        process_roles[str(proc.pid)] = ("docker-control-" + name if external and name.startswith("load-") else name)
        processes.append(proc)
        return proc
    def monitor_volatile_sql():
        # Keep PG timing independent of slow HTTP metrics or a busy Swift executor.
        # Use the result timestamp following the read, and retain the start boundary.
        while not stop_monitor.wait(1):
            sampled_at = time.time()
            try:
                sample_sql = """SELECT json_build_object('policyReads',coalesce(sum(calls) FILTER
                  (WHERE query ILIKE '%scope.scope_key=input.scope_key%'),0),
                  'roomStateReads',coalesce(sum(calls) FILTER
                  (WHERE query ILIKE '%r.room_kind, r.membership_revision, r.frozen_at, r.room_sequence%'),0),
                  'ownerRouteReads',coalesce(sum(calls) FILTER
                  (WHERE query ILIKE '%owner_epoch AS route_epoch%FROM im_v2.rooms%'),0),
                  'recoveryReads',coalesce(sum(calls) FILTER
                  (WHERE query ILIKE '%request_fingerprint AS domain_fingerprint%FROM im_v2.message_send_completions%'),0))
                  FROM pg_stat_statements WHERE dbid=(SELECT oid FROM pg_database WHERE datname=current_database())
                    AND query NOT ILIKE '%pg_stat_statements%'"""
                with (directory/'volatile-pg-reads.jsonl').open('a') as f:
                    values = json.loads(fault_read_query(args, database, sample_sql))
                    f.write(json.dumps(dict(t=time.time(), startedAt=sampled_at, **values))+'\n')
            except (ValueError, OSError, RuntimeError, subprocess.SubprocessError):
                pass
    def monitor():
        previous_postgres = None
        previous_host = None
        with (directory/'process-resources.jsonl').open('x') as stream:
            while not stop_monitor.wait(5):
                current_host = sample_host_resources(previous_host)
                previous_host = current_host
                with (directory/'host-resources.jsonl').open('a') as host_stream:
                    host_stream.write(json.dumps(current_host)+'\n')
                pids=[str(p.pid) for p in processes if p.poll() is None]
                if pids:
                    output=subprocess.run(['ps','-o','pid=,rss=,time=,command=','-p',','.join(pids)],capture_output=True,text=True).stdout
                    stream.write(json.dumps(dict(time=time.time(), ps=output, roles={pid: process_roles[pid] for pid in pids}))+'\n');stream.flush()
                samples=[]
                sampling_started = time.time()
                for index in range(len(gateways)):
                    node_started = time.time()
                    try:
                        body=gateway_metrics(args,index)
                        samples.append(dict(node=index,body=body,samplingStartedAtUnixSeconds=node_started,
                                            samplingCompletedAtUnixSeconds=time.time()))
                    except Exception as error:
                        samples.append(dict(node=index,error=str(error),samplingStartedAtUnixSeconds=node_started,
                                            samplingCompletedAtUnixSeconds=time.time()))
                with (directory/'gateway-metrics.jsonl').open('a') as metrics:
                    sampling_completed = time.time()
                    metrics.write(json.dumps(dict(time=time.time(),samples=samples,
                        samplingStartedAtUnixSeconds=sampling_started,
                        samplingCompletedAtUnixSeconds=sampling_completed))+'\n')
                if dedicated_core:
                    try:
                        sample = dict(body=gateway_metrics(args, NODES, node_name='room-core'))
                    except Exception as error:
                        sample = dict(error=str(error))
                    with (directory/'room-core-metrics.jsonl').open('a') as metrics:
                        metrics.write(json.dumps(dict(time=time.time(), **sample))+'\n')
                if args.owned_postgres_pid is not None or getattr(args, 'isolated_postgres_statistics', False) or (args.server_deployment and
                        json.loads(args.server_deployment.read_text()).get('postgres')):
                    current_postgres = sample_owned_postgres(args, database, manifest.get('hotGroup'))
                    current_postgres['rates'] = derive_postgres_rates(current_postgres, previous_postgres)
                    previous_postgres = current_postgres
                    with (directory/'postgres-metrics.jsonl').open('a') as metrics:
                        metrics.write(json.dumps(current_postgres)+'\n')
    sql_monitor = threading.Thread(target=monitor_volatile_sql, daemon=True) if args.volatile_send_benchmark else None
    thread=threading.Thread(target=monitor,daemon=True)
    connectivity_thread = threading.Thread(target=probe_postgres_connectivity, daemon=True,
        args=(args, database, stop_monitor, directory/'postgres-connectivity.jsonl')) \
        if getattr(args, 'pg_connectivity_diagnostics', False) else None
    def monitor_recovery_scheduling():
        # Separate from the potentially slow full scrape. Completed-span totals
        # remain useful even if one observation arrives after its intended time.
        with (directory/'recovery-scheduling-metrics.jsonl').open('x') as stream:
            while not stop_monitor.wait(2):
                sampling_started = time.time()
                samples = []
                for index in range(len(gateways)):
                    node_started = time.time()
                    try:
                        body = gateway_metrics(args,index,'/recovery-scheduling')
                        samples.append(dict(node=index, body=body,
                            samplingStartedAtUnixSeconds=node_started,
                            samplingCompletedAtUnixSeconds=time.time()))
                    except Exception as error:
                        samples.append(dict(node=index, error=str(error),
                            samplingStartedAtUnixSeconds=node_started,
                            samplingCompletedAtUnixSeconds=time.time()))
                stream.write(json.dumps(dict(time=time.time(), samples=samples,
                    samplingStartedAtUnixSeconds=sampling_started,
                    samplingCompletedAtUnixSeconds=time.time()))+'\n')
                stream.flush()
    scheduling_thread = threading.Thread(target=monitor_recovery_scheduling, daemon=True) if getattr(args, 'recovery_scheduling_metrics', False) else None

    def wait_for_room_core(process, metrics_index, *, node_name=None):
        deadline = time.monotonic() + 45
        while True:
            if process.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError('single Core did not become ready before ingress launch')
            try:
                gateway_metrics(args, metrics_index, node_name=node_name)
                return
            except (OSError, RuntimeError, subprocess.SubprocessError):
                time.sleep(0.25)

    try:
        if kind=='baseline':
            start([str(args.nats_binary),'-a','127.0.0.1','-p',str(args.nats_port)],'nats')
        account_values=account_env(args,kind,database,actors,manifest)
        account_binary=args.baseline_account_binary if kind=='baseline' else args.candidate_account_binary
        start([str(account_binary)],'account',account_values)
        edge_tls = actors/('loader-https' if colima_loaders or external else 'account' if args.server_deployment else 'gateway-0')
        for i in range(NODES):
            edge_config=directory/f'edge-configuration-{i}.json'
            private_json(edge_config,dict(listenPort=args.https_port+i,upstreamPort=args.account_port,
                         listenHost='0.0.0.0' if args.server_deployment else (external_address(args) or '127.0.0.1'),upstreamHost='127.0.0.1',
                         certificate=str(args.app_tls_certificate if app_canary_enabled(args) else edge_tls/'tls.pem'),
                         key=str(args.app_tls_key if app_canary_enabled(args) else edge_tls/'tls.key'),
                         edgeAuthorizationSecret=account_values['IM_V2_ACCOUNT_EDGE_AUTHORIZATION_SECRET_BASE64'],
                         maximumUpstreamConnections=128))
            start(['python3',str(ROOT/'IMV2/scripts/v2_benchmark_https_edge.py'),
                   '--configuration',str(edge_config),'--metrics',str(directory/f'edge-metrics-{i}.jsonl')],f'edge-{i}')
        binary = args.baseline_binary if kind=='baseline' else args.candidate_binary
        gateway_environments = [gateway_env(args,kind,database,i,actors,manifest) for i in range(NODES)]
        core_environment = (gateway_env(args, kind, database, NODES, actors, manifest, node_name='room-core')
                            if dedicated_core else gateway_environments[0])
        if args.volatile_send_benchmark:
            core_environment["IMV2_BENCHMARK_ONLY"] = "volatile-direct-v1"
            core_environment["IMV2_VOLATILE_BARRIER_PATH"] = str(directory/"scenario-start-barrier.json")
            core_environment["IMV2_VOLATILE_COLD_LOOKUPS"] = str(directory/"volatile-core-cold-lookups.tsv")
            for i, env in enumerate(gateway_environments):
                env["IMV2_VOLATILE_BARRIER_PATH"] = core_environment["IMV2_VOLATILE_BARRIER_PATH"]
                env["IMV2_VOLATILE_COLD_LOOKUPS"] = str(directory/f"volatile-gateway-{i}-cold-lookups.tsv")
                env["IMV2_BENCHMARK_ONLY"] = "volatile-direct-v1"
                env["IMV2_VOLATILE_TIMINGS"] = str(directory/f"volatile-gateway-{i}.hist")
        if kind == 'candidate' and args.single_core:
            cross_room_limit = int(core_environment['IM_V2_MESSAGE_WRITE_CROSS_ROOM_LIMIT'])
            print(f'{kind}: Room Core cross-room write limit {cross_room_limit}', flush=True)
        if dedicated_core:
            core = start([str(binary)], 'room-core', core_environment)
            wait_for_room_core(core, NODES, node_name='room-core')
            print(f'{kind}: dedicated Room Core ready', flush=True)
        for i in range(NODES):
            gateways.append(start([str(binary)], f'gateway-{i}', gateway_environments[i]))
            if i == 0 and NODES > 1 and args.single_core and not dedicated_core:
                wait_for_room_core(gateways[0], 0)
        def restart_gateway(index):
            replacement = start([str(binary)], f'gateway-{index}-restarted', gateway_environments[index])
            service_processes.append(replacement)
            return replacement
        ingress.start(args, directory, NODES, start)
        service_processes=list(processes)
        thread.start()
        if sql_monitor is not None: sql_monitor.start()
        if connectivity_thread is not None: connectivity_thread.start()
        if scheduling_thread is not None: scheduling_thread.start()
        deadline=time.monotonic()+120
        while True:
            if any(p.poll() is not None for p in processes):
                raise RuntimeError('Gateway/broker startup failed; logs retained')
            ready=0
            ports=[(client_listener(args, f'gateway-{i}'), args.gateway_port+i) for i in range(NODES)]+([] if args.server_deployment else [(endpoint(args, 'account'), args.account_port)])+[(client_listener(args, f'edge-{i}'), args.https_port+i) for i in range(NODES)]
            for address, number in ports:
                try:
                    socket.create_connection((address,number),.2).close();ready+=1
                except OSError:
                    pass
            if ready==len(ports):
                if not args.online_only and not args.server_deployment: break
                if args.online_only or args.server_deployment:
                    eligible = 0
                    for index in range(NODES):
                        try:
                            body = gateway_metrics(args,index)
                            if re.search(r'^im_v2_actor_realtime_service_qualified 1$', body, re.M): eligible += 1
                        except (OSError, ValueError, subprocess.SubprocessError): pass
                    if eligible == NODES and ingress.ready(args, directory, NODES):
                        private_json(directory/'service-readiness.json', dict(qualifiedNodes=eligible,
                            expectedNodes=NODES, checkedAt=time.time(), beforeClientAdmission=True))
                        break
                    if time.monotonic() > deadline: raise TimeoutError('online service qualification readiness')
                    time.sleep(1)
                    continue
            if time.monotonic()>deadline: raise TimeoutError('Gateway listener/qualification readiness')
            time.sleep(1)
        authorization_mode = verify_candidate_authorization_mode(args, kind,
            lambda sql: fault_read_query(args, database, sql))
        private_json(directory/'authorization-mode.json', authorization_mode)
        send_environment = gateway_env(args, kind, database, 0, actors, manifest)
        server_send_window = int(send_environment.get('IM_V2_MESSAGE_SEND_MAX_IN_FLIGHT_PER_CONNECTION', '4'))
        private_json(directory/'send-window.json', dict(
            serverBusinessWindowPerConnection=server_send_window,
            serverRetainedTaskLimitPerConnection=server_send_window * 2 if kind == 'candidate' else None,
            loaderWindowPerConnection=benchmark_message_send_window(args, kind),
            connectionReservedByteLimit=int(send_environment.get('IM_V2_MESSAGE_SEND_MAX_IN_FLIGHT_BYTES_PER_CONNECTION', '4194304')),
            processReservedByteLimit=int(send_environment.get('IM_V2_MESSAGE_SEND_MAX_IN_FLIGHT_BYTES_PROCESS', '67108864'))))
        if app_canary_enabled(args):
            failure_stage = app_canary_selection(args)[0]
            def crash_app_gateway():
                old = gateways[0]
                if old.poll() is not None:
                    raise RuntimeError('app_gateway_exited_before_injection')
                old.kill()
                if old.wait(timeout=5) != -signal.SIGKILL:
                    raise RuntimeError('app_gateway_sigkill_unconfirmed')
                app_expected_killed.add(old.pid)
                trim = trim_owned_app_journal(args, database) if args.app_journal_trim_canary else None
                if trim: private_json_snapshot(directory/'app-journal-trim.json', trim)
                gateways[0] = restart_gateway(0)
                evidence = dict(targetGateway=0, confirmedSIGKILL=True,
                    replacementStarted=True, clientDrivenReconnect=True)
                if trim: evidence['journalTrim'] = trim
                private_json_snapshot(directory/'app-gateway-crash.json', evidence)
                return evidence
            result = run_app_canary(args, directory, lambda sql: fault_read_query(args, database, sql),
                gateway_crash=crash_app_gateway)
            result.update(ownedPostgresCleanupPending=True, qualityPassed=False)
            private_json(directory/'result.json', result)
            private_json_snapshot(directory/app_canary_selection(args)[2], result)
            return result
        barrier_path=directory/'scenario-start-barrier.json'
        initial_indices = tuple(range(PARTS))
        print(f'{kind}: {NODES} Gateways ready; starting {sum(counts[i] for i in initial_indices)} initial connections',flush=True)
        failure_stage = 'workload'
        def loader_command(i, count):
            client_gateway = i % NODES
            gateway_address = COLIMA_HOST_ENDPOINT if colima_loaders else (external_address(args) or endpoint(args, f'gateway-{client_gateway}'))
            account_dns = COLIMA_HOST_ENDPOINT if colima_loaders else (external_address(args) or hostname(args, 'account' if args.server_deployment else f'gateway-{client_gateway}'))
            command=[str(args.loader_binary),'--benchmark-wire-version',str(45 if kind=='baseline' else CANDIDATE_WIRE_VERSION),'--host',gateway_address,'--port',str(args.gateway_port+client_gateway),
                     '--account-base-url',f'https://{account_dns}:{args.https_port+client_gateway}',
                     '--server-name',hostname(args, f'gateway-{client_gateway}'),'--ca-path',str(actors/'ca/cert.pem'),
                     '--credentials',str(args.output_dir/f'part-{i}.jsonl'),'--report',str(directory/f'report-{i}.json'),
                     '--revision',kind,'--connections',str(count),'--ramp-per-second',str(args.loader_ramp_per_second),'--ramp-batch-size',str(args.loader_ramp_batch_size),
                     '--workload-ramp-per-second',str(args.loader_workload_ramp_per_second),
                     '--hold-seconds','60','--event-loops','1','--messages-per-second','0',
                     '--recovery-burst-workers',str(min(128,count)), '--max-inflight-messages-per-connection',str(benchmark_message_send_window(args, kind)),
                     '--message-bytes','128','--targets-per-connection',str(benchmark_targets_per_connection(prefill=False)),'--sync-reads','1','--room-log-reads','1',
                     '--room-log-initial-cursor','tail','--room-log-read-trigger','availability_hint',
                     '--peer-topology','ring','--max-rss-mb','1800','--max-failure-percent',
                     loader_failure_guard_percent(args.diagnostic_observe_through_failures),
                     '--scenario',str(args.scenario),'--scenario-rate-scale',str(1/PARTS),
                     '--scenario-message-shard',f'{i}/{PARTS}',
                     '--scenario-ready-path',str(directory/f'part-{i}-ready.json'),
                     '--scenario-start-barrier-path',str(barrier_path)]
            if ingress.enabled(args):
                command[command.index('--host')+1] = endpoint(args, 'ingress')
                command[command.index('--port')+1] = str(args.gateway_port+32)
                command[command.index('--server-name')+1] = hostname(args, 'ingress')
            if args.visibility_run_id is not None:
                command += ['--visibility-run-id', str(args.visibility_run_id)]
            if args.volatile_send_benchmark or args.prepared_durable_send:
                for option, value in {'--sync-reads':'0','--room-log-reads':'0','--room-log-initial-cursor':'zero','--room-log-read-trigger':'volatile_paired'}.items():
                    command[command.index(option)+1] = value
            if args.prepared_durable_send and args.durable_client_audit:
                # Include the pre-barrier room warmup, which also produces real ACKs.
                rows = 500_000 + count * benchmark_targets_per_connection(prefill=False)
                command += ['--message-audit-max-rows', str(rows)]
            if args.online_only:
                for option, value in {'--sync-reads': '0', '--room-log-reads': '0',
                                      '--room-log-initial-cursor': 'zero',
                                      '--room-log-read-trigger': 'message_ack',
                                      '--max-failure-percent': '0'}.items():
                    command[command.index(option) + 1] = value
                command += ['--online-only', '1']
            if not args.server_deployment and not colima_loaders and not external:
                at = command.index('--hold-seconds')
                command[at:at] = ['--local-port-base', str(
                    args.loader_local_port_base + (i // NODES) * LOADER_LOCAL_PORT_SPAN)]
            if args.loader_excluded_local_ports:
                command += ['--exclude-local-ports', args.loader_excluded_local_ports]
            if args.planned_reconnect_inflight_canary:
                command += ['--planned-reconnect-inflight-canary', '1']
            if args.room_notification_loss_canary:
                command += ['--room-notification-loss-canary', '1']
            if args.preclose_recovery_witness:
                command += ['--checkpoint-request-path', str(directory/f'checkpoint-request-{i}.json'),
                            '--checkpoint-response-path', str(directory/f'checkpoint-response-{i}.json')]
            return command

        if external:
            external.prepare(args.output_dir, directory, actors/'ca/cert.pem', args.scenario, PARTS)
        for i in initial_indices:
            command = loader_command(i, counts[i])
            private_json(directory/f'command-{i}.json', command)
            if colima_loaders:
                command = colima_loader_command(colima_loaders, command,
                    inputs=(args.output_dir/f'part-{i}.jsonl', actors/'ca/cert.pem', args.scenario),
                    output=directory, run_id=loader_run_id)
            elif external:
                command = external.launch(command, i)
            loaders.append(start(command, f'load-{i}'))
        deadline=time.monotonic()+args.timeout_seconds
        barrier_released=False
        preclose_request = None
        preclose_terminal = False
        while any(p.poll() is None for p in loaders):
            if any(p.poll() is not None
                   for p in service_processes):
                raise RuntimeError('Gateway/Account/edge/broker exited during workload')
            first_failure = loader_report_drain.started is None
            if loader_report_drain.observe([p.poll() for p in loaders], time.monotonic()):
                raise TimeoutError('loader failure report collection deadline exceeded')
            if first_failure and loader_report_drain.started is not None:
                print(f'{kind}: loader failed; collecting peer reports for at most {loader_report_drain.seconds}s; run remains failed', flush=True)
            if time.monotonic()>deadline: raise TimeoutError('workload timeout; evidence retained')
            if not barrier_released and (external.ready(PARTS) if external else
                    all((directory/f'part-{i}-ready.json').exists() for i in initial_indices)):
                ready_parts=[json.loads((directory/f'part-{i}-ready.json').read_text()) for i in initial_indices]
                if any(r['activeConnections']!=count or r['requestedConnections']!=count for r,count in zip(ready_parts,[counts[i] for i in initial_indices])):
                    raise RuntimeError('scenario barrier requires every requested connection active')
                if external: external.clock_check('beforeReleaseClock')
                release=int(time.time()*1000)+3000
                temporary=directory/'scenario-start-barrier.tmp'
                barrier = dict(releaseAtUnixMilliseconds=release)
                if args.capacity_window_offset is not None:
                    start = release + args.capacity_window_offset * 1000
                    barrier['capacityWindow'] = dict(phase=args.measurement_phase, startUnixMilliseconds=start,
                                                     endUnixMilliseconds=start + args.capacity_window_seconds * 1000)
                private_json(temporary, barrier)
                if external: external.put(temporary, barrier_path.name)
                temporary.rename(barrier_path)
                if external and time.time_ns() // 1_000_000 + CLOCK_BOUND_MS >= release:
                    raise TimeoutError('common barrier delivered too late to both hosts')
                barrier_released=True
                print(f'{kind}: all {sum(counts[i] for i in initial_indices)} initial connections warm; common scenario barrier released',flush=True)
            if args.preclose_recovery_witness and barrier_released and not preclose_terminal:
                try:
                    if preclose_request is None and time.time() >= release/1000 + args.preclose_measurement_end_offset:
                        preclose_request = preclose_witness_request(directory, counts)
                        preclose_request['scheduledMeasurementEndUnixSeconds'] = release/1000 + args.preclose_measurement_end_offset
                    if preclose_request is not None:
                        preclose_terminal = capture_preclose_witness(args, database, directory, loaders, counts, preclose_request) is True
                except Exception:
                    finish_preclose_witness(directory, 'diagnostic_read_failed')
                    preclose_terminal = True
            time.sleep(2)
        if args.preclose_recovery_witness:
            finish_preclose_witness(directory, 'loader_exited_or_response_missing_before_capture')
        failure_stage = 'report_aggregation'
        if external:
            external.collect(PARTS, args.durable_client_audit)
            reports_collected = True
            external.clock_check('afterLoadClock')
        loader_report_drain.observe([p.poll() for p in loaders], time.monotonic())
        reports = []
        expected_wire = 45 if kind == 'baseline' else CANDIDATE_WIRE_VERSION
        for index in range(PARTS):
            path = directory / f'report-{index}.json'
            if not path.exists():
                continue
            report = json.loads(path.read_text())
            if (report.get('benchmarkWireVersion') != expected_wire
                    or report.get('algorithmSourceSHA256') != args.loader_algorithm_source_sha256
                    or report.get('scenarioMessageShardIndex') != index
                    or report.get('scenarioMessageShardCount') != PARTS):
                raise RuntimeError('Loader report wire, algorithm or message shard identity mismatch; no capacity comparison')
            reports.append(report)
        result=summarize(reports,[p.returncode for p in loaders],manifest['users'], args.planned_reconnect_inflight_canary, args.measurement_phase, online_only=args.online_only)
        if args.planned_reconnect_inflight_canary:
            failure_stage = 'planned_reconnect_fact_drain'
            # Reports are complete; stop all real writers before the one fact
            # snapshot. This is the original 90s cleanup budget, not a second wait.
            stop_monitor.set()
            if thread.is_alive(): thread.join(timeout=10)
            if sql_monitor is not None and sql_monitor.is_alive(): sql_monitor.join(timeout=10)
            if scheduling_thread is not None and scheduling_thread.is_alive(): scheduling_thread.join(timeout=10)
            service_stop_deadline = time.monotonic() + 90
            business_processes = service_processes
            for process in business_processes:
                if process.poll() is None: process.send_signal(signal.SIGTERM)
            for process in business_processes:
                process.wait(timeout=max(.1, service_stop_deadline-time.monotonic()))
            if not wait_for_database_client_drain(args, database):
                raise RuntimeError('planned_reconnect_fact_clients_not_drained')
            try:
                facts = planned_reconnect_fact_proof(args, database, result['messagesAcknowledged'],
                    initial_facts_empty=initial_facts_empty)
            except Exception:
                facts = dict(passed=False, failureCode='fact_read_failed',
                    scope='aggregate fixture facts; not injected-operation identities or App automatic reconnect')
            private_json(directory/'fact-proof.json', facts)
            result['plannedReconnectFactProof'] = facts
            result['qualityPassed'] = result['qualityPassed'] and facts.get('passed') is True
        ingress.capture(args, directory)
        failure_stage = 'delivery_proof'
        if args.volatile_send_benchmark:
            from v2_benchmark_volatile_send import summarize_volatile
            facts = json.loads(fault_read_query(args, database, """SELECT json_build_object(
                'messages',(SELECT count(*) FROM im_v2.messages),
                'receipts',(SELECT count(*) FROM im_v2.message_send_completions),
                'sqlCallsAsSinkRole',(SELECT coalesce(sum(calls),0) FROM pg_stat_statements
                    WHERE userid='imv2_volatile_sink'::regrole AND query NOT LIKE '%imv2_volatile_send_benchmark%'),
                'markedWriterSessions',(SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND application_name='imv2-prewrite-sink'),
                'writerSessionsExecutingOtherSQL',(SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND application_name='imv2-prewrite-sink' AND query NOT LIKE '%imv2_volatile_send_benchmark%'))"""))
            scenario = json.loads(args.scenario.read_text())
            facts['requireRecoveryReadProof'] = True
            facts['requireRoomLookupReadProof'] = True
            facts['requireSuccessfulOriginalSendTiming'] = True
            facts['requirePreparedOwnerRoutes'] = True
            result['volatileSend'] = summarize_volatile(directory, reports, scenario['phases'], manifest['users'], NODES,
                PARTS, facts, require_prepared=scenario.get('precomputePairedSends') is True)
            result['workloadKind'] = 'volatile_send_without_durable_commit'
            result['foregroundDelivery'] = dict(status='excluded', checkedForegroundViewers=0)
            private_json(directory/'volatile-summary.json', result['volatileSend'])
            result['qualityPassed'] = (result['volatileSend']['valid'] and result['messageTransportVerified'] and result['drained']
                and all(x['passed'] for x in result['volatileSend']['phases']))
        elif args.prepared_durable_send:
            result['workloadKind'] = 'prepared_send_with_durable_commit'
            result['durableSendFacts'] = prepared_durable_snapshot(args, database, directory)
            result['roomCDCDrain'] = verify_room_cdc_drain(args, database, directory)
            result['foregroundDelivery'] = dict(status='excluded', checkedForegroundViewers=0)
            # Diagnostic only. A snapshot cannot prove individual client ACKs.
            result['qualityPassed'] = False
        elif args.online_only:
            result['foregroundDelivery'] = dict(checkedForegroundViewers=0, passed=True,
                status='not_applicable_no_room_subscriptions')
        else:
            result['foregroundDelivery']=verify_foreground_cursors(args,database,directory,manifest.get('hotGroup'))
            result['qualityPassed']=result['qualityPassed'] and result['foregroundDelivery']['passed']
        if args.room_notification_loss_canary:
            proof = room_notification_loss_proof(reports, result['foregroundDelivery'])
            result['roomNotificationLossCanary'] = proof
            private_json(directory/'room-notification-loss-canary.json', proof)
            result['qualityPassed'] = result['qualityPassed'] and proof['passed']
        if getattr(args, 'capacity_10k', False):
            result['roomCDCDrain'] = verify_room_cdc_drain(args, database, directory)
            result['capacity10k'] = capacity_10k_report(directory, result, reports, PARTS, NODES,
                                                      diagnostic=args.diagnostic_run)
        private_json(directory/'result.json',result)
        if loader_report_drain.started is not None:
            failure_stage = 'workload'
            raise RuntimeError('loader failed; bounded peer report collection completed')
        print(json.dumps(dict(kind=kind,**result)),flush=True)
        return result
    except BaseException as error:
        failure_context = dict(failureStage=failure_stage,
                               failureCode='timeout' if isinstance(error, TimeoutError) else
                               'interrupted' if isinstance(error, (KeyboardInterrupt, SystemExit)) else 'run_failed')
        if str(error).startswith('fixture_unavailable:'):
            failure_context.update(fixtureUnavailable=True, fixtureFailureCode=str(error).split(':', 1)[1])
        private_json(directory/'failure.json',dict(error=str(error),exitCodes=[p.poll() for p in processes], **failure_context))
        raise
    finally:
        if args.preclose_recovery_witness:
            try: finish_preclose_witness(directory, 'workload_failed_before_live_capture')
            except OSError: pass
        stop_monitor.set()
        if thread.is_alive(): thread.join(timeout=10)
        if sql_monitor is not None and sql_monitor.is_alive(): sql_monitor.join(timeout=10)
        if connectivity_thread is not None and connectivity_thread.is_alive(): connectivity_thread.join(timeout=4)
        if scheduling_thread is not None and scheduling_thread.is_alive(): scheduling_thread.join(timeout=10)
        app_forced_kills = 0
        service_forced_kills = 0
        cleanup_services = processes
        service_cleanup_requested = {proc.pid for proc in cleanup_services if proc.poll() is None}
        app_cleanup_requested = {proc.pid for proc in processes if proc.poll() is None} if app_canary_enabled(args) else set()
        deadline=service_stop_deadline if service_stop_deadline is not None else time.monotonic()+90
        for proc in cleanup_services:
            if proc.poll() is None: proc.send_signal(signal.SIGTERM)
        for proc in cleanup_services:
            try: proc.wait(timeout=max(0.1,deadline-time.monotonic()))
            except subprocess.TimeoutExpired:
                proc.kill();proc.wait()
                service_forced_kills += 1
                if app_canary_enabled(args): app_forced_kills += 1
        if external and external.output and not reports_collected:
            try:
                external.collect(PARTS, args.durable_client_audit)
            except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                external.evidence['incompleteCollection'] = type(error).__name__
        if colima_loaders:
            try:
                stopped = stop_colima_loaders(colima_loaders, loader_run_id)
                private_json_snapshot(directory/'colima-loader-cleanup.json', dict(settled=True, additionalStops=stopped))
            except (OSError, subprocess.SubprocessError):
                private_json_snapshot(directory/'colima-loader-cleanup.json', dict(settled=False, runID=loader_run_id))
        # Aggregate lifecycle evidence only: no argv, environment, credentials
        # or database URLs. Loader drain is a separate quality witness.
        private_json_snapshot(directory/'service-cleanup.json', dict(
            settled=all(proc.poll() is not None for proc in cleanup_services),
            forcedKillCount=service_forced_kills,
            exitFailureCount=sum(proc.returncode != 0 for proc in cleanup_services),
            processes=[dict(ordinal=index, exitCode=proc.returncode,
                            terminationRequested=proc.pid in service_cleanup_requested)
                       for index, proc in enumerate(cleanup_services)]))
        private_json_snapshot(directory/'loader-report-collection.json',
            loader_report_drain.evidence(
                [index for index in range(PARTS) if (directory/f'report-{index}.json').exists()], PARTS))
        if app_canary_enabled(args) and result is not None:
            result['appFixtureCleanupPassed'] = result.get('fixtureCleanupPassed') is True
            exit_failures = sum(proc.returncode != 0 and not (proc.pid in app_expected_killed and proc.returncode == -signal.SIGKILL) and not (proc.pid in app_cleanup_requested
                and proc.returncode == -signal.SIGTERM) for proc in processes)
            result['ownedServicesCleanup'] = dict(settled=all(proc.poll() is not None for proc in processes),
                forcedKillCount=app_forced_kills, exitFailureCount=exit_failures)
            result['ownedServicesCleanupPassed'] = (result['ownedServicesCleanup']['settled']
                and app_forced_kills == 0 and exit_failures == 0)
            result.update(ownedPostgresCleanupPending=True, qualityPassed=False)
            private_json_snapshot(directory/'result.json', result)
            private_json_snapshot(directory/app_canary_selection(args)[2], result)
        for stream in streams:stream.close()
        # run_revision unwinds before main stops its owned PostgreSQL. Preserve
        # failed-run evidence only after loader reports and service SQL drains
        # have settled; this must never convert the original raise into success.
        if failure_context is not None:
            diagnostics = dict(failure_context)
            if app_canary_enabled(args):
                private_json_snapshot(directory/'result.json', dict(qualityPassed=False,
                    appOutboxCanary=args.app_outbox_canary, appMultiDeviceCanary=args.app_multi_device_canary,
                    appRoomProgressCanary=getattr(args, 'app_room_progress_canary', False),
                    capacityAcceptance=False, failedRun=True, **failure_context))
                private_json(directory/'failure-diagnostics.json', diagnostics)
            else:
                reports = []
                for part in range(PARTS):
                    path = directory/f'report-{part}.json'
                    if path.exists():
                        try: reports.append(json.loads(path.read_text()))
                        except Exception: diagnostics['reportReadCode'] = 'report_decode_failed'
                try:
                    failed_result = summarize(reports, [p.poll() for p in loaders], manifest['users'], args.planned_reconnect_inflight_canary, args.measurement_phase, online_only=args.online_only)
                except Exception:
                    diagnostics['aggregateCode'] = 'aggregate_failed'
                    failed_result = dict(reportCount=len(reports), exitCodes=[p.poll() for p in loaders])
                failed_result.update(failure_context, qualityPassed=False, failedRun=True)
                try:
                    if args.volatile_send_benchmark:
                        # Loaders return failure on overload. Keep the live SQL proof
                        # captured before teardown; delivery is outside this benchmark.
                        failed_result['workloadKind'] = 'volatile_send_without_durable_commit'
                        failed_result['foregroundDelivery'] = dict(status='excluded', checkedForegroundViewers=0)
                        if (directory/'volatile-summary.json').is_file():
                            failed_result['volatileSend'] = json.loads((directory/'volatile-summary.json').read_text())
                    elif not wait_for_database_client_drain(args, database):
                        diagnostics['databaseDrainCode'] = 'database_clients_not_drained'
                        raise RuntimeError('database_clients_not_drained')
                    elif args.prepared_durable_send:
                        failed_result['workloadKind'] = 'prepared_send_with_durable_commit'
                        failed_result['durableSendFacts'] = prepared_durable_snapshot(args, database, directory)
                        failed_result['roomCDCDrain'] = verify_room_cdc_drain(args, database, directory)
                        failed_result['foregroundDelivery'] = dict(status='excluded', checkedForegroundViewers=0)
                    elif args.online_only:
                        failed_result['foregroundDelivery'] = dict(checkedForegroundViewers=0, passed=True, status='not_applicable_no_room_subscriptions')
                    elif not (directory/'foreground-delivery-proof.json').exists():
                        failed_result['foregroundDelivery'] = verify_foreground_cursors(args, database, directory, manifest.get('hotGroup'))
                    else:
                        failed_result['foregroundDelivery'] = json.loads((directory/'foreground-delivery-proof.json').read_text())
                except Exception: diagnostics['deliveryProofCode'] = 'delivery_proof_failed'
                if getattr(args, 'capacity_10k', False):
                    try:
                        failed_result['roomCDCDrain'] = verify_room_cdc_drain(args, database, directory)
                    except (OSError, ValueError):
                        diagnostics['roomCDCDrainCode'] = 'cdc_drain_evidence_unavailable'
                    failed_result['capacity10k'] = capacity_10k_report(directory, failed_result, reports, PARTS, NODES,
                                                                     diagnostic=args.diagnostic_run)
                try:
                    private_json_snapshot(directory/'result.json', failed_result)
                    private_json(directory/'failure-diagnostics.json', diagnostics)
                except Exception:
                    # Do not print exception text, or replace the original failure.
                    print('failed_run_evidence_write_failed', flush=True)
        if args.prepared_durable_send and args.durable_client_audit:
            # Owned and private. This runs after all writer processes exit, including on workload failure.
            proof = prepared_durable_client_audit(args, database, directory, PARTS)
            private_json_snapshot(directory/'durable-client-audit.json', proof)
        if args.drop_disposable_databases:
            pg_env=postgres_evidence_environment(args)
            run_command(['dropdb',database],directory/'cleanup.log',pg_env)


def main():
    with ExitStack() as lifetime:
        return run_benchmark(lifetime)


def run_benchmark(lifetime):
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--volatile-active-rooms', type=int, help='restrict prepared sends and preflight warmup to this many distinct real paired rooms while keeping all TLS connections online')
    parser.add_argument('--prepared-durable-send', action='store_true',
                        help='diagnostic: same precomputed send-only workload against real PG and CDC; no receiver capacity claim')
    parser.add_argument('--durable-client-audit', action='store_true',
                        help='record each original client outcome and reconcile its key after the prepared durable run')
    parser.add_argument('--volatile-send-benchmark', action='store_true',
                        help='Dedicated benchmark binary, private database, plain direct sends and volatile ACKs only')
    parser.add_argument('--single-core', action='store_true', help='single local Room Core, without Placement services')
    parser.add_argument('--dedicated-room-core', action='store_true',
                        help='start a separate Room Core and send all client traffic to the configured Gateways')
    parser.add_argument('--nodes', type=int, choices=(1, 2, 4, 6, 8), default=6)
    parser.add_argument('--loader-partitions', type=int, default=12)
    parser.add_argument('--maximum-rooms-per-host', type=int, metavar='128...65536', help='fixed per-Core benchmark resident-room limit (default 62500), independent of historical room and connection counts')
    parser.add_argument('--actor-identity-seed', help='Test namespace UUID fixing logical Host/voter IDs across repeats')
    parser.add_argument('--server-deployment', type=Path, help='explicit independent VM endpoints and owned process placement')
    parser.add_argument('--colima-loaders', nargs=2, metavar=('PROFILE', 'IMAGE'),
                        help='diagnostic: run Linux loaders in Colima while the services run natively')
    parser.add_argument('--external-loaders', nargs=3, metavar=('DOCKER_CONTEXT', 'IMAGE', 'SERVICE_IPV4'),
                        help='run paired-send clients on a designated Linux Docker host with no shared filesystem')
    parser.add_argument('--server-log-level', choices=('trace','debug','info','notice','warning','error','critical'),
                        help='explicit diagnostic log level; omitted preserves the workload default')
    parser.add_argument('--process-launcher-config', type=Path,
                        help='explicit Docker simulation resources; ordinary runs launch local processes')
    parser.add_argument('--fixture',required=True,type=Path)
    parser.add_argument('--output-dir',required=True,type=Path,help='must not exist; never overwrite evidence')
    parser.add_argument('--candidate-binary',required=True,type=Path)
    parser.add_argument('--candidate-account-binary',required=True,type=Path)
    parser.add_argument('--loader-binary',required=True,type=Path,help='one Release binary used for both revisions')
    parser.add_argument('--kind', choices=('candidate',), default='candidate')
    parser.add_argument('--pg-shared-buffers-mib', type=int,
                        help='explicit owned PostgreSQL shared buffer size in MiB; omit to keep initdb default')
    parser.add_argument('--pg-max-wal-size-mib', type=int,
                        help='explicit owned PostgreSQL checkpoint WAL budget; omit to keep initdb default')
    parser.add_argument('--pg-wal-compression', choices=('off', 'pglz', 'lz4', 'zstd'),
                        help='explicit compression of full-page WAL images in the owned cluster')
    parser.add_argument('--pg-track-wal-io-timing', action='store_true',
                        help='opt-in owned PostgreSQL WAL I/O timing diagnostic; commit durability stays unchanged')
    parser.add_argument('--pg-connectivity-diagnostics', action='store_true',
                        help='sample paired TCP and Unix socket SQL probes on the owned PostgreSQL instance')
    parser.add_argument('--isolated-postgres-statistics', action='store_true',
                        help='sample activity and WAL on an explicitly isolated external test PostgreSQL')
    parser.add_argument('--pg-wal-sync-method', choices=('fdatasync', 'open_datasync'),
                        help='explicit owned PostgreSQL durable WAL sync method; omit to keep the platform default')
    parser.add_argument('--candidate-event-loop-threads', type=int, choices=(1, 2, 3, 4), default=4,
                        help='candidate message EventLoops (default: 4); non-message pools keep one loop')
    parser.add_argument('--candidate-tcp-event-loop-threads', type=int,
                        help='candidate TCP I/O threads per Gateway; omitted keeps the NIO core-count default')
    parser.add_argument('--candidate-actor-binary-invocations', choices=('enabled',), default='enabled',
                        help='Actor Protobuf transport requires binary distributed invocation framing')
    parser.add_argument('--candidate-message-write-prepared-queries', choices=('enabled', 'disabled'), default='enabled',
                        help='candidate bounded per-connection message SQL shape cache')
    parser.add_argument('--candidate-send-path-trace-mode', choices=('off', 'sampled', 'all'), default='off',
                        help='candidate detailed diagnostics (default: off); opt in to a stable 1/64 sample or all slow requests')
    parser.add_argument('--candidate-heartbeat-diagnostics', action='store_true',
                        help='opt-in server heartbeat spans on a stable 1/64 of connections; diagnostic run, not a capacity comparison')
    parser.add_argument('--candidate-coverage-diagnostics', action='store_true',
                        help='opt-in bounded account coverage wait witnesses correlated by TCP source port; diagnostic run only')
    parser.add_argument('--candidate-message-send-inflight-per-connection', type=int, choices=range(1, 33), default=4,
                        help='candidate per-TCP business send window; loader uses the same window (default: 4)')
    parser.add_argument('--candidate-message-write-connections', type=int, default=8,
                        help='candidate-only total message connections per node; divided across selected loops (default: 8)')
    parser.add_argument('--candidate-sync-connections', type=int, default=1,
                        help='candidate sync pool and admission slots per Gateway (one non-message EventLoop)')
    parser.add_argument('--candidate-message-write-pipeline-depth', type=int, choices=(1, 2), default=2,
                        help='bounded independent SQL cycles per real write connection; 1 disables pipelining')
    parser.add_argument('--candidate-message-write-transport', choices=('tcp', 'unix'), default='tcp',
                        help='message-write pool transport; unix requires candidate-only owned PostgreSQL')
    parser.add_argument('--candidate-policy-control-connections', type=int, default=4,
                        help='candidate-only policy control connections per node (one control loop); default: 4')
    parser.add_argument('--candidate-authorization-mode', choices=('memory',), default='memory',
                        help='candidate requires memory policy owners')
    parser.add_argument('--scenario',type=Path,default=ROOT/'IMV2/load-scenarios/high-active-50000-uuid-ab-5000.json')
    parser.add_argument('--visibility-run-id', type=uuid.UUID,
                        help='opt-in peer-body latency on one shared Linux loader clock domain')
    parser.add_argument('--loader-ramp-per-second', type=int, default=200,
                        help='connection ramp per loader partition, not the cluster aggregate')
    parser.add_argument('--loader-ramp-batch-size', type=int, default=32)
    parser.add_argument('--loader-workload-ramp-per-second', type=int, choices=range(1, 1001), default=16,
                        metavar='1...1000', help='per-partition room warmup rate after authentication')
    parser.add_argument('--preclose-recovery-witness',action='store_true',help='candidate scaled diagnostic: bounded pre-close checkpoints and one read-only DB witness; never changes quality')
    parser.add_argument('--loader-excluded-local-ports', default='', help='comma-separated occupied source ports to skip within fixed loader ranges')
    parser.add_argument('--loader-local-port-base', type=int, default=DEFAULT_LOADER_LOCAL_PORT_BASE,
                        help='explicit source-port range base; choose a range disjoint from automatic and service ports')
    parser.add_argument('--online-only', action='store_true', help='candidate diagnostic: authentication and heartbeats only; no rooms, sends, pulls or reconnects')
    parser.add_argument('--measurement-phase',help='exact measured scenario phase; inferred when there is one message phase')
    parser.add_argument('--pg-user',default=os.environ.get('USER',''))
    parser.add_argument('--pg-host',default='localhost');parser.add_argument('--pg-port',type=int,default=18532)
    parser.add_argument('--pg-bin-directory',type=Path,default=Path('/opt/homebrew/opt/postgresql@16/bin'))
    parser.add_argument('--shared-postgres',action='store_true',help='explicit existing cluster, must have at least 320 max_connections; never reconfigured')
    parser.add_argument('--gateway-port',type=int,default=18443);parser.add_argument('--actor-port',type=int,default=18337)
    parser.add_argument('--metrics-port',type=int,default=20464);parser.add_argument('--nats-port',type=int,default=18422)
    parser.add_argument('--recovery-scheduling-metrics', action='store_true',
                        help='sample fixed synchronous recovery spans separately; does not change load or quality gates')
    parser.add_argument('--account-port',type=int,default=18544);parser.add_argument('--https-port',type=int,default=18643)
    parser.add_argument('--timeout-seconds',type=int,default=1800)
    parser.add_argument('--loader-report-drain-seconds', type=int, choices=range(1, 601), default=120,
                        help='bounded peer report collection after a loader fails; quality still fails')
    parser.add_argument('--diagnostic-observe-through-failures', action='store_true',
                        help='observe fault recovery without percentage-based early aborts; failures remain recorded, not capacity evidence')
    diagnostic_mode = parser.add_mutually_exclusive_group()
    diagnostic_mode.add_argument('--allow-small-canary',action='store_true',help='small population is expressly excluded from capacity acceptance')
    diagnostic_mode.add_argument('--allow-scaled-diagnostic',action='store_true',help='scaled iteration workload; quality checks remain enabled, never formal capacity acceptance')
    parser.add_argument('--drop-disposable-databases',action='store_true')
    parser.add_argument('--room-notification-loss-canary', action='store_true',
                        help='owned candidate <=500: discard actual room body/H notifications; require heartbeat-driven cursor convergence')
    app_mode = parser.add_mutually_exclusive_group()
    app_mode.add_argument('--app-outbox-canary', action='store_true', help='explicit real App SQLite lost-ACK test; no Loader or capacity acceptance')
    app_mode.add_argument('--app-multi-device-canary', action='store_true', help='exact real App cross-Gateway device-scope test; no proxy or capacity acceptance')
    app_mode.add_argument('--app-room-progress-canary', action='store_true', help='real App decoded room body/H loss and heartbeat-driven durable SQLite recovery; no Loader or capacity acceptance')
    parser.add_argument('--app-journal-trim-canary', action='store_true', help='room-progress App mode: trim consumed control history while its Gateway is stopped, then verify cold rebuild')
    parser.add_argument('--app-xctestrun', type=Path)
    parser.add_argument('--app-derived-data', type=Path)
    parser.add_argument('--app-device-id')
    parser.add_argument('--app-trusted-ca', type=Path, help='CA already trusted by the explicitly owned simulator; runner never changes trust')
    parser.add_argument('--app-tls-certificate', type=Path)
    parser.add_argument('--app-tls-key', type=Path)
    parser.add_argument('--planned-reconnect-inflight-canary', action='store_true', help='explicit lost-ACK injection; requires small canary <=500 users; never capacity mode')
    parser.set_defaults(baseline_checkout=None, baseline_binary=None, baseline_account_binary=None, nats_binary=None)
    args=parser.parse_args()
    args.external_worker = None
    if args.external_loaders:
        if (not (args.volatile_send_benchmark or args.prepared_durable_send) or args.colima_loaders
                or args.server_deployment or args.process_launcher_config or args.loader_excluded_local_ports):
            parser.error('external clients require the paired-send runner and automatic source ports')
        try:
            args.external_worker = ExternalLoaders(*args.external_loaders, args.timeout_seconds)
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                probe.bind((args.external_worker.address, 0))
        except (ValueError, OSError) as error:
            parser.error(f'invalid external test network: {error}')
    if args.durable_client_audit and not args.prepared_durable_send:
        parser.error('--durable-client-audit requires --prepared-durable-send')
    if args.volatile_active_rooms is not None and (not args.volatile_send_benchmark
            or not args.scenario or json.loads(args.scenario.read_text()).get('precomputePairedSends') is not True):
        parser.error('active room subsets require the precomputed volatile workload')
    if args.prepared_durable_send:
        if (args.volatile_send_benchmark or not args.allow_scaled_diagnostic or not args.scenario
                or json.loads(args.scenario.read_text()).get('precomputePairedSends') is not True
                or os.environ.get("IMV2_BENCHMARK_ONLY")):
            parser.error('prepared durable send requires a precomputed diagnostic without volatile environment')
    if args.volatile_send_benchmark or args.prepared_durable_send:
        if (not args.dedicated_room_core or args.shared_postgres or args.server_deployment or args.nodes != 2
                or args.online_only or args.kind != 'candidate' or app_canary_enabled(args) or args.process_launcher_config
                or args.room_notification_loss_canary or args.planned_reconnect_inflight_canary or args.preclose_recovery_witness):
            parser.error('paired send diagnostics require two local gateways, a dedicated core and an owned disposable database without fault injection')
    if args.volatile_send_benchmark:
        proof = subprocess.run([str(args.candidate_binary.resolve()), '--volatile-send-benchmark-contract'], capture_output=True, text=True, timeout=10)
        if proof.returncode or proof.stdout.strip() != 'volatile-direct-v1':
            parser.error('use a server compiled with --traits VolatileSendBenchmark')
    if args.kind == 'candidate' and (args.server_deployment is None or args.dedicated_room_core):
        args.single_core = True
    if not 1 <= args.loader_ramp_per_second <= 1000 or not 1 <= args.loader_ramp_batch_size <= 1000:
        parser.error('invalid per-partition connection admission settings')
    if args.maximum_rooms_per_host is not None and not 128 <= args.maximum_rooms_per_host <= 65536:
        parser.error('maximum rooms per host must be 128...65536')
    try:
        automatic_source_ports = bool(args.server_deployment or args.colima_loaders or args.external_loaders)
        configure_topology(args.nodes, args.loader_partitions, automatic_source_ports=automatic_source_ports)
    except ValueError as error:
        parser.error(str(error))
    if args.single_core and (args.kind != 'candidate' or app_canary_enabled(args)
            or (args.server_deployment is not None and not args.dedicated_room_core)):
        parser.error('single-core requires a candidate without App mode and a dedicated Room Core for remote runs')
    if args.dedicated_room_core and (not args.single_core or args.process_launcher_config):
        parser.error('dedicated Room Core requires native single-core processes')
    if args.colima_loaders:
        if args.server_deployment or args.process_launcher_config or app_canary_enabled(args):
            parser.error('Colima loaders require native benchmark services')
        if args.loader_excluded_local_ports:
            parser.error('Colima loaders use automatic source ports')
        profile, image = args.colima_loaders
        if not re.fullmatch(r'[a-z0-9][a-z0-9-]*', profile) or not image or image.startswith('-'):
            parser.error('invalid Colima loader profile or image')
    diagnostic_topology = args.allow_scaled_diagnostic or (args.single_core and args.allow_small_canary)
    if args.nodes != 6 and (args.kind != 'candidate' or not diagnostic_topology
            or app_canary_enabled(args)):
        parser.error('variable topology requires candidate scaled simulation without fault/App modes')
    if args.server_deployment is not None:
        if not args.shared_postgres or args.process_launcher_config or app_canary_enabled(args):
            parser.error('server deployment requires an explicit shared test PostgreSQL instance and no local process launcher or App mode')
        if not args.dedicated_room_core and not args.allow_scaled_diagnostic:
            parser.error('server deployment without a dedicated Room Core requires scaled diagnostic mode')
        args.server_deployment = args.server_deployment.resolve(strict=True)
        try:
            validate_deployment(json.loads(args.server_deployment.read_text()), args.nodes, args.loader_partitions,
                dedicated_room_core=args.dedicated_room_core)
        except (KeyError, ValueError) as error:
            parser.error('invalid server deployment: ' + str(error))
        args.pg_bin_directory = Path(shutil.which('psql')).parent
    if args.visibility_run_id is not None:
        if args.kind != 'candidate' or args.server_deployment is None or args.online_only:
            parser.error('visibility measurement requires remote candidate scenario with room reads')
        roles = json.loads(args.server_deployment.read_text())['processes']
        if len({roles[f'load-{i}']['profile'] for i in range(args.loader_partitions)}) != 1:
            parser.error('visibility measurement currently requires one shared Linux loader clock')
    if args.process_launcher_config is not None:
        args.process_launcher_config = args.process_launcher_config.resolve(strict=True)
    if args.candidate_tcp_event_loop_threads is not None and not 1 <= args.candidate_tcp_event_loop_threads <= 256:
        parser.error('candidate TCP EventLoop threads must be 1...256')
    if args.pg_wal_sync_method is not None and args.shared_postgres:
        parser.error('WAL sync method override requires an owned PostgreSQL cluster')
    if args.pg_track_wal_io_timing and args.shared_postgres:
        parser.error('WAL I/O timing override requires an owned PostgreSQL cluster')
    if args.pg_connectivity_diagnostics and args.shared_postgres:
        parser.error('connectivity diagnostics require an owned PostgreSQL cluster')
    if args.isolated_postgres_statistics and not args.shared_postgres:
        parser.error('isolated PostgreSQL statistics require an external test instance')
    if args.shared_postgres and (args.pg_max_wal_size_mib is not None or args.pg_wal_compression is not None):
        parser.error('WAL budget and compression overrides require an owned PostgreSQL cluster')
    if args.pg_max_wal_size_mib is not None and args.pg_max_wal_size_mib < 32:
        parser.error('max_wal_size must hold at least two default WAL segments (32 MiB)')
    if args.pg_shared_buffers_mib is not None:
        if not 16 <= args.pg_shared_buffers_mib <= 16384:
            parser.error('owned PostgreSQL shared buffers must be 16...16384 MiB')
        if args.shared_postgres:
            parser.error('shared buffers override requires an owned PostgreSQL cluster')
    if args.candidate_message_write_connections % args.candidate_event_loop_threads != 0:
        parser.error('message connections must divide evenly across candidate EventLoops')
    if not 1 <= args.candidate_message_write_connections <= 247:
        parser.error('candidate message connections must be in 1...247 (total workload capacity <=256)')
    if (args.candidate_sync_connections < 1 or
            8 + args.candidate_message_write_connections // args.candidate_event_loop_threads + args.candidate_sync_connections > 256):
        parser.error('candidate sync connections must be positive and total workload capacity must not exceed 256 per EventLoop')
    if not 1 <= args.candidate_policy_control_connections <= 64:
        parser.error('candidate policy control connections must be in 1...64; process ceiling is checked at startup')
    if args.app_journal_trim_canary and not args.app_room_progress_canary:
        parser.error('--app-journal-trim-canary requires --app-room-progress-canary')
    for name in ('fixture','output_dir','baseline_checkout','baseline_binary','candidate_binary','loader_binary','baseline_account_binary','candidate_account_binary','scenario','nats_binary'):
        if getattr(args,name) is not None:
            setattr(args,name,getattr(args,name).resolve())
    if not automatic_source_ports and not 1_024 <= args.loader_local_port_base <= 65_536 - LOADER_LOCAL_PORT_COUNT:
        parser.error('loader source-port ranges must fit in unprivileged TCP ports')
    for name in ('app_xctestrun','app_derived_data','app_trusted_ca','app_tls_certificate','app_tls_key'):
        if getattr(args,name) is not None: setattr(args,name,getattr(args,name).resolve())
    candidate_message_write_socket(args)
    if args.pg_connectivity_diagnostics:
        owned_postgres_socket_path(args)
    scenario_phases = [] if app_canary_enabled(args) else json.loads(args.scenario.read_text())['phases']
    if args.online_only:
        if (args.kind != 'candidate' or not args.allow_scaled_diagnostic or app_canary_enabled(args)
                or args.preclose_recovery_witness
                or args.planned_reconnect_inflight_canary or args.room_notification_loss_canary):
            parser.error('online-only requires candidate scaled diagnostic without fault injection')
        rates = ('messagesPerSecond', 'roomLogReadsPerSecond', 'syncPullsPerSecond',
                 'readReceiptsPerSecond', 'roomSyncStateBatchesPerSecond', 'roomLatestVisibleBatchesPerSecond',
                 'reconnectPercentPerMinute')
        if not scenario_phases or any(p.get(k, 0) != 0 for p in scenario_phases for k in rates):
            parser.error('online-only scenario must disable sends, pulls, reads, receipts and reconnects')
    measured = [phase['name'] for phase in scenario_phases
                if args.online_only or phase.get('messagesPerSecond',0)>0]
    if args.measurement_phase is None and not app_canary_enabled(args):
        if len(measured)!=1:parser.error('multiple message phases require --measurement-phase')
        args.measurement_phase = measured[0]
    if not app_canary_enabled(args) and measured.count(args.measurement_phase)!=1:parser.error('measurement phase must uniquely name a message phase in the scenario')
    if (args.volatile_send_benchmark or args.prepared_durable_send) and any(p.get(k,0) for p in scenario_phases for k in ('roomLogReadsPerSecond','syncPullsPerSecond','reconnectPercentPerMinute','readReceiptsPerSecond','roomSyncStateBatchesPerSecond','roomLatestVisibleBatchesPerSecond')):
        parser.error('paired send diagnostics exclude reads, receipts and reconnects')
    manifest=verify_fixture(args.fixture)
    if (args.volatile_send_benchmark or args.prepared_durable_send) and (manifest.get('foregroundTopology') != 'paired-adjacent' or manifest.get('topology') != 'direct-ring'):
        parser.error('paired send diagnostics require a paired-adjacent private-room fixture')
    try:
        room_notification_loss_constraints(args, manifest)
    except ValueError as error:
        parser.error(str(error))
    if app_canary_enabled(args):
        try: preflight_app_canary(args,manifest)
        except (ValueError, OSError) as error: parser.error(str(error))
    if args.preclose_recovery_witness:
        if (args.kind != 'candidate' or not (args.allow_small_canary or args.allow_scaled_diagnostic)
                or app_canary_enabled(args)
                or args.planned_reconnect_inflight_canary):
            parser.error('preclose witness requires candidate-only scaled/small diagnostic without other fault modes')
        args.preclose_measurement_end_offset = 0
        for phase in scenario_phases:
            args.preclose_measurement_end_offset += phase['durationSeconds']
            if phase['name'] == args.measurement_phase: break
    non_capacity = (args.allow_small_canary or args.allow_scaled_diagnostic
                    or args.diagnostic_observe_through_failures or args.colima_loaders is not None
                    or args.pg_connectivity_diagnostics)
    args.diagnostic_run = non_capacity
    args.capacity_10k = not args.volatile_send_benchmark and manifest['users'] == CONNECTIONS and any(
        phase['name'] == args.measurement_phase and phase.get('messagesPerSecond', 0) >= MESSAGES_PER_SECOND
        and phase['durationSeconds'] >= WINDOW_SECONDS for phase in scenario_phases)
    args.capacity_window_offset = None
    args.capacity_window_seconds = WINDOW_SECONDS
    if args.capacity_10k:
        try:
            args.capacity_window_offset = capacity_window_offset(scenario_phases, args.measurement_phase)
        except ValueError as error:
            parser.error(str(error))
    elif args.volatile_send_benchmark or args.prepared_durable_send:
        elapsed = 0
        for phase in scenario_phases:
            if phase['name'] == args.measurement_phase:
                args.capacity_window_offset = elapsed
                args.capacity_window_seconds = phase['durationSeconds']
                break
            elapsed += phase['durationSeconds']
    if manifest['users']!=50000 and not non_capacity:parser.error('capacity acceptance requires exactly 50000 users; use an explicit diagnostic mode for smaller workloads')
    if manifest['users']<PARTS:parser.error(f'fixture needs at least {PARTS} users')
    if args.planned_reconnect_inflight_canary and (not args.allow_small_canary or manifest['users'] > 500):
        parser.error('inflight reconnect injection requires explicit small canary <=500 users')
    try:
        binaries = required_benchmark_binaries(args)
    except ValueError as error:
        parser.error(str(error))
    for binary in binaries:
        if not os.access(binary,os.X_OK):parser.error(f'not executable: {binary}')
    loader_contract = dict(appCanary=True, loaderUsed=False)
    args.loader_algorithm_source_sha256 = None
    if not app_canary_enabled(args):
        # Validate the actual executable before starting services or consuming ports.
        # SwiftPM build systems can emit separate native/Xcode products.
        command = [str(args.loader_binary), '--describe-message-transport']
        if args.server_deployment:
            command = remote_command(args.server_deployment, 'load-0', command, {}, args.output_dir.parent)
        if args.colima_loaders:
            command = colima_loader_command(args.colima_loaders, command)
        try:
            if args.external_worker:
                lifetime.callback(args.external_worker.close)
                loader_contract = args.external_worker.start(sha(args.loader_binary))
            else:
                loader_contract = json.loads(subprocess.check_output(command, text=True,
                    stderr=subprocess.DEVNULL, timeout=10))
        except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
            parser.error(f'could not validate loader TCP contract: {error}')
        expected_transport = dict(contractVersion=3, plannedReconnectHandoff=True,
                                  messageTransport='tcp', messageRecoveryTransport='tcp_query',
                                  messageAttemptTimeoutSeconds=20, messageOperationTimeoutSeconds=60,
                                  messageMaximumAttempts=5)
        if any(loader_contract.get(key) != value for key, value in expected_transport.items()):
            parser.error('loader executable TCP message contract does not match the benchmark')
        if loader_contract.get('supportedBenchmarkWireVersions') != [45, CANDIDATE_WIRE_VERSION] or loader_contract.get('defaultWireVersion') != CANDIDATE_WIRE_VERSION:
            parser.error('loader must support reference wire45 and the generated current candidate protocol')
        if not re.fullmatch(r'[0-9a-f]{64}', loader_contract.get('algorithmSourceSHA256', '')):
            parser.error('loader must identify its fixed common algorithm source')
        common_source = (ROOT/'IMV2Server/Sources/IMV2GatewayLoadGenerator/main.swift').read_text()
        canonical_source = re.sub(r'(static let algorithmSourceSHA256 = ")[0-9a-f]{64}(")',
                                  r'\1ALGORITHM_SOURCE_SHA256\2', common_source)
        support = ROOT/'IMV2Server/Sources/IMV2LoadGeneratorSupport'
        support_sources = ''.join((support/name).read_text() for name in (
            'V2LoadMessageSchedule.swift', 'V2LoadCapacityWindow.swift'))
        args.loader_algorithm_source_sha256 = hashlib.sha256((canonical_source + support_sources).encode()).hexdigest()
        if loader_contract['algorithmSourceSHA256'] != args.loader_algorithm_source_sha256:
            parser.error('loader common algorithm hash differs from frozen source; build the exact measurement artifact')
    os.umask(0o077);args.output_dir.mkdir(mode=0o700)
    soft,hard=resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE,(hard,hard))
    evidence=dict(fixtureManifestSHA256=sha(args.fixture/'manifest.json'),fixture=manifest,
                  scenarioSHA256=sha(args.scenario),measurementPhase=args.measurement_phase,platform=platform.platform(),cpuCount=os.cpu_count(),
                  capacity10kRequested=args.capacity_10k,diagnosticRun=args.diagnostic_run,
                  fdLimitBefore=soft,fdLimit=hard,nodes=NODES,loaderPartitions=0 if app_canary_enabled(args) else PARTS,
                  processLauncherConfigurationSHA256=sha(args.process_launcher_config) if args.process_launcher_config else None,
                  externalLoaders=args.external_worker.evidence if args.external_worker else None,
                  colimaLoaders=dict(zip(('profile','image'), args.colima_loaders)) if args.colima_loaders else None,
                  ownedPostgresSharedBuffersMiB=args.pg_shared_buffers_mib,
                  ownedPostgresMaxWALSizeMiB=args.pg_max_wal_size_mib,
                  ownedPostgresWALCompression=args.pg_wal_compression,
                  ownedPostgresWALIOTimeDiagnostic=args.pg_track_wal_io_timing,
                  ownedPostgresConnectivityDiagnostic=args.pg_connectivity_diagnostics,
                  externalIsolatedPostgresStatistics=args.isolated_postgres_statistics,
                  ownedPostgresWALSyncMethod=args.pg_wal_sync_method,
                  baselineBinarySHA256=sha(args.baseline_binary) if args.kind != 'candidate' else None,candidateBinarySHA256=sha(args.candidate_binary),
                  singleCore=args.single_core, dedicatedRoomCore=args.dedicated_room_core, runnerSHA256=sha(Path(__file__)),
                  capacityProofSHA256=sha(ROOT/'IMV2/scripts/v2_benchmark_capacity_10k.py'),
                  loaderBinarySHA256=sha(args.loader_binary),loaderContract=loader_contract,
                  loaderRampPerSecond=args.loader_ramp_per_second,loaderRampBatchSize=args.loader_ramp_batch_size,
                  loaderWorkloadRampPerSecond=args.loader_workload_ramp_per_second,
                  benchmarkWireVersions=dict(baseline=45,candidate=CANDIDATE_WIRE_VERSION),
                  authorizationModes=dict(baseline='legacy', candidate=args.candidate_authorization_mode),
                  candidatePolicyControlConnectionsPerNode=args.candidate_policy_control_connections,
                  candidateSyncConnectionsPerNode=args.candidate_sync_connections,
                  candidateMessageWriteConnectionsPerEventLoop=args.candidate_message_write_connections // args.candidate_event_loop_threads,
                  candidateMessageWriteConnectionsPerNode=args.candidate_message_write_connections,
                  candidateMessageWritePipelineDepth=args.candidate_message_write_pipeline_depth,
                  candidateMessageWriteDatabaseTransport=args.candidate_message_write_transport,
                  candidateEventLoopThreads=args.candidate_event_loop_threads,
                  candidateTCPEventLoopThreads=args.candidate_tcp_event_loop_threads,
                  candidateDBTaskExecutor='event_loop',
                  candidateSendPathTraceMode=args.candidate_send_path_trace_mode,
                  candidateHeartbeatDiagnostics=args.candidate_heartbeat_diagnostics,
                  heartbeatDiagnosticOverhead=args.candidate_heartbeat_diagnostics,
                  candidateMessageWritePreparedQueries=args.candidate_message_write_prepared_queries,
                  candidateActorBinaryInvocations=args.candidate_actor_binary_invocations,
                  messageTransport='tcp',messageRecoveryTransport='tcp_query',
                  accountHTTPConnectionsPerHostSoftLimit=256,scenarioStartBarrier=not app_canary_enabled(args),
                  explicitLocalSourcePorts=not app_canary_enabled(args) and not automatic_source_ports,
                  localSourcePortRange=[args.loader_local_port_base,
                      args.loader_local_port_base + LOADER_LOCAL_PORT_COUNT - 1]
                      if not app_canary_enabled(args) and not automatic_source_ports else None,
                  preparedDurableSend=args.prepared_durable_send,
                  candidateWorkingDiffSHA256=hashlib.sha256(subprocess.check_output(['git','-C',str(ROOT),'diff','--binary','HEAD'])).hexdigest(),
                  receiverVisibilityRunID=str(args.visibility_run_id) if args.visibility_run_id else None,
                  candidateSourceFilesSHA256={str(p.relative_to(ROOT)):sha(p) for p in sorted((ROOT/'IMV2Server/Sources').rglob('*')) if p.is_file()},
                  baselineAccountBinarySHA256=sha(args.baseline_account_binary) if args.kind != 'candidate' else None,
                  candidateAccountBinarySHA256=sha(args.candidate_account_binary),
                  edgeSourceSHA256=sha(ROOT/'IMV2/scripts/v2_benchmark_https_edge.py'),canary=args.allow_small_canary,
                  scaledDiagnostic=args.allow_scaled_diagnostic,
                  plannedReconnectInflightCanary=args.planned_reconnect_inflight_canary,
                  appOutboxCanary=args.app_outbox_canary,
                  appMultiDeviceCanary=args.app_multi_device_canary,
                  appRoomProgressCanary=args.app_room_progress_canary,
                  appCanarySourceSHA256=sha(ROOT/('IMV2/scripts/'+app_canary_selection(args)[1]+'.py')) if app_canary_enabled(args) else None,
                  appProxySourceSHA256=sha(ROOT/'IMV2/scripts/v2_app_tcp_ack_cut_proxy.py') if args.app_outbox_canary else None,
                  appXctestrunSHA256=sha(args.app_xctestrun) if app_canary_enabled(args) else None,
                  appTrustedCASHA256=sha(args.app_trusted_ca) if app_canary_enabled(args) else None,
                  appTLSCertificateSHA256=sha(args.app_tls_certificate) if app_canary_enabled(args) else None,
                  appDeviceID=args.app_device_id if app_canary_enabled(args) else None,
                  baselineRevision=subprocess.check_output(['git','-C',str(args.baseline_checkout),'rev-parse','HEAD'],text=True).strip() if args.kind != 'candidate' else None,
                  configurationDefaultsSHA256=sha((args.baseline_checkout or ROOT)/'IMV2Server/.env.example'),
                  candidateRevision=subprocess.check_output(['git','-C',str(ROOT),'rev-parse','HEAD'],text=True).strip())
    private_json(args.output_dir/'evidence.json',evidence)
    if args.server_deployment:
        private_json(args.output_dir/'server-deployment.json', json.loads(args.server_deployment.read_text()))
    actors,counts=prepare(args,manifest)
    pg_started=False
    args.owned_postgres_pid=None
    if not args.shared_postgres:
        args.pg_user='imv2_benchmark';args.pg_host='127.0.0.1'
        pg_directory=args.output_dir/'postgres'
        run_command([str(args.pg_bin_directory/'initdb'),'-D',str(pg_directory),'--auth=trust',
                     '--username',args.pg_user,'--no-locale'],args.output_dir/'postgres-init.log')
        pg_socket = candidate_message_write_socket(args)
        if args.pg_connectivity_diagnostics or args.volatile_send_benchmark or args.prepared_durable_send:
            pg_socket = owned_postgres_socket_path(args)
        if pg_socket is not None:
            pg_socket.parent.mkdir(mode=0o700)
        socket_directory = str(pg_socket.parent).replace("'", "''") if pg_socket is not None else ''
        (pg_directory/'postgresql.auto.conf').write_text("listen_addresses = '127.0.0.1'\n"
                     +f"port = {args.pg_port}\nmax_connections = 320\nwal_level = logical\nunix_socket_directories = '{socket_directory}'\n"
                     +("shared_preload_libraries = 'pg_stat_statements'\n" if args.volatile_send_benchmark else '')
                     +(f"shared_buffers = '{args.pg_shared_buffers_mib}MB'\n" if args.pg_shared_buffers_mib is not None else '')
                     +(f"max_wal_size = '{args.pg_max_wal_size_mib}MB'\n" if args.pg_max_wal_size_mib is not None else '')
                     +(f"wal_compression = '{args.pg_wal_compression}'\n" if args.pg_wal_compression is not None else '')
                     +("track_wal_io_timing = on\n" if args.pg_track_wal_io_timing else '')
                     +(f"wal_sync_method = '{args.pg_wal_sync_method}'\n" if args.pg_wal_sync_method is not None else ''))
        run_command([str(args.pg_bin_directory/'pg_ctl'),'-D',str(pg_directory),'-l',
                     str(args.output_dir/'postgres.log'),'-w','start'],args.output_dir/'postgres-start.log')
        pg_started=True
        args.owned_postgres_pid=int((pg_directory/'postmaster.pid').read_text().splitlines()[0])
    else:
        pg_env=dict(os.environ,PGHOST=args.pg_host,PGPORT=str(args.pg_port),PGUSER=args.pg_user)
        ceiling=int(subprocess.check_output(['psql','-X','-At','-d','postgres','-c','SHOW max_connections'],env=pg_env,text=True))
        if ceiling<320:raise ValueError('shared PG max_connections below 320; use the default owned cluster')
    results = {}
    try:
        settings = subprocess.check_output(['psql', '-X', '-At', '-d', 'postgres', '-c',
            "SELECT json_object_agg(name,json_build_object('setting',setting,'unit',unit,'source',source)) "
            "FROM pg_settings WHERE name IN ('shared_buffers','wal_buffers','max_connections',"
            "'synchronous_commit','fsync','full_page_writes','track_wal_io_timing','max_wal_size','wal_compression','checkpoint_timeout',"
            "'wal_sync_method','commit_delay','commit_siblings')"],
            env=dict(os.environ, PGHOST=args.pg_host, PGPORT=str(args.pg_port), PGUSER=args.pg_user), text=True)
        private_json(args.output_dir/'postgres-settings.json', json.loads(settings))
        results={kind:run_revision(args,kind,actors,counts,manifest) for kind in (('baseline','candidate') if args.kind=='both' else (args.kind,))}
        if args.kind=='both':
            baseline=results['baseline']['acknowledgedMessagesPerSecond']
            candidate=results['candidate']['acknowledgedMessagesPerSecond']
            ratio=candidate/baseline if candidate is not None and baseline and baseline>0 else None
            private_json(args.output_dir/'comparison.json',dict(candidateToBaselineThroughputRatio=ratio,
                         minimumRatio=0.8,accepted=not non_capacity and manifest['users']==50000 and all(r['qualityPassed'] for r in results.values()) and ratio is not None and ratio>=0.8))
        if not app_canary_enabled(args) and not all(result['qualityPassed'] for result in results.values()):
            raise SystemExit(1)
        if args.capacity_10k and not non_capacity and not all(result['capacity10k']['passed'] for result in results.values()):
            raise SystemExit(1)
        if args.kind == 'both' and not non_capacity and (ratio is None or ratio < 0.8):
            raise SystemExit(1)
    finally:
        postgres_cleanup_passed = False
        try:
            if pg_started:
                run_command([str(args.pg_bin_directory/'pg_ctl'),'-D',str(args.output_dir/'postgres'),
                             '-m','fast','-w','stop'],args.output_dir/'postgres-stop.log')
                postgres_cleanup_passed = True
        finally:
            if app_canary_enabled(args):
                for kind, result in results.items():
                    settle_app_cleanup_result(result, postgres_passed=postgres_cleanup_passed)
                    directory = args.output_dir/kind
                    private_json_snapshot(directory/'result.json', result)
                    private_json_snapshot(directory/app_canary_selection(args)[2], result)
    if app_canary_enabled(args) and (not results or not all(result['qualityPassed'] for result in results.values())):
        raise SystemExit(1)

if __name__=='__main__':main()
