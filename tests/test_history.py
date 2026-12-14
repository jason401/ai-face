import sys
import time
import unittest
from pathlib import Path
from unittest.mock import patch
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import isolate  # noqa: E402,F401  (temporary HOME for the whole test run)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'core'))
from aiface import history, moods  # noqa: E402


class HistoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        p = patch.object(history, 'FOLDER', Path(self.tmp.name) / 'history'); p.start(); self.addCleanup(p.stop)

    def test_summary_week_and_recent(self):
        noon = time.mktime((2026, 10, 4, 12, 0, 0, 0, 0, -1))
        for i, (who, mood) in enumerate([('claude', 'happy'), ('claude', 'thinking'), ('claude', 'happy'),
                                          ('gpt', 'sad'), ('user', 'calm')]):
            history.record(who, mood, noon + i * 60)
        history.record('claude', 'idea', noon - 86400)      # yesterday
        history.record('robot', 'happy', noon)              # ignored
        with (history.FOLDER / '2026-10-04.jsonl').open('a') as log:
            log.write('not json\n')
        s = history.summary('2026-10-04', moods.emotions())
        self.assertEqual(s['total'], 5)
        self.assertEqual(s['owners']['claude']['count'], 3)
        self.assertEqual(s['owners']['claude']['top'][0], dict(id='happy', name='행복', count=2))
        self.assertEqual(s['owners']['claude']['groups'], {'joy': 2, 'work': 1})
        self.assertEqual([e['owner'] for e in s['timeline']], ['claude', 'claude', 'claude', 'gpt', 'user'])
        w = history.week('2026-10-04')
        self.assertEqual(len(w), 7)
        self.assertEqual(w[-1], dict(day='2026-10-04', claude=3, gpt=1, other=0, user=1))
        self.assertEqual(w[-2]['claude'], 1)
        r = history.recent(3, noon + 600)
        self.assertEqual([e['emotion'] for e in r], ['calm', 'sad', 'happy'])
        self.assertEqual(history.summary('bad-day', [])['total'], 0)

    def test_ai_kinds_of_earlier_versions_count_as_other_apps(self):
        text = '{"t": 1790000000, "owner": "gone_kind", "emotion": "happy"}\n{"t": 1790000001, "owner": 3, "emotion": "sad"}'
        self.assertEqual([(e['owner'], e['emotion']) for e in history.decode_events(text)], [('other', 'happy')])

    def test_periods(self):
        # Sunday 2026-10-04 (week Mon 09-28 .. Sun 10-04), plus one change on 09-30 and one in March.
        noon = time.mktime((2026, 10, 4, 12, 0, 0, 0, 0, -1))
        for i, (who, mood) in enumerate([('claude', 'happy'), ('gpt', 'sad'), ('user', 'calm')]):
            history.record(who, mood, noon + i * 60)
        history.record('claude', 'idea', noon - 4 * 86400)
        history.record('gpt', 'happy', time.mktime((2026, 3, 15, 9, 0, 0, 0, 0, -1)))
        emotions = moods.emotions()
        self.assertEqual(history.period_range('week', '2026-10-04')[0].isoformat(), '2026-09-28')
        self.assertEqual(history.period_range('month', '2026-02-10')[1].isoformat(), '2026-02-28')
        d = history.period('day', '2026-10-04', emotions)
        self.assertEqual((d['total'], len(d['timeline']), d['rows']), (3, 3, []))
        w = history.period('week', '2026-10-01', emotions)
        self.assertEqual((w['start'], w['end'], w['total']), ('2026-09-28', '2026-10-04', 4))
        self.assertEqual([len(r['timeline']) for r in w['rows']], [0, 0, 1, 0, 0, 0, 3])
        self.assertEqual(w['owners']['claude']['count'], 2)
        m = history.period('month', '2026-10-20', emotions)
        self.assertEqual((len(m['rows']), m['total'], m['rows'][3]), (
            31, 3, dict(day='2026-10-04', claude=1, gpt=1, other=0, user=1,
                        app_counts=dict(claude_legacy=1, gpt=1, user=1))))
        y = history.period('year', '2026-06-01', emotions)
        self.assertEqual((len(y['rows']), y['total']), (12, 5))
        self.assertEqual(y['rows'][2], dict(day='2026-03', claude=0, gpt=1, other=0, user=0,
                                            app_counts=dict(gpt=1)))
        self.assertEqual(y['rows'][8]['claude'], 1)
        self.assertEqual(history.period('nonsense', '2026-10-04', emotions)['kind'], 'day')

    def test_picks_are_hand_picked_moods_once(self):
        now = time.time()
        for i, (who, mood) in enumerate([('user', 'happy'), ('claude', 'processing'), ('user', 'calm'),
                                          ('user', 'happy'), ('user', 'auto'), ('gpt', 'sad')]):
            history.record(who, mood, now - 600 + i)
        history.record('user', 'love', now - 3 * 86400)
        self.assertEqual(history.picks(5, {'happy', 'calm', 'love', 'sad'}, now), ['happy', 'calm', 'love'])
        self.assertEqual(history.picks(1, None, now), ['auto'])

    def test_clear(self):
        history.record('claude', 'happy', time.time() - 3 * 86400)
        history.record('gpt', 'sad')
        history.record('user', 'calm')
        self.assertEqual(history.clear(), 3)
        self.assertEqual(history.recent(10), [])
        self.assertEqual(history.clear(), 0)

    def test_prune(self):
        history.record('user', 'calm', time.time() - 500 * 86400)
        history.record('user', 'calm')
        history.prune()
        self.assertEqual(len(list(history.FOLDER.iterdir())), 1)


if __name__ == '__main__':
    unittest.main()
