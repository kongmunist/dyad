import plistlib
import tempfile
from pathlib import Path
import unittest
from top_actions import (COMMAND, CONTROL, OPTION, SHIFT, DAY_MS, alfred_hotkeys, analyze, click_action,
                         combo_name, is_editing, normalize_label, scope_of, url_pattern, visit_segments, Timeline)

CHROME = ('Google Chrome', 700)


def click(t, role, title=None, url=None, app='Google Chrome', pid=700, status='ok'):
    target = dict(role='AX' + role)
    if title:
        target['title'] = title
    if url:
        target['url'] = url
    return t, dict(status=status, context_at_click=dict(app=app, pid=pid), target=target, element=target)


class NormalizationTests(unittest.TestCase):
    def test_labels_differing_by_number_or_spacing_share_one_spelling(self):
        self.assertEqual(normalize_label('Select  CL-1042'), normalize_label('Select CL-7'))
        self.assertEqual(normalize_label(None), '')

    def test_url_pattern_drops_query_collapses_ids_and_keeps_hash_routes(self):
        self.assertEqual(url_pattern('https://www.x.com/notifications?a=1'), ('x.com', '/notifications'))
        self.assertEqual(url_pattern('https://chatgpt.com/c/6712ab-99'), ('chatgpt.com', '/c/*'))
        self.assertEqual(url_pattern('https://a.test/#/decisions?pane=5'), ('a.test', '/#/decisions'))
        self.assertEqual(url_pattern('https://a.test'), ('a.test', '/'))

    def test_non_web_urls_have_no_pattern(self):
        self.assertIsNone(url_pattern('chrome-extension://abc/html/suspended.html'))
        self.assertIsNone(url_pattern('file:///Users/x/Downloads/'))

    def test_combo_requires_command_or_control(self):
        self.assertEqual(combo_name(1, COMMAND), 'cmd+S')
        self.assertEqual(combo_name(36, COMMAND | SHIFT), 'shift+cmd+Return')
        self.assertEqual(combo_name(50, CONTROL), 'ctrl+`')
        self.assertIsNone(combo_name(51, OPTION))
        self.assertEqual(combo_name(200, COMMAND), 'cmd+key200')

    def test_editing_combinations(self):
        self.assertTrue(is_editing('shift+cmd+Left'))
        self.assertTrue(is_editing('cmd+V'))
        self.assertFalse(is_editing('cmd+S'))


class ClickActionTests(unittest.TestCase):
    def test_link_is_identified_by_destination_not_label(self):
        a = click_action(click(0, 'Link', 'Notifications (3 unread)', 'https://x.com/notifications')[1], True)
        b = click_action(click(0, 'Link', 'Notifications', 'https://x.com/notifications')[1], True)
        self.assertEqual(a[0], b[0])
        self.assertEqual(a[1]['replay'], 'url')

    def test_named_control_is_an_action_and_unnamed_or_content_is_not(self):
        self.assertEqual(click_action(click(0, 'Button', 'Buy Label')[1], True)[0], ('click', 'Button', 'Buy Label'))
        self.assertIsNone(click_action(click(0, 'Button')[1], True))
        self.assertIsNone(click_action(click(0, 'Group', 'Conversation')[1], True))
        self.assertIsNone(click_action(click(0, 'StaticText', 'Dinner. Starts on October 3')[1], False))
        self.assertIsNone(click_action(click(0, 'WebArea', 'Home', 'https://x.com/home')[1], True))
        self.assertIsNone(click_action(click(0, 'TextArea', 'x' * 60)[1], False))

    def test_unnamed_container_uses_the_label_or_selector_the_recorder_found(self):
        def group(**fields):
            return dict(status='ok', target=dict(role='AXGroup', **fields), element=dict(role='AXGroup', **fields))
        key, description = click_action(group(descendant_text='Inbox 12', dom_classes=['Backdrop']), True)
        self.assertEqual(key, ('click', 'Group', 'Inbox #'))
        self.assertEqual((description['selector'], description['replay']), ('.Backdrop', 'label'))
        key, description = click_action(group(dom_id='send-button', dom_classes=['a', 'b']), True)
        self.assertEqual(key, ('click', 'Group', '#send-button'))
        self.assertEqual((description['selector'], description['replay']), ('#send-button', 'selector'))
        long_text = click_action(group(descendant_text='w' * 80), True)
        self.assertIsNone(long_text)                         # page content, and no selector to fall back on
        self.assertEqual(click_action(group(descendant_text='w' * 80, dom_classes=['row']), True)[0], ('click', 'Group', '.row'))
        self.assertIsNone(click_action(group(), True))

    def test_unnamed_button_takes_the_label_beneath_it(self):
        detail = dict(status='ok', target=dict(role='AXButton', descendant_text='Send now'), element=dict(role='AXButton'))
        self.assertEqual(click_action(detail, False)[0], ('click', 'Button', 'Send now'))

    def test_link_url_is_ignored_outside_a_web_scope(self):
        key, description = click_action(click(0, 'Link', 'Download', 'https://a.test/file')[1], False)
        self.assertEqual(key, ('click', 'Link', 'Download'))
        self.assertIsNone(description['url'])


class ScopeTests(unittest.TestCase):
    def test_web_scope_needs_a_fresh_url_from_the_same_process(self):
        urls = Timeline([(1000, (700, ('x.com', '/home')))])
        self.assertEqual(scope_of('Google Chrome', 700, 2000, urls), 'web:x.com')
        self.assertEqual(scope_of('Ghostty', 704, 2000, urls), 'app:Ghostty')
        self.assertEqual(scope_of('Google Chrome', 700, 1000 + 31 * 60_000, urls), 'app:Google Chrome')
        self.assertEqual(scope_of('Google Chrome', 700, 500, urls), 'app:Google Chrome')

    def test_non_web_page_falls_back_to_the_app(self):
        urls = Timeline([(1000, (700, None))])
        self.assertEqual(scope_of('Google Chrome', 700, 2000, urls), 'app:Google Chrome')


class AnalyzeTests(unittest.TestCase):
    def setUp(self):
        self.contexts = [(5 * DAY_MS, ('KiCad', 900))]
        self.urls = []
        self.clicks = []
        self.keys = []
        for day in range(3):
            base = day * DAY_MS + 1000
            # One visit to the site per day: Chrome comes forward, then Finder takes over.
            self.contexts += [(base - 500, CHROME), (base + 20000, ('Finder', 1))]
            self.urls += [(base, (700, ('shop.test', '/orders'))), (base + 9000, (700, ('shop.test', '/track')))]
            self.clicks += [click(base + 1000, 'CheckBox', 'Select CL-%d' % day),
                            click(base + 2000, 'Button', 'Buy labels'),
                            click(base + 3000, 'Button', 'Get rates'),
                            click(base + 4000, 'Group'),
                            click(base + 5000, 'Button', 'Rare %s' % 'abc'[day]),
                            click(base + 6000, 'Button', 'Broken', status='partial_timeout')]
            self.keys += [(base + 7000, 3, COMMAND), (base + 7500, 9, COMMAND), (base + 8000, 123, COMMAND)]

    def scope(self, result, name):
        return next(s for s in result['scopes'] if s['scope'] == name)

    def test_ranks_actions_shortcuts_pages_and_chains_per_site(self):
        site = self.scope(analyze(self.contexts, self.urls, self.clicks, self.keys), 'web:shop.test')
        self.assertEqual(site['clicks'], 15)                    # failed hit tests are not counted
        self.assertEqual(site['named_clicks'], 12)
        self.assertEqual(site['coverage'], 0.8)
        self.assertEqual([a['label'] for a in site['actions']], ['Buy labels', 'Get rates', 'Select CL-#'])
        self.assertTrue(all(a['count'] == 3 and a['days'] == 3 for a in site['actions']))
        self.assertEqual(site['shortcuts'], [dict(combo='cmd+F', count=3, days=3)])   # paste/caret are editing
        self.assertEqual(site['visits'], 3)
        self.assertTrue(all(a['visits'] == 3 and a['visit_share'] == 1.0 for a in site['actions']))
        self.assertEqual(site['entry_pages'], [dict(path='/orders', count=3)])
        self.assertEqual(site['transitions'], [dict(source='/orders', destination='/track', count=3, days=3)])
        chains = [[s.get('combo') or s['label'] for s in c['steps']] for c in site['sequences']]
        self.assertIn(['Select CL-#', 'Buy labels', 'Get rates'], chains)
        self.assertTrue(all(c['visits'] == 3 and c['visit_share'] == 1.0 for c in site['sequences']))

    def test_chain_must_cover_enough_of_the_visits(self):
        # Seventeen more visits without the routine: 3 of 20 visits is below a 20% floor.
        contexts = list(self.contexts)
        for n in range(17):
            start = 10 * DAY_MS + n * 60_000
            contexts += [(start, CHROME), (start + 30_000, ('Finder', 1))]
        urls = self.urls + [(10 * DAY_MS, (700, ('shop.test', '/orders')))]
        kept = self.scope(analyze(contexts, urls, self.clicks, self.keys, min_chain_share=0.1), 'web:shop.test')
        self.assertEqual(kept['visits'], 20)
        self.assertEqual(kept['sequences'][0]['visit_share'], 0.15)
        dropped = self.scope(analyze(contexts, urls, self.clicks, self.keys, min_chain_share=0.2), 'web:shop.test')
        self.assertEqual(dropped['sequences'], [])

    def test_chain_does_not_span_two_visits(self):
        contexts, clicks = [], []
        for day in range(3):
            base = day * DAY_MS
            contexts += [(base, ('Tool', 5)), (base + 5000, ('Finder', 1)), (base + 8000, ('Tool', 5)),
                         (base + 20000, ('Finder', 1))]
            clicks += [click(base + 1000, 'Button', 'Stop', app='Tool', pid=5),
                       click(base + 9000, 'Button', 'Start', app='Tool', pid=5)]
        tool = self.scope(analyze(contexts, [], clicks, []), 'app:Tool')
        self.assertEqual(tool['visits'], 6)
        self.assertEqual(tool['sequences'], [])

    def test_one_off_labels_fail_the_count_and_day_floors(self):
        site = self.scope(analyze(self.contexts, self.urls, self.clicks, self.keys, limit=10), 'web:shop.test')
        self.assertFalse(any(a['label'].startswith('Rare') for a in site['actions']))
        once = [click(1000 + i, 'Button', 'Burst') for i in range(5)]
        site = self.scope(analyze(self.contexts, self.urls, self.clicks + once, self.keys, limit=10), 'web:shop.test')
        self.assertFalse(any(a['label'] == 'Burst' for a in site['actions']))       # five times, one day

    def test_editing_shortcuts_can_be_kept(self):
        site = self.scope(analyze(self.contexts, self.urls, self.clicks, self.keys, include_editing=True),
                          'web:shop.test')
        self.assertEqual({s['combo'] for s in site['shortcuts']}, {'cmd+F', 'cmd+V', 'cmd+Left'})


    def test_shortcut_used_in_most_scopes_is_reported_as_ubiquitous_not_specific(self):
        hour = 3_600_000
        contexts = [(i * hour, ('App%d' % i, i)) for i in range(4)]
        keys = []
        for i in range(4):
            for n in range(25):
                keys.append((i * hour + n, 17, COMMAND))                      # cmd+T everywhere
        keys += [(3 * hour + 500 + d * DAY_MS, 1, COMMAND) for d in range(3)]  # cmd+S in the last scope only
        result = analyze(contexts, [], [], keys, min_days=1)
        self.assertEqual(result['ubiquitous_shortcuts'], ['cmd+T'])
        self.assertEqual([s['combo'] for s in self.scope(result, 'app:App3')['shortcuts']], ['cmd+S'])

    def test_output_is_stable_for_equal_input(self):
        first = analyze(self.contexts, self.urls, self.clicks, self.keys)
        second = analyze(list(reversed(self.contexts)), list(reversed(self.urls)),
                         list(reversed(self.clicks)), list(reversed(self.keys)))
        self.assertEqual(first, second)

class GlobalHotkeyTests(unittest.TestCase):
    def press_and_switch(self, key_code, flags, count, switch):
        contexts, keys = [], []
        for n in range(count):
            t = n * 60_000
            contexts.append((t, ('Ghostty', 704)))
            keys.append((t + 1000, key_code, flags))
            if switch:
                contexts.append((t + 1300, ('Google Chrome', 700)))
        return contexts, keys

    def test_combination_followed_by_another_app_is_a_hop_not_an_app_shortcut(self):
        contexts, keys = self.press_and_switch(5, COMMAND | SHIFT, 25, True)
        result = analyze(contexts, [], [], keys, min_days=1)
        hotkey, = result['global_hotkeys']
        self.assertEqual((hotkey['combo'], hotkey['source'], hotkey['presses'], hotkey['hop_rate']),
                         ('shift+cmd+G', 'observed', 25, 1.0))
        self.assertEqual(hotkey['top_hops'], [dict(source='Ghostty', destination='Google Chrome', count=25)])
        self.assertFalse(any(s['shortcuts'] for s in result['scopes']))

    def test_combination_that_stays_in_the_app_remains_its_shortcut(self):
        contexts, keys = self.press_and_switch(1, COMMAND, 25, False)
        result = analyze(contexts, [], [], keys, min_days=1)
        self.assertEqual(result['global_hotkeys'], [])
        self.assertEqual(result['scopes'][0]['shortcuts'][0]['combo'], 'cmd+S')

    def test_alfred_hotkey_is_global_even_when_rarely_pressed(self):
        contexts, keys = self.press_and_switch(5, COMMAND | SHIFT, 2, True)
        known = {'shift+cmd+G': dict(workflow='App Global Hotkeys', target='Google Chrome')}
        hotkey, = analyze(contexts, [], [], keys, min_days=1, hotkeys=known)['global_hotkeys']
        self.assertEqual((hotkey['source'], hotkey['target'], hotkey['presses']), ('alfred', 'Google Chrome', 2))

    def test_reads_enabled_alfred_workflow_hotkeys_and_their_targets(self):
        def workflow(folder, name, disabled, key, path):
            (folder / 'workflows' / name).mkdir(parents=True)
            with open(folder / 'workflows' / name / 'info.plist', 'wb') as handle:
                plistlib.dump(dict(name=name, disabled=disabled, objects=[
                    dict(uid='h', type='alfred.workflow.trigger.hotkey', config=dict(hotkey=key, hotmod=COMMAND | SHIFT)),
                    dict(uid='a', type='alfred.workflow.action.launchfiles', config=dict(paths=[path]))],
                    connections=dict(h=[dict(destinationuid='a')])), handle)
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            workflow(folder, 'on', False, 5, '/Applications/Google Chrome.app')
            workflow(folder, 'off', True, 34, '/Applications/Ghostty.app')
            self.assertEqual(alfred_hotkeys(folder), {'shift+cmd+G': dict(workflow='on', target='Google Chrome')})
            self.assertEqual(alfred_hotkeys(folder / 'missing'), {})


class VisitTests(unittest.TestCase):
    def test_pass_through_stays_are_not_visits(self):
        contexts = Timeline([(0, ('A', 1)), (10_000, ('B', 2)), (10_300, ('C', 3)), (20_000, ('A', 1))])
        self.assertEqual(visit_segments(contexts, Timeline([])), [(0, 'app:A'), (10_300, 'app:C'), (20_000, 'app:A')])

    def test_returning_after_a_pass_through_continues_the_same_visit(self):
        contexts = Timeline([(0, ('A', 1)), (10_000, ('B', 2)), (10_300, ('A', 1))])
        self.assertEqual(visit_segments(contexts, Timeline([])), [(0, 'app:A')])


if __name__ == '__main__':
    unittest.main()
