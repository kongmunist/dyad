"""Unit tests for viewer/focus_analysis.py taxonomy sync and scripts/dyad-agent-stop-hook."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import focus_analysis as fa

ROOT = Path(__file__).resolve().parents[1]


class FocusAnalysisSyncTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp_cfg = tempfile.TemporaryDirectory()
        cfg_path = Path(cls._tmp_cfg.name) / 'personal.json'
        cfg_path.write_text(json.dumps({
            'focus': {
                'creationApps': ['workbench'],
                'creationBundleIDs': ['org.example.workbench'],
                'creationDomains': ['ops.example.com'],
                'shipApps': ['workbench'],
                'shipDomains': ['ops.example.com'],
                'aiApps': ['workbench'],
                'brandKeywords': ['acme'],
                'priorityMessageThreads': [{'keyword': 'opsbot', 'label': 'OpsBot'}],
                'domainTitleAliases': {'opsbot': 'ops.example.com'},
            }
        }), encoding='utf-8')
        cls._prev_cfg = os.environ.get('DYAD_PERSONAL_CONFIG')
        os.environ['DYAD_PERSONAL_CONFIG'] = str(cfg_path)

    @classmethod
    def tearDownClass(cls):
        if cls._prev_cfg is None:
            os.environ.pop('DYAD_PERSONAL_CONFIG', None)
        else:
            os.environ['DYAD_PERSONAL_CONFIG'] = cls._prev_cfg
        cls._tmp_cfg.cleanup()
    def test_domain_precedence_aws_vs_amazon_and_comms_subdomains(self):
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://aws.amazon.com/console', 'AWS')[0], 'creation')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://us-west-2.console.aws.amazon.com/ec2', 'EC2')[0], 'creation')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://www.amazon.com/dp/B001', 'Shop')[0], 'distraction')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://mail.google.com/mail/u/1/', 'Mail')[0], 'comms')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://meet.google.com/abc', 'Meet')[0], 'comms')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://message.alibaba.com/inbox', 'Chat')[0], 'comms')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://www.alibaba.com/product/1', 'Alibaba')[0], 'creation')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://studio.youtube.com/channel/1', 'Studio')[0], 'creation')
        self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://www.youtube.com/watch?v=1', 'Video')[0], 'distraction')

    def test_codex_desktop_and_added_apps_and_domains(self):
        cat, label = fa.classify_segment('ChatGPT', 'com.openai.codex', None, 'Demo PCB')
        self.assertEqual(cat, 'creation')
        self.assertEqual(label, 'Codex')

        for app, bid in (
            ('PCB Editor', 'org.kicad.pcbnew'),
            ('Schematic Editor', 'org.kicad.eeschema'),
            ('KiCad', 'org.kicad.kicad'),
            ('FreeCAD', 'org.freecad.FreeCAD'),
            ('Joulescope', 'com.jetperch.joulescope'),
            ('Antigravity', 'com.google.antigravity'),
        ):
            self.assertEqual(fa.classify_segment(app, bid, None, 'Proj')[0], 'creation', app)

        self.assertEqual(fa.classify_segment('Zoom', 'us.zoom.xos', None, 'Call')[0], 'comms')
        self.assertTrue(fa.is_browser('Mullvad Browser', 'net.mullvad.mullvadbrowser'))
        self.assertEqual(fa.classify_segment('Mullvad Browser', 'net.mullvad.mullvadbrowser', 'https://github.com/org/repo', 'GitHub')[0], 'creation')

        for host in (
            'app.mercury.com', 'app.mercury.com', 'app.kit.com', 'cousinsuk.com',
            'alibaba.com', 'sunra.ai', 'dashboard.stripe.com', 'app.gusto.com',
            'ship.pirateship.com', 'app.openseo.so', 'ops.example.com', 'foo.vercel.app',
            'chatgpt.site', 'admin.openai.com', 'us.posthog.com', 'business.facebook.com',
        ):
            self.assertEqual(fa.classify_segment('Google Chrome', 'com.google.Chrome', f'https://{host}/', 'Work')[0], 'creation', host)

    def test_messages_empty_title_without_role_is_transient_noise(self):
        self.assertTrue(fa.is_transient_noise('Messages', 'com.apple.MobileSMS', None, '', role=None))
        self.assertTrue(fa.is_transient_noise('Messages', 'com.apple.MobileSMS', None, None, role=None))
        self.assertFalse(fa.is_transient_noise('Messages', 'com.apple.MobileSMS', None, 'OpsBot', role='AXWindow'))
        self.assertFalse(fa.is_transient_noise('Messages', 'com.apple.MobileSMS', None, '', role='AXWindow'))

    def test_agent_stop_hook_emits_session_pid_tty_and_strips_braille_title(self):
        hook = ROOT / 'scripts' / 'dyad-agent-stop-hook'
        with tempfile.TemporaryDirectory() as td:
            env = {k: v for k, v in os.environ.items() if k not in ('CAPTAIN_MANAGED', 'DYAD_SKIP_HOOK')}
            env.update(DYAD_AGENT_EVENTS_DIR=td, TERM_PROGRAM='ghostty')
            payload = {
                'cwd': '/Users/user/Downloads',
                'conversationId': 'ef061dc8-493e-40dd-b570-8038ef1750b7',
                'title': '⠋ Audit Dyad',
                'terminationReason': 'NO_TOOL_CALL',
            }
            res = subprocess.run(
                [sys.executable, str(hook), '--agent', 'antigravity'],
                input=json.dumps(payload),
                text=True,
                capture_output=True,
                env=env,
                timeout=5,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), '{}')
            files = list(Path(td).glob('*.json'))
            self.assertEqual(len(files), 1)
            event = json.loads(files[0].read_text(encoding='utf-8'))
            self.assertEqual(event['agent'], 'antigravity')
            self.assertEqual(event['sessionID'], 'ef061dc8-493e-40dd-b570-8038ef1750b7')
            self.assertEqual(event['windowTitle'], 'Audit Dyad')
            self.assertGreater(event.get('pid', 0), 1)

    def test_taxonomy_brand_channel_and_distraction_domains(self):
        self.assertEqual(
            fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://www.youtube.com/@Acme', 'youtube.com/@Acme')[0],
            'creation',
        )
        self.assertEqual(
            fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://accountscenter.instagram.com/profiles', 'Accounts Center')[0],
            'creation',
        )
        self.assertEqual(
            fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://www.reddit.com/r/all', 'Reddit')[0],
            'distraction',
        )
        self.assertEqual(
            fa.classify_segment('Google Chrome', 'com.google.Chrome', 'https://teams.microsoft.com/v2/', 'Teams')[0],
            'comms',
        )

    def test_founder_3vectors_archetypes_and_range_invariance(self):
        import datetime
        # Day 1 (clean deep researcher): 2.5h uninterrupted Docs + arXiv + Claude, zero distraction
        d1_base = int(datetime.datetime(2026, 11, 15, 10, 0, 0).timestamp() * 1000)
        d1_segs = [
            {'start': d1_base, 'end': d1_base + 55 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://docs.google.com/document/d/1', 'title': 'Hardware Agent Loop'}},
            {'start': d1_base + 55 * 60_000, 'end': d1_base + 110 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://arxiv.org/abs/2501.00001', 'title': 'Paper'}},
            {'start': d1_base + 110 * 60_000, 'end': d1_base + 165 * 60_000, 'context': {'state': 'active', 'app': 'Claude', 'bundleID': 'com.anthropic.claudefordesktop', 'title': 'Claude'}},
        ]
        # Day 2 (messy shipper): 3h OpsBot + Superhuman + KiCad interrupted repeatedly by YouTube & Jstris derailments
        d2_base = int(datetime.datetime(2026, 11, 16, 10, 0, 0).timestamp() * 1000)
        d2_segs = [
            {'start': d2_base, 'end': d2_base + 10 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://ops.example.com/', 'title': 'OpsBot'}},
            {'start': d2_base + 10 * 60_000, 'end': d2_base + 22 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://www.youtube.com/watch?v=abc', 'title': 'YouTube'}},
            {'start': d2_base + 22 * 60_000, 'end': d2_base + 30 * 60_000, 'context': {'state': 'active', 'app': 'Superhuman', 'bundleID': 'com.superhuman.electron', 'title': 'Superhuman'}},
            {'start': d2_base + 30 * 60_000, 'end': d2_base + 40 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://jstris.jezevec10.com/', 'title': 'Jstris'}},
            {'start': d2_base + 40 * 60_000, 'end': d2_base + 130 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://ops.example.com/', 'title': 'OpsBot'}},
            {'start': d2_base + 130 * 60_000, 'end': d2_base + 150 * 60_000, 'context': {'state': 'active', 'app': 'Google Chrome', 'bundleID': 'com.google.Chrome', 'document': 'https://www.youtube.com/watch?v=def', 'title': 'YouTube'}},
            {'start': d2_base + 150 * 60_000, 'end': d2_base + 210 * 60_000, 'context': {'state': 'active', 'app': 'KiCad', 'bundleID': 'org.kicad.kicad', 'title': 'PCB'}},
            {'start': d2_base + 210 * 60_000, 'end': d2_base + 250 * 60_000, 'context': {'state': 'active', 'app': 'Superhuman', 'bundleID': 'com.superhuman.electron', 'title': 'Superhuman'}},
        ]

        r_single = fa.compute_founder_vectors(d1_segs, d1_base - 3600_000, d1_base + 6 * 3600_000, day_start_minutes=420)
        r_multi = fa.compute_founder_vectors(d1_segs + d2_segs, d1_base - 3600_000, d2_base + 6 * 3600_000, day_start_minutes=420)
        self.assertEqual(len(r_single['daily']), 1)
        self.assertEqual(len(r_multi['daily']), 2)
        day1_s = r_single['daily'][0]
        day1_m, day2_m = r_multi['daily']

        # Fixed anchors: Day 1 scores must be identical in 1-day vs multi-day range!
        self.assertEqual(day1_s['flow'], day1_m['flow'])
        self.assertEqual(day1_s['external'], day1_m['external'])
        self.assertEqual(day1_s['research'], day1_m['research'])

        # Clean Researcher vs Messy Shipper separation
        self.assertGreater(day1_m['flow'], day2_m['flow'] + 20)
        self.assertGreater(day1_m['research'], 50.0)
        self.assertGreater(day2_m['external'], day1_m['external'])
        self.assertGreaterEqual(day2_m['derails_n'], 2)
        self.assertGreaterEqual(day2_m['yt_tet_breaks'], 2)

        # Single-day range emits hourly intraday progression ending at the day's scores
        self.assertGreaterEqual(len(r_single['intraday']), 3)
        self.assertEqual(r_single['intraday'][-1]['flow'], day1_s['flow'])
        self.assertEqual(r_single['intraday'][-1]['external'], day1_s['external'])
        self.assertEqual(r_single['intraday'][-1]['research'], day1_s['research'])
        self.assertGreater(r_single['intraday'][-1]['research'], r_single['intraday'][0]['research'])

    def test_custom_workbench_classified_as_creation_and_vectors(self):
        import datetime
        self.assertEqual(fa.classify_segment('Workbench', 'org.example.workbench', None, 'Workbench'), ('creation', 'Workbench'))
        base = int(datetime.datetime(2026, 12, 16, 10, 0, 0).timestamp() * 1000)
        segs = [
            {'start': base, 'end': base + 90 * 60_000, 'context': {'state': 'active', 'app': 'Workbench', 'bundleID': 'org.example.workbench', 'title': 'Workbench'}},
        ]
        res = fa.compute_founder_vectors(segs, base - 3600_000, base + 3 * 3600_000, day_start_minutes=420)
        day = res['daily'][0]
        self.assertGreater(day['flow'], 60.0)
        self.assertGreater(day['ship_ops_m'], 80.0)
        self.assertGreater(day['ai_explore_m'], 80.0)


if __name__ == '__main__':
    unittest.main()
