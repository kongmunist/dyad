import json
from pathlib import Path
import sqlite3
import tempfile
import unittest

from typing_activity import TypingRhythm, is_non_typing_context, typing_context_lookup
from server import read_timing_metrics, read_input_activity


class TypingRhythmTests(unittest.TestCase):
    def feed(self, codes, spacing=100, flags=0):
        rhythm = TypingRhythm(require_burst=True)
        return [sample for i, code in enumerate(codes)
                for sample in rhythm.push(i * spacing, i * spacing * 1_000_000, code, flags)]

    def test_varied_text_burst_retains_early_intervals_once(self):
        samples = self.feed([0, 1, 2, 0, 1, 2, 0])
        self.assertEqual([s[0] for s in samples], [100, 200, 300, 400, 500, 600])
        self.assertEqual([s[2] for s in samples], [100] * 6)

    def test_sparse_choices_repetition_shortcuts_and_navigation_are_not_typing(self):
        for codes, spacing, flags in [([18, 19] * 10, 100, 0), ([0] * 20, 100, 0),
                ([0, 1, 2, 3, 4], 2100, 0), ([0, 1, 2, 3, 4], 100, 1 << 20),
                ([123, 124] * 10, 100, 0), ([0, 1, 2], 100, 0)]:
            self.assertEqual(self.feed(codes, spacing, flags), [])

    def test_navigation_repeats_and_context_changes_break_bursts(self):
        for breaker in ('navigation', 'repeat', 'context'):
            rhythm = TypingRhythm(require_burst=True)
            for i, code in enumerate([0, 1, 2, 3]):
                self.assertEqual(rhythm.push(i*100, i*100_000_000, code), [])
            if breaker == 'navigation': rhythm.push(400, 400_000_000, 124)
            elif breaker == 'repeat': rhythm.push(400, 400_000_000, 0, repeat=True)
            else: rhythm.push(400, 400_000_000, 4, context=2)
            self.assertEqual(rhythm.push(500, 500_000_000, 5), [])

    def test_default_retains_real_short_and_low_diversity_text(self):
        # Physical positions for a two-character reply, "hi"; no text is decoded.
        rhythm = TypingRhythm()
        self.assertEqual(rhythm.push(0, 0, 4), [])
        self.assertEqual(rhythm.push(100, 100_000_000, 34), [(100, 100_000_000, 100)])
        rhythm = TypingRhythm()
        samples = [s for i, code in enumerate([0, 1, 0, 1, 0])
                   for s in rhythm.push(i*100, i*100_000_000, code)]
        self.assertEqual(len(samples), 4)

    def test_task_titles_are_excluded_without_excluding_all_localhost_pages(self):
        for browser in ('com.google.Chrome', 'com.operasoftware.OperaGX'):
            self.assertTrue(is_non_typing_context(dict(bundleID=browser, title='Face Search — RealVisXL V5')))
            self.assertTrue(is_non_typing_context(dict(bundleID=browser, title='Jstris - Browser')))
            self.assertFalse(is_non_typing_context(dict(bundleID=browser, title='Notes', document='http://localhost:8766/')))
        self.assertFalse(is_non_typing_context(dict(app='Editor', title='Face Search implementation')))

    def test_real_metrics_exclude_task_and_game_even_with_mouse_filter_off(self):
        start = 1792600000000
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            db = sqlite3.connect(root/'2026-10.sqlite')
            db.row_factory = sqlite3.Row
            db.executescript('''CREATE TABLE contexts(id INTEGER PRIMARY KEY,json TEXT);
                CREATE TABLE events(id INTEGER PRIMARY KEY, session_id INTEGER, seq INTEGER,
                    epoch_ms INTEGER, source_ns INTEGER, kind INTEGER, context_id INTEGER,
                    detail TEXT, key_code INTEGER, flags INTEGER, is_repeat INTEGER);''')
            for i, title in enumerate(('Notes', 'Face Search — RealVisXL V5', 'Jstris'), 1):
                db.execute('INSERT INTO contexts VALUES (?,?)', (i, json.dumps(dict(
                    app='Google Chrome', bundleID='com.google.Chrome', title=title, windowToken=i))))
            seq = 0
            def add(offset, kind, context=None, code=None, detail=None):
                nonlocal seq
                seq += 1
                db.execute('INSERT INTO events VALUES (?,1,?,?,?,?,?,?,?,0,0)',
                           (seq, seq, start+offset, offset*1000000, kind, context, detail, code))
            add(-100, 1, context=1)  # Foreground evidence predates the requested range.
            for i, code in enumerate([0, 1, 2, 3, 4]): add(i*100, 2, code=code)
            add(500, 1, context=2)
            for i, code in enumerate([0, 1, 2, 3, 4]): add(600+i*100, 2, code=code)
            add(1100, 1, context=3)
            for i, code in enumerate([0, 1, 2, 3, 4]): add(1200+i*100, 2, code=code)
            add(1700, 1, context=1)
            for i, code in enumerate([0, 1, 0, 1, 0, 1]): add(1800+i*100, 2, code=code)
            add(2400, 4, detail='sleep')
            db.commit()
            lookup = typing_context_lookup(db, start+10000)
            self.assertEqual(lookup(1, seq), 0)
            db.close()
            for exclude_mouse in (True, False):
                result = read_timing_metrics(root, start, start+10000, exclude_mouse)
                self.assertEqual(result['errors'], [])
                self.assertEqual(result['series']['key_interval'][0]['count'], 9)  # Four text intervals plus five short/repetitive text candidates.
                self.assertEqual(result['series']['key_interval'][0]['mean'], 100)
            # Raw activity remains auditable; none of the 21 key downs are erased.
            raw = read_input_activity(root, start, start+10000, False)
            self.assertEqual(raw['errors'], [])
            self.assertEqual(raw['totals']['keys'], 21)


if __name__ == '__main__':
    unittest.main()
