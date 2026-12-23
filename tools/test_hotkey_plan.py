import json
import tempfile
from pathlib import Path
import unittest
from hotkey_plan import DEFAULTS, assign, build_plan, is_risky, key_step, read_runs, slot_id
from top_actions import COMMAND, DAY_MS, collect

TOOL = ('Tool', 5)


def click(t, role, title=None, url=None, actions=('AXPress',), ancestors=(), app='Tool', pid=5, **extra):
    target = dict(role='AX' + role, actions=list(actions), **extra)
    if title:
        target['title'] = title
    if url:
        target['url'] = url
    return t, dict(status='ok', context_at_click=dict(app=app, pid=pid), target=target, element=target,
                   ancestors=[dict(role=r) for r in ancestors])


class Activity:
    """Twelve one-minute visits to Tool on each of four days; `each(day, visit, t)` adds events."""
    def __init__(self, each, days=4, visits=12):
        self.contexts, self.clicks, self.keys, self.urls = [], [], [], []
        for day in range(days):
            for visit in range(visits):
                start = day * DAY_MS + visit * 600_000
                self.contexts += [(start, TOOL), (start + 60_000, ('Finder', 1))]
                each(self, day, visit, start + 1000)

    def state(self):
        return collect(self.contexts, self.urls, self.clicks, self.keys, keep_editing={'cmd+V'})

    def plan(self, **options):
        return build_plan(self.state(), now_ms=99, **options)


def slots(plan, scope='app:Tool'):
    return {number: slot['title'] for number, slot in plan['scopes'].get(scope, {}).get('slots', {}).items()}


class StepTests(unittest.TestCase):
    def test_risky_labels(self):
        for label in ('Place your order', 'Send', 'Delete chat', 'Sign out', 'Submit payroll', 'Buy Label'):
            self.assertTrue(is_risky(dict(label=label)), label)
        for label in ('Search Amazon', 'Next image', 'Stop Scan', 'Orders', 'Sender name', 'Payments list'):
            self.assertFalse(is_risky(dict(label=label)), label)

    def test_shortcut_becomes_key_code_and_flags(self):
        self.assertEqual(key_step('cmd+V'), dict(type='key', combo='cmd+V', key_code=9, flags=COMMAND, label='cmd+V'))
        self.assertIsNone(key_step('cmd+key200'))


class CandidateTests(unittest.TestCase):
    def test_frequent_constant_buttons_take_slots_in_order_of_visit_share(self):
        def each(a, day, visit, t):
            a.clicks.append(click(t, 'Button', 'Scan'))
            if visit % 2 == 0:
                a.clicks.append(click(t + 40_000, 'Button', 'Export'))
            if visit < 2:
                a.clicks.append(click(t + 45_000, 'Button', 'Rare'))
        plan = Activity(each).plan()
        self.assertEqual(slots(plan), {'1': 'Scan', '2': 'Export', '3': 'Rare'})
        evidence = plan['scopes']['app:Tool']['slots']['1']['evidence']
        self.assertEqual((evidence['count'], evidence['days'], evidence['visit_share']), (48, 4, 1.0))
        step, = plan['scopes']['app:Tool']['slots']['1']['steps']
        self.assertEqual(step, dict(type='press', action='press', role='Button', match='name', value='Scan', label='Scan'))

    def test_step_that_usually_follows_extends_the_chain(self):
        def each(a, day, visit, t):
            a.clicks += [click(t, 'Button', 'Stop'), click(t + 2000, 'Button', 'Start')]
            if visit % 4 == 0:
                a.clicks.append(click(t + 4000, 'Button', 'Sometimes'))
        self.assertEqual(slots(Activity(each).plan()), {'1': 'Stop → Start', '2': 'Sometimes'})

    def test_paste_can_be_a_chain_step(self):
        def each(a, day, visit, t):
            a.clicks.append(click(t, 'TextField', 'Add email addresses', actions=()))
            a.keys.append((t + 1500, 9, COMMAND))
        plan = Activity(each).plan()
        first, second = plan['scopes']['app:Tool']['slots']['1']['steps']
        self.assertEqual((first['action'], second['combo']), ('focus', 'cmd+V'))

    def test_chain_stops_before_a_risky_step_and_never_starts_with_one(self):
        def each(a, day, visit, t):
            a.clicks += [click(t, 'Button', 'Get Rates'), click(t + 2000, 'Button', 'Buy Label')]
        slot = Activity(each).plan()['scopes']['app:Tool']['slots']
        self.assertEqual(list(slot), ['1'])
        self.assertEqual([s['label'] for s in slot['1']['steps']], ['Get Rates'])
        self.assertEqual(slot['1']['stop_before'], 'Buy Label')
        self.assertEqual(slot['1']['title'], 'Get Rates → (you) Buy Label')

    def test_label_that_varies_is_not_a_hotkey(self):
        def each(a, day, visit, t):
            a.clicks.append(click(t, 'CheckBox', 'Select CL-%d' % (day * 100 + visit)))
        self.assertEqual(slots(Activity(each).plan()), {})

    def test_varying_label_with_a_constant_selector_is_found_by_selector(self):
        def each(a, day, visit, t):
            a.clicks.append(click(t, 'Button', 'Packed (%d)' % visit, dom_id='packed'))
        step, = Activity(each).plan()['scopes']['app:Tool']['slots']['1']['steps']
        self.assertEqual((step['match'], step['value'], step['label']), ('selector', '#packed', 'Packed (#)'))

    def test_control_that_never_accepted_press_is_skipped_outside_the_web(self):
        def each(a, day, visit, t):
            a.clicks.append(click(t, 'Button', 'Opaque', actions=('AXShowMenu',)))
        self.assertEqual(slots(Activity(each).plan()), {})

    def test_web_link_is_found_by_destination_even_when_its_label_changes(self):
        def each(a, day, visit, t):
            a.urls.append((t - 500, (5, ('x.test', '/home'))))
            a.clicks.append(click(t, 'Link', 'Notifications (%d unread)' % visit, 'https://x.test/notifications',
                                  actions=('AXShowMenu',)))
        plan = Activity(each).plan()
        step, = plan['scopes']['web:x.test']['slots']['1']['steps']
        self.assertEqual((step['match'], step['value']), ('url', 'https://x.test/notifications'))

    def test_menu_bar_item_is_replayable_and_context_menu_item_is_not(self):
        def each(a, day, visit, t):
            a.clicks += [click(t, 'MenuItem', 'Export PDF', ancestors=('AXMenu', 'AXMenuBarItem', 'AXMenuBar')),
                         click(t + 40_000, 'MenuItem', 'Mark as Unread', ancestors=('AXMenu', 'AXGroup'))]
        plan = Activity(each).plan()
        self.assertEqual(slots(plan), {'1': 'Export PDF'})
        self.assertEqual(plan['scopes']['app:Tool']['slots']['1']['steps'][0]['action'], 'menu')

    def test_rarely_visited_scope_gets_no_slots(self):
        def each(a, day, visit, t):
            a.clicks.append(click(t, 'Button', 'Scan'))
        self.assertEqual(slots(Activity(each, days=3, visits=3).plan()), {})


class AssignmentTests(unittest.TestCase):
    def candidate(self, name, share, count=20, days=5):
        return dict(id=name, title=name, steps=[], stop_before=None,
                    evidence=dict(count=count, days=days, visit_share=share))

    def test_held_slot_stays_when_a_stronger_action_appears(self):
        first = assign(None, [self.candidate('a', 0.3), self.candidate('b', 0.2)], DEFAULTS, now_ms=1)
        self.assertEqual({n: s['id'] for n, s in first.items()}, {'1': 'a', '2': 'b'})
        ranked = [self.candidate('c', 0.9), self.candidate('b', 0.2), self.candidate('a', 0.1)]
        second = assign(first, ranked, DEFAULTS, now_ms=2)
        self.assertEqual({n: s['id'] for n, s in second.items()}, {'1': 'a', '2': 'b', '3': 'c'})
        self.assertEqual((second['1']['since_ms'], second['3']['since_ms']), (1, 2))

    def test_slot_is_released_below_the_relaxed_floor_and_refilled_in_place(self):
        first = assign(None, [self.candidate('a', 0.3), self.candidate('b', 0.2)], DEFAULTS)
        ranked = [self.candidate('c', 0.5), self.candidate('b', 0.2), self.candidate('a', 0.001)]
        second = assign(first, ranked, DEFAULTS)
        self.assertEqual({n: s['id'] for n, s in second.items()}, {'1': 'c', '2': 'b'})

    def test_held_slot_survives_between_the_relaxed_and_strict_floors(self):
        first = assign(None, [self.candidate('a', 0.3)], DEFAULTS)
        weak = self.candidate('a', DEFAULTS['min_share'] * 0.6, count=3, days=2)
        self.assertEqual(assign(first, [weak], DEFAULTS)['1']['id'], 'a')
        self.assertEqual(assign(None, [weak], DEFAULTS), {})

    def test_failing_slot_is_released(self):
        first = assign(None, [self.candidate('a', 0.3), self.candidate('b', 0.2)], DEFAULTS)
        second = assign(first, [self.candidate('a', 0.3), self.candidate('b', 0.2)], DEFAULTS, failing={'a'})
        self.assertEqual({n: s['id'] for n, s in second.items()}, {'2': 'b'})

    def test_pin_wins_and_a_cleared_slot_stays_empty(self):
        pins = {'1': dict(id='mine', title='Mine', steps=[]), '2': None}
        result = assign(None, [self.candidate('a', 0.3), self.candidate('b', 0.2)], DEFAULTS, pins=pins)
        self.assertEqual({n: s['id'] for n, s in result.items()}, {'1': 'mine', '3': 'a'})
        self.assertTrue(result['1']['pinned'])


class RunHistoryTests(unittest.TestCase):
    def write(self, folder, runs):
        path = Path(folder) / 'runs.jsonl'
        path.write_text('\n'.join(json.dumps(run) for run in runs) + '\nnot json\n')
        return path

    def test_successful_runs_count_as_use_and_repeated_failures_release_the_slot(self):
        now = 100 * DAY_MS
        runs = [dict(t=now - n, scope='app:Tool', slot=1, id='a', ok=True) for n in range(4)]
        runs += [dict(t=now - n, scope='app:Tool', slot=2, id='b', ok=n == 0) for n in range(4)]
        runs += [dict(t=now, scope='app:Tool', slot=1, id='a', ok=True, dry_run=True),
                 dict(t=now - 40 * DAY_MS, scope='app:Tool', slot=3, id='c', ok=False)]
        with tempfile.TemporaryDirectory() as folder:
            used, failing = read_runs(self.write(folder, runs), now - 60 * DAY_MS, now)
            missing = read_runs(Path(folder) / 'absent.jsonl', 0, now)
        self.assertEqual(dict(used['app:Tool']), {'a': 4, 'b': 1})
        self.assertEqual(dict(failing), {'app:Tool': {'b'}})
        self.assertEqual((dict(missing[0]), dict(missing[1])), ({}, {}))

    def test_runs_keep_a_slot_whose_clicks_stopped(self):
        # The action was clicked on three visits only; forty hotkey runs carry it.
        def each(a, day, visit, t):
            if visit == 0 and day < 3:
                a.clicks.append(click(t, 'Button', 'Scan'))
        activity = Activity(each, days=6, visits=20)
        self.assertEqual(slots(activity.plan()), {})
        used = {'app:Tool': {slot_id(('click', 'Button', 'Scan')): 40}}
        plan = activity.plan(used=used)
        self.assertEqual(slots(plan), {'1': 'Scan'})
        self.assertEqual(plan['scopes']['app:Tool']['slots']['1']['evidence']['runs'], 40)


class PlanTests(unittest.TestCase):
    def test_same_input_gives_the_same_plan_and_replanning_keeps_slots(self):
        def each(a, day, visit, t):
            a.clicks += [click(t, 'Button', 'Scan'), click(t + 40_000, 'Button', 'Export')]
        activity = Activity(each)
        first = activity.plan()
        self.assertEqual(first, activity.plan())
        self.assertEqual(slots(build_plan(activity.state(), previous=first, now_ms=500)), slots(first))
        json.dumps(first)


if __name__ == '__main__':
    unittest.main()
