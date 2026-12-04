"""One disposable Linux container for all partitions on an explicit Docker context.

The loader is baked into the image. Only the synthetic credentials for each
partition, public CA and scenario are staged. No shared filesystem or business
traffic through Docker/SSH is required.
"""
import ipaddress
import json
import os
from pathlib import Path
import re
import select
import subprocess
import tempfile
import time
import uuid

BINARY = '/usr/local/bin/IMV2GatewayLoadGenerator'
WORK = '/work'
LABEL = 'imv2.benchmark.external-loader-run'
CLOCK_BOUND_MS = 50


def service_address(value):
    ip = ipaddress.IPv4Address(value)
    if not any(ip in subnet for subnet in (ipaddress.IPv4Network('10.0.0.0/8'),
            ipaddress.IPv4Network('172.16.0.0/12'), ipaddress.IPv4Network('192.168.0.0/16'))):
        raise ValueError('expected the RFC 1918 address of the service host test interface')
    return str(ip)


class ExternalLoaders:
    def __init__(self, context, image, address, timeout):
        if not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_.-]*', context) or not image or image[0] == '-':
            raise ValueError('invalid Docker context or loader image')
        self.address = service_address(address)
        self.docker = ['docker', '--context', context]
        self.context, self.image = context, image
        self.watchdog = int(timeout) + 900
        self.run_id = uuid.uuid4().hex
        self.cid = None
        self.attempted = False
        self.evidence = dict(context=context, runID=self.run_id, serviceAddress=self.address,
                             watchdogSeconds=self.watchdog, physicalSeparation='not_verified_by_runner')
        self.output = None

    def start(self, expected_hash):
        self.attempted = True
        cid = subprocess.check_output(self.docker + ['run', '-d', '--rm', '--pull=never', '--network=host',
            '--name', 'imv2-load-'+self.run_id, '--label', LABEL+'='+self.run_id,
            '--read-only', '--user', '65534:65534', '--cap-drop=ALL', '--security-opt=no-new-privileges',
            '--ulimit', 'nofile=200000:200000', '--tmpfs', '/work:rw,nosuid,nodev,noexec,mode=0700,uid=65534,gid=65534',
            '--tmpfs', '/tmp:rw,nosuid,nodev,mode=1777', '--workdir', WORK, '--entrypoint', 'sleep',
            self.image, str(self.watchdog)], text=True, timeout=60).strip()
        if not re.fullmatch('[0-9a-f]{64}', cid):
            raise RuntimeError('Docker did not return a full loader container ID')
        self.cid = cid
        self.evidence['imageID'] = subprocess.check_output(self.docker + ['inspect','-f','{{.Image}}',cid],
                                                            text=True,timeout=15).strip()
        actual = self.capture(['sha256sum', BINARY]).decode().split()[0]
        if actual != expected_hash:
            raise ValueError('loader image binary differs from --loader-binary')
        self.evidence['binarySHA256'] = actual
        self.clock_check('preflightClock')
        return json.loads(self.capture([BINARY,'--describe-message-transport']))

    def command(self, argv, *, stdin=False):
        if not self.cid:
            raise RuntimeError('no live external loader container')
        return self.docker + ['exec'] + (['-i'] if stdin else []) + [self.cid, *argv]

    def capture(self, argv):
        return subprocess.check_output(self.command(argv), timeout=15)

    def clock_check(self, phase):
        # Start one shell first, then bound skew including only the actual probe round trips.
        samples = []
        command = self.command(['sh','-ec','echo ready; while read tick; do date +%s%3N; done'],stdin=True)
        with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as probe:
            def read():
                if not select.select([probe.stdout], [], [], 10)[0]:
                    raise TimeoutError('loader clock probe timed out')
                return probe.stdout.readline().strip()
            try:
                if read() != b'ready': raise RuntimeError('loader clock probe failed')
                for _ in range(3):
                    ns = time.monotonic_ns()
                    before = time.time_ns()/1e6
                    probe.stdin.write(b'tick\n')
                    probe.stdin.flush()
                    remote = int(read())
                    after = time.time_ns()/1e6
                    if abs((after-before) - (time.monotonic_ns()-ns)/1e6) > 5:
                        raise RuntimeError('controller wall clock changed during clock check')
                    samples.append((after-before, remote-after, remote+1-before))
                probe.stdin.close()
                if probe.wait(timeout=10): raise RuntimeError('loader clock probe failed')
            finally:
                if probe.poll() is None: probe.kill()
        rtt, lower, upper = min(samples)
        self.evidence[phase] = dict(roundTripMs=round(rtt,3), lowerOffsetMs=round(lower,3),
                                    upperOffsetMs=round(upper,3))
        if lower < -CLOCK_BOUND_MS or upper > CLOCK_BOUND_MS:
            raise RuntimeError(f'{phase}: cannot bound loader clock offset within {CLOCK_BOUND_MS} ms')

    def put(self, src, name):
        if not re.fullmatch(r'[a-z0-9][a-z0-9.-]*',name):
            raise ValueError('invalid run-local filename')
        # Same-directory rename. A reader can never observe a partial start barrier.
        command = self.command(['sh','-ec','umask 077; cat > "$1.tmp" && mv "$1.tmp" "$1"','sh',name],stdin=True)
        with Path(src).open('rb') as f:
            subprocess.run(command,stdin=f,check=True,timeout=180)

    def prepare(self, root, directory, ca, scenario, parts):
        self.output = directory
        self.put(ca,'ca.pem')
        self.put(scenario,'scenario.json')
        for i in range(parts):
            self.put(root/f'part-{i}.jsonl', f'part-{i}.jsonl')

    def launch(self, argv, i):
        cmd = list(argv)
        cmd[0] = BINARY
        for flag,name in [('--credentials',f'part-{i}.jsonl'),('--ca-path','ca.pem'),('--scenario','scenario.json'),
                          ('--report',f'report-{i}.json'),('--scenario-ready-path',f'part-{i}-ready.json'),
                          ('--scenario-start-barrier-path','scenario-start-barrier.json')]:
            cmd[cmd.index(flag)+1] = WORK+'/'+name
        return self.command(cmd)

    def ready(self, parts):
        # One listing per poll for all partitions. Files are published atomically by Swift.
        completed = set(self.capture(['sh','-ec','for f in part-*-ready.json; do test ! -f "$f" || echo "$f"; done']).decode().splitlines())
        expected = [f'part-{i}-ready.json' for i in range(parts)]
        if not set(expected).issubset(completed):
            return False
        for name in expected:
            self.receive(name,required=True)
        return True

    def receive(self, name, *, required=False):
        if not re.fullmatch(r'(?:part-[0-9]+-ready\.json|report-[0-9]+\.json(?:\.messages\.csv)?)',name):
            raise ValueError('unexpected loader artifact')
        path = self.output/name
        with tempfile.NamedTemporaryFile(dir=self.output,delete=False) as tmp:
            try:
                status = subprocess.run(self.command(['sh','-c','test -f "$1" || exit 42; exec cat "$1"',
                                                       'sh',name]),stdout=tmp,timeout=180).returncode
                if status == 42 and not required:
                    return False
                if status: raise RuntimeError(f'could not collect {name}: exit {status}')
                tmp.flush()
                os.replace(tmp.name,path)
                return True
            finally:
                Path(tmp.name).unlink(missing_ok=True)

    def collect(self, parts, audit=False):
        for i in range(parts):
            self.receive(f'report-{i}.json')
            if audit: self.receive(f'report-{i}.json.messages.csv')

    def close(self):
        if not self.attempted: return
        try:
            # Resolve the random ownership label even if the start reply was lost.
            owned = subprocess.check_output(self.docker+['ps','-aq','--no-trunc','--filter',
                                            'label='+LABEL+'='+self.run_id],text=True,timeout=20).split()
            if len(owned)>1 or any(not re.fullmatch('[0-9a-f]{64}',i) or (self.cid and i!=self.cid) for i in owned):
                raise RuntimeError('unexpected external container ownership')
            if owned: subprocess.run(self.docker+['rm','-f',owned[0]],check=True,stdout=subprocess.DEVNULL,timeout=30)
            self.evidence['cleanupConfirmed'] = True
            self.attempted = False
        except (OSError,RuntimeError,subprocess.SubprocessError) as e:
            self.evidence['cleanupConfirmed'] = False
            raise RuntimeError('external loader cleanup unconfirmed; inspect run label '+LABEL+'='+self.run_id) from e
        finally:
            if self.output:
                with (self.output/'external-loaders.json').open('x') as f:
                    os.fchmod(f.fileno(),0o600)
                    json.dump(self.evidence,f,indent=2)
                    f.write('\n')
            self.cid = None
