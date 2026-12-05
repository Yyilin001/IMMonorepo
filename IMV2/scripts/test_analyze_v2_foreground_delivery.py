import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from analyze_v2_foreground_delivery import analyze


class ForegroundDeliveryTest(unittest.TestCase):
    def test_peer_recovery_and_missing_do_not_become_successful_live_deliveries(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'run/candidate').mkdir(parents=True)
            (root / 'traces').mkdir()
            (root / 'run/candidate/report-0.json').write_text(json.dumps({'scenarioPhases':[{
                'name':'rate-10000','startedAtUnixMilliseconds':1,'endedAtUnixMilliseconds':2}]}))
            room = '00abcdef'
            fixture = root / 'fixture'
            fixture.write_text(''.join(json.dumps({'userID':u,'targetRoomIDs':[room]})+'\n'
                                       for u in ['sender','peer']))
            def trace(name, lines):
                (root / 'traces' / ('delivery-'+name+'.tsv')).write_text(''.join(
                    f'{t}\t{s}\t{room}\t{seq}\t{user}\n' for t,s,seq,user in lines))
            trace('core', [(1010,'commit',1,'sender'),(1020,'send',1,'f1'),(1100,'commit',2,'sender'),
                           (1150,'commit',3,'sender'),(1200,'commit',4,'sender')])
            trace('gw', [(1030,'gateway',1,'f1'),(1050,'offer',1,'peer')])
            trace('load', [(1060,'live',1,'peer'),(1070,'cursor',1,'peer'),(1110,'live',2,'sender'),
                           (2010,'pull',2,'peer'),(2020,'cursor',2,'peer'),(2040,'live',4,'peer'),
                           (2050,'pull',3,'peer'),(2060,'cursor',4,'peer')])
            facts = analyze(root,fixture)
            self.assertEqual(facts['counts']['committed'],4)
            self.assertEqual(facts['counts']['peerBodyAfterStop'],3)
            self.assertEqual(facts['counts']['first_live'],2)
            self.assertEqual(facts['counts']['first_pull'],2)
            self.assertEqual(facts['stages']['sendToGateway']['p99MS'],.01)
            self.assertEqual(facts['stages']['bodyToCursor']['n'],4)
            trace('load', [(1110,'live',2,'sender')])
            facts = analyze(root,fixture)
            self.assertEqual(facts['counts']['missingPeerBody'],4)
            self.assertNotIn('commitToBody',facts['stages'])


if __name__ == '__main__':
    unittest.main()
