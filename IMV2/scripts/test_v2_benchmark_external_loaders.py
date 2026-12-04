import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from v2_benchmark_external_loaders import ExternalLoaders, service_address


class ExternalLoaderTests(unittest.TestCase):
    def worker(self):
        worker = ExternalLoaders('lab', 'client:r1', '10.0.0.4', 60)
        worker.cid = '1' * 64
        return worker

    def test_stage_only_synthetic_client_inputs_and_rewrite_paths(self):
        w = self.worker()
        root = Path('/private/test-run')
        with patch.object(w, 'put') as put:
            w.prepare(root, root/'candidate', root/'actors/ca/cert.pem', root/'scenario.json', 2)
        self.assertEqual([call.args[0] for call in put.call_args_list],
                         [root/'actors/ca/cert.pem', root/'scenario.json', root/'part-0.jsonl', root/'part-1.jsonl'])
        args = ['local', '--host', w.address]
        paths = {'--credentials':'part-1.jsonl', '--ca-path':'ca.pem', '--scenario':'scenario.json',
                 '--report':'report-1.json', '--scenario-ready-path':'part-1-ready.json',
                 '--scenario-start-barrier-path':'scenario-start-barrier.json'}
        for flag in paths:
            args += [flag, str(root/'local-file')]
        launch = w.launch(args, 1)
        for flag, name in paths.items():
            self.assertEqual(launch[launch.index(flag)+1], '/work/'+name)
        self.assertNotIn(str(root/'local-file'), launch)
        self.assertEqual(launch[launch.index('--host')+1], w.address)

    def test_missing_report_is_distinct_from_failed_transport(self):
        with TemporaryDirectory() as directory:
            w = self.worker()
            w.output = Path(directory)
            with patch('subprocess.run', return_value=subprocess.CompletedProcess([],42)):
                self.assertFalse(w.receive('report-1.json'))
                with self.assertRaises(RuntimeError):
                    w.receive('part-1-ready.json', required=True)
            with patch('subprocess.run', return_value=subprocess.CompletedProcess([],1)):
                with self.assertRaises(RuntimeError): w.receive('report-1.json')
            self.assertEqual(list(w.output.iterdir()), [])

    def test_reject_non_lab_listener_and_refuse_to_remove_other_container(self):
        for ip in ('0.0.0.0','127.0.0.1','1.1.1.1','224.0.0.1','::1'):
            with self.assertRaises(ValueError): service_address(ip)
        with TemporaryDirectory() as directory:
            w = self.worker()
            w.output = Path(directory)
            w.attempted = True
            with patch('subprocess.check_output', return_value='2'*64), patch('subprocess.run') as remove:
                with self.assertRaisesRegex(RuntimeError, 'cleanup unconfirmed'): w.close()
                remove.assert_not_called()
            self.assertFalse(json.loads((w.output/'external-loaders.json').read_text())['cleanupConfirmed'])


if __name__ == '__main__':
    unittest.main()
