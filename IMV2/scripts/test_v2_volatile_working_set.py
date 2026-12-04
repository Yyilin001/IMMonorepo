import json
import unittest
import uuid

from run_v2_actor_realtime_benchmark import select_paired_senders


class PairedWorkingSetTests(unittest.TestCase):
    def test_online_is_independent_of_sending_rooms(self):
        rows = [dict(userID=str(uuid.UUID(int=i+1)), targetRoomIDs=[str(uuid.UUID(int=i//2+20))])
                for i in range(8)]
        lines = [json.dumps(row) for row in rows]
        selected, summary = select_paired_senders(lines, 2, 2)
        self.assertEqual(summary, dict(online=8, eligibleSenders=4, activeRooms=2, fixtureRooms=4))
        for i, line in enumerate(selected):
            row = json.loads(line)
            self.assertEqual(row.pop('benchmarkSendEligible'), i < 4)
            self.assertEqual(row, rows[i])
        for count in (0, 5):
            with self.assertRaises(ValueError):
                select_paired_senders(lines, count, 2)
        with self.assertRaises(ValueError):
            select_paired_senders(lines, 1, 4)
        with self.assertRaises(ValueError):
            select_paired_senders(lines[:1] + lines, 2, 2)
