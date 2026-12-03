import copy
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import run_v2_actor_realtime_benchmark as benchmark
from v2_benchmark_remote_process import colima_loader_command, gateway_metrics, stop_colima_loaders, validate_deployment


def configuration():
    def node(profile, address, dns):
        return dict(profile='imv2-growth-'+profile, host=address, managementHost=address, dns=dns+'.imv2.test')
    infra=node('infra','192.168.5.4','account')
    processes={name:dict(infra) for name in ('account','placement-a','placement-b','placement-c','edge-0','edge-1')}
    for i in range(2):
        processes[f'gateway-{i}']=node(f'node{i}',f'192.168.5.{10+i}',f'gateway-{i}')
        processes[f'load-{i}']=node('loader','192.168.5.20','loader')
    return dict(processes=processes, runtime='/private/runtime', postgresHost='192.168.5.4')


def dedicated_configuration():
    config = configuration()
    processes = config['processes']
    for role in ('placement-a', 'placement-b', 'placement-c'):
        del processes[role]
    processes['room-core'] = dict(profile='imv2-growth-room-core', host='192.168.5.30',
                                  managementHost='192.168.5.30', dns='room-core.imv2.test')
    return config


class RemoteDeploymentTests(unittest.TestCase):
    def test_split_loader_mounts_only_its_inputs_and_report_directory(self):
        binary = Path('/shared/build/IMV2GatewayLoadGenerator')
        credential = Path('/shared/run/part-3.jsonl')
        output = Path('/shared/run/candidate')
        command = colima_loader_command(('test-vm', 'test-image'), [str(binary), '--port', '18443'],
                                       inputs=(credential,), output=output, run_id='run-identifier')
        mounts = [command[i + 1] for i, item in enumerate(command) if item == '--mount']
        self.assertEqual(mounts, [f'type=bind,src={binary},dst={binary},readonly',
                                  f'type=bind,src={credential},dst={credential},readonly',
                                  f'type=bind,src={output},dst={output}'])
        self.assertEqual(command[-3:], ['test-image', '--port', '18443'])
        self.assertIn('imv2.benchmark.loader-run=run-identifier', command)

    def test_split_loader_cleanup_selects_only_the_current_run(self):
        with patch('v2_benchmark_remote_process.subprocess.check_output', return_value='owned\n') as query, \
             patch('v2_benchmark_remote_process.subprocess.run') as stop:
            self.assertEqual(stop_colima_loaders(('test-vm', 'test-image'), 'run-identifier'), 1)
        self.assertEqual(query.call_args.args[0], ['docker', '--context', 'colima-test-vm', 'ps', '-q',
            '--filter', 'label=imv2.benchmark.loader-run=run-identifier'])
        self.assertEqual(stop.call_args.args[0], ['docker', '--context', 'colima-test-vm', 'stop', '--timeout', '8', 'owned'])

    def test_independent_business_vms(self):
        validate_deployment(configuration(),2,2)

    def test_rejects_same_vm_disguised_as_two_servers(self):
        config=configuration()
        config['processes']['gateway-1']['profile']=config['processes']['gateway-0']['profile']
        with self.assertRaises(ValueError):validate_deployment(config,2,2)

    def test_rejects_loopback_business_network(self):
        config=configuration();config['processes']['gateway-0']['host']='127.0.0.1'
        with self.assertRaises(ValueError):validate_deployment(config,2,2)

    def test_account_edge_requires_local_upstream(self):
        config=configuration();config['processes']['edge-0']=copy.deepcopy(config['processes']['gateway-0'])
        with self.assertRaises(ValueError):validate_deployment(config,2,2)

    def test_loader_cannot_consume_business_vm_budget(self):
        config=configuration();config['processes']['load-0']=copy.deepcopy(config['processes']['gateway-0'])
        with self.assertRaises(ValueError):validate_deployment(config,2,2)

    def test_dedicated_core_does_not_require_placement_services(self):
        validate_deployment(dedicated_configuration(), 2, 2, dedicated_room_core=True)

    def test_core_requires_its_own_vm_and_address(self):
        config = dedicated_configuration()
        config['processes']['room-core']['host'] = config['processes']['gateway-0']['host']
        with self.assertRaisesRegex(ValueError, 'own VM and address'):
            validate_deployment(config, 2, 2, dedicated_room_core=True)

    def test_loaders_cannot_share_core_account_or_postgres(self):
        config = dedicated_configuration()
        for role in ('room-core', 'account'):
            with self.subTest(role=role):
                config['processes']['load-0'] = dict(config['processes'][role])
                with self.assertRaisesRegex(ValueError, 'load generators'):
                    validate_deployment(config, 2, 2, dedicated_room_core=True)
        config = dedicated_configuration()
        config['postgresHost'] = config['processes']['load-0']['host']
        with self.assertRaisesRegex(ValueError, 'PostgreSQL endpoints'):
            validate_deployment(config, 2, 2, dedicated_room_core=True)

    def test_core_metrics_are_read_in_core_vm(self):
        with tempfile.TemporaryDirectory() as temporary:
            deployment = Path(temporary) / 'deployment.json'
            deployment.write_text(json.dumps(dedicated_configuration()))
            args = SimpleNamespace(server_deployment=deployment, metrics_port=20560)
            with patch('v2_benchmark_remote_process.subprocess.check_output', return_value='core ready') as read:
                self.assertEqual(gateway_metrics(args, 2, node_name='room-core'), 'core ready')
            command = read.call_args.args[0]
            self.assertEqual(command[:4], ['colima', '-p', 'imv2-growth-room-core', 'ssh'])
            self.assertIn('127.0.0.1:20562/metrics', command[-1])

    def test_remote_single_core_can_use_formal_workload_preflight(self):
        class FixtureVerificationReached(Exception):
            pass

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            config = dedicated_configuration()
            processes = config['processes']
            for index in range(2, 6):
                address = f'192.168.5.{10 + index}'
                processes[f'gateway-{index}'] = dict(profile=f'imv2-growth-node{index}', host=address,
                    managementHost=address, dns=f'gateway-{index}.imv2.test')
                processes[f'edge-{index}'] = dict(processes['account'])
            for index in range(2, 12):
                processes[f'load-{index}'] = dict(processes['load-0'])
            deployment = root / 'deployment.json'
            deployment.write_text(json.dumps(config))
            scenario = root / 'scenario.json'
            scenario.write_text(json.dumps(dict(phases=[dict(name='rate-10000', durationSeconds=90,
                                                             messagesPerSecond=10000)])))
            argv = ['benchmark', '--server-deployment', str(deployment), '--dedicated-room-core',
                    '--shared-postgres', '--scenario', str(scenario), '--fixture', str(root / 'fixture'),
                    '--output-dir', str(root / 'result'), '--candidate-binary', str(root / 'gateway'),
                    '--candidate-account-binary', str(root / 'account'), '--loader-binary', str(root / 'loader')]
            with patch.object(sys, 'argv', argv), \
                 patch.object(benchmark.shutil, 'which', return_value='/usr/bin/psql'), \
                 patch.object(benchmark, 'verify_fixture', side_effect=FixtureVerificationReached), \
                 self.assertRaises(FixtureVerificationReached):
                benchmark.main()


if __name__=='__main__':unittest.main()
