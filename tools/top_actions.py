#!/usr/bin/env python3
"""Rank the most repeated actions per app and per website, as JSON for a hotkey layer.

Everything here is counting; no row is interpreted by hand. The pipeline is:

1. Read click targets (kind 13), URL samples (kind 6), window contexts (kind 1) and
   Command/Control key presses (kind 2) through the archive-aware reader.
2. Give each event a scope: `web:<host>` when the frontmost process is the one that
   reported the latest http(s) URL, otherwise `app:<name>`.
3. Reduce each click to an action key: the link's URL pattern when it has one (ids
   collapsed to `*`), else its control role plus label (digits collapsed to `#`).
4. Split time into visits (one uninterrupted stay in a scope) and count per scope: actions,
   shortcuts, entry pages, page transitions, and short ordered chains of actions. A chain
   is kept only when it happens in a large enough share of the visits to that scope, so a
   site where every visit differs does not compete with one that has a real routine.
5. Report global hotkeys separately as app-to-app hops: the Alfred workflow hotkeys, plus
   any combination that is usually followed by a different frontmost app.

Clicks without a usable label (canvases, terminals, unlabelled web content) cannot become
actions; each scope reports its `coverage` so those are visible instead of silently absent.
Clipboard contents and typed text are not recorded and are not inferred. Days are UTC days.
"""
import argparse
import bisect
import collections
import contextlib
import json
import plistlib
from pathlib import Path
import re
import sys
import time
import types
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from logs import DEFAULT, connect_readonly, discover, matches_device

DAY_MS = 86_400_000
COMMAND, CONTROL, OPTION, SHIFT = 0x100000, 0x40000, 0x80000, 0x20000
URL_FRESH_MS = 30 * 60_000      # a URL sample older than this no longer names the page
VISIT_GAP_MS = 30 * 60_000      # a longer pause on one site starts a new visit
MIN_VISIT_MS = 1000             # shorter stays are pass-throughs (Command-Tab, tab cycling)
HOP_MS = 2000                   # a hotkey hop shows as a different frontmost app this soon
HOP_MIN_PRESSES = 20            # observed (non-Alfred) hop hotkeys need this many presses
ALFRED_PREFS = Path.home() / 'Library/Application Support/Alfred/prefs.json'
TEXT_LABEL_LIMIT = 40           # longer text-input labels are document content, not names
LABEL_LIMIT = 80

# Only these roles count as actions. Groups, images, static text, cells and windows carry
# document content as their label (a calendar event, a photo date), not a repeatable control.
CONTROL_ROLES = {'Button', 'Link', 'MenuItem', 'MenuBarItem', 'MenuButton', 'CheckBox', 'RadioButton',
                 'PopUpButton', 'ComboBox', 'Tab', 'Slider', 'DisclosureTriangle', 'DockItem',
                 'TextField', 'TextArea', 'SearchField'}
TEXT_ROLES = {'TextField', 'TextArea', 'SearchField', 'ComboBox'}
LINK_ROLES = {'Link', 'Button', 'Image', 'MenuItem'}   # roles whose URL is a destination
CONTAINER_ROLES = {'Group', 'Image', 'GenericElement'}  # unnamed web/Electron wrappers
# Caret movement, selection, deletion and undo: text editing, never an app-specific action.
EDITING_KEYS = {'Left', 'Right', 'Up', 'Down', 'Home', 'End', 'PageUp', 'PageDown', 'Delete', 'ForwardDelete'}
EDITING_COMBOS = {'cmd+Z', 'shift+cmd+Z', 'cmd+X', 'cmd+C', 'cmd+V', 'cmd+A'}

# Physical key positions (ANSI layout names); the log stores key codes, not characters.
KEY_NAMES = {0: 'A', 1: 'S', 2: 'D', 3: 'F', 4: 'H', 5: 'G', 6: 'Z', 7: 'X', 8: 'C', 9: 'V', 11: 'B', 12: 'Q',
             13: 'W', 14: 'E', 15: 'R', 16: 'Y', 17: 'T', 18: '1', 19: '2', 20: '3', 21: '4', 22: '6', 23: '5',
             24: '=', 25: '9', 26: '7', 27: '-', 28: '8', 29: '0', 30: ']', 31: 'O', 32: 'U', 33: '[', 34: 'I',
             35: 'P', 36: 'Return', 37: 'L', 38: 'J', 39: "'", 40: 'K', 41: ';', 42: '\\', 43: ',', 44: '/',
             45: 'N', 46: 'M', 47: '.', 48: 'Tab', 49: 'Space', 50: '`', 51: 'Delete', 53: 'Esc', 115: 'Home',
             116: 'PageUp', 117: 'ForwardDelete', 119: 'End', 121: 'PageDown', 123: 'Left', 124: 'Right',
             125: 'Down', 126: 'Up'}


def normalize_label(text):
    """One spelling for labels that differ only by a number or spacing."""
    text = re.sub(r'\s+', ' ', text or '').strip()
    return re.sub(r'\d+', '#', text)[:LABEL_LIMIT]


def url_pattern(url):
    """`host/path` with the query dropped and id-like path segments collapsed to `*`.
    A hash route (`/#/decisions`) is kept because single-page apps navigate with it.
    Returns None for anything that is not an http(s) page."""
    try:
        parts = urlsplit(url)
    except ValueError:
        return None
    if parts.scheme not in ('http', 'https') or not parts.netloc:
        return None
    host = re.sub(r'^www\.', '', parts.netloc.lower())
    def collapse(path):
        return '/'.join('*' if re.search(r'\d', s) or len(s) >= 24 else s for s in path.split('/'))
    path = collapse(parts.path) or '/'
    if parts.fragment.startswith('/'):
        path += '#' + collapse(parts.fragment.split('?')[0])
    return host, path


def combo_name(key_code, flags):
    """Shortcut name, or None unless Command or Control is held (Option/Shift alone is typing)."""
    if not flags & (COMMAND | CONTROL):
        return None
    modifiers = '+'.join(name for bit, name in ((CONTROL, 'ctrl'), (OPTION, 'alt'), (SHIFT, 'shift'), (COMMAND, 'cmd'))
                         if flags & bit)
    return modifiers + '+' + KEY_NAMES.get(key_code, 'key%d' % key_code)


def is_editing(combo):
    return combo in EDITING_COMBOS or combo.rsplit('+', 1)[-1] in EDITING_KEYS


def selector_of(node):
    """CSS selector from the recorded DOM id or classes (web content only), else None."""
    if node.get('dom_id'):
        return '#' + node['dom_id']
    classes = node.get('dom_classes') or []
    return '.' + '.'.join(classes[:3]) if classes else None


def click_action(detail, in_web_scope):
    """The action a click-target record stands for, or None when it has no usable name.
    Returns (key, description); clicks sharing a key are the same action."""
    target = detail.get('target') or {}
    element = detail.get('element') or {}
    role = (target.get('role') or element.get('role') or '').replace('AX', '', 1)
    label = normalize_label(target.get('title') or target.get('description')
                            or element.get('title') or element.get('description'))
    # Recorder builds from 1.9 (1043) add the first label beneath an unnamed element and the DOM id/classes.
    inner = normalize_label(target.get('descendant_text') or element.get('descendant_text'))
    selector = selector_of(target) or selector_of(element)
    link = target.get('url') or element.get('url')
    pattern = url_pattern(link) if link and in_web_scope and role in LINK_ROLES else None
    if pattern:
        # A link is identified by where it goes; its label may carry counts ("3 unread").
        return ('link', pattern[0] + pattern[1]), dict(type='click', role=role or 'Link', label=label or inner,
                                                       url=pattern[0] + pattern[1], selector=selector, replay='url')
    if role in CONTROL_ROLES:
        label = label or inner
        if not label and not selector:
            return None
        if role in TEXT_ROLES and len(label) > TEXT_LABEL_LIMIT:
            return None
        return (('click', role, label or normalize_label(selector)),
                dict(type='click', role=role, label=label, url=None, selector=selector,
                     replay='label' if label else 'selector'))
    if role in CONTAINER_ROLES and not label:
        # An unnamed container is an action only through what the recorder found inside it:
        # a short label, or failing that its DOM selector. Long text is page content.
        if inner and len(inner) <= TEXT_LABEL_LIMIT:
            return ('click', role, inner), dict(type='click', role=role, label=inner, url=None,
                                                selector=selector, replay='label')
        if selector:
            return (('click', role, normalize_label(selector)),
                    dict(type='click', role=role, label='', url=None, selector=selector, replay='selector'))
    return None


def clean_label(text):
    """A label as displayed: whitespace collapsed, bounded, digits kept."""
    return re.sub(r'\s+', ' ', text or '').strip()[:LABEL_LIMIT]


def replay_facts(detail, in_web_scope):
    """What a replayer could use to find this click's target again, for a record that
    `click_action` accepted. `identities` holds each exact way to recognise it (digits
    intact, so an identity that varies between clicks can be told from a constant one):
    link destination, own name, first label beneath it, DOM selector."""
    target = detail.get('target') or {}
    element = detail.get('element') or {}
    role = (target.get('role') or element.get('role') or '').replace('AX', '', 1)
    link = target.get('url') or element.get('url')
    # A menu item is replayable from the menu bar, not from a context menu on some element.
    above = {node.get('role') for node in detail.get('ancestors') or []}
    return dict(
        identities=dict(
            url=link if link and in_web_scope and role in LINK_ROLES and url_pattern(link) else None,
            name=clean_label(target.get('title') or target.get('description')
                             or element.get('title') or element.get('description')) or None,
            inner=clean_label(target.get('descendant_text') or element.get('descendant_text')) or None,
            selector=selector_of(target) or selector_of(element)),
        pressable='AXPress' in (target.get('actions') or []) or 'AXPress' in (element.get('actions') or []),
        menu='bar' if above & {'AXMenuBar', 'AXMenuBarItem'} else 'context' if 'AXMenu' in above else None)


class Timeline:
    """Latest value at or before a time."""
    def __init__(self, pairs):
        pairs = sorted(pairs, key=lambda pair: pair[0])
        self.times = [t for t, _ in pairs]
        self.values = [v for _, v in pairs]

    def at(self, t):
        i = bisect.bisect_right(self.times, t) - 1
        return (self.times[i], self.values[i]) if i >= 0 else (None, None)


def scope_of(app, pid, t, urls):
    """`web:<host>` only when this process reported the latest URL recently enough."""
    sampled, value = urls.at(t)
    if value is not None and value[0] == pid and t - sampled <= URL_FRESH_MS and value[1]:
        return 'web:' + value[1][0]
    return 'app:' + (app or 'unknown')


def alfred_hotkeys(preferences=None):
    """Hotkey combinations of enabled Alfred workflows, mapped to what they open.
    `preferences` is the Alfred.alfredpreferences folder; by default it is read from
    Alfred's own prefs.json. Returns {} when Alfred is not set up."""
    try:
        if preferences is None:
            preferences = Path(json.loads(ALFRED_PREFS.read_text())['current']).expanduser()
        files = sorted(Path(preferences).glob('workflows/*/info.plist'))
    except (OSError, ValueError, KeyError):
        return {}
    found = {}
    for file in files:
        try:
            with open(file, 'rb') as handle:
                workflow = plistlib.load(handle)
        except (OSError, plistlib.InvalidFileException):
            continue
        if workflow.get('disabled'):
            continue
        objects = {item.get('uid'): item for item in workflow.get('objects', [])}
        for uid, item in objects.items():
            config = item.get('config') or {}
            if item.get('type') != 'alfred.workflow.trigger.hotkey' or not config.get('hotkey'):
                continue
            combo = combo_name(config['hotkey'], config.get('hotmod') or 0)
            if combo is None:
                continue
            target = None
            for link in (workflow.get('connections') or {}).get(uid, []):
                paths = ((objects.get(link.get('destinationuid')) or {}).get('config') or {}).get('paths')
                if paths:
                    target = Path(paths[0]).stem
            found[combo] = dict(workflow=workflow.get('name'), target=target)
    return found


def visit_segments(context_at, url_at):
    """Uninterrupted stays in one scope, as (start_ms, scope), from every context and URL change."""
    raw = []
    for t in sorted(set(context_at.times) | set(url_at.times)):
        app, pid = context_at.at(t)[1] or (None, None)
        if app is None:
            continue
        scope = scope_of(app, pid, t, url_at)
        if not raw or raw[-1][1] != scope:
            raw.append((t, scope))
    segments = []
    for i, (start, scope) in enumerate(raw):
        if i + 1 < len(raw) and raw[i + 1][0] - start < MIN_VISIT_MS:
            continue
        if not segments or segments[-1][1] != scope:
            segments.append((start, scope))
    return segments


def load(paths, since_ms=None):
    """Rows needed for ranking, from every monthly file: contexts, url samples, clicks, keys."""
    contexts, urls, clicks, keys = [], [], [], []
    floor = since_ms or 0
    for path in paths:
        with contextlib.closing(connect_readonly(path)) as db:
            for t, context in db.execute('''SELECT e.epoch_ms, c.json FROM events e
                    LEFT JOIN contexts c ON c.id=e.context_id WHERE e.kind=1 AND e.epoch_ms>=?''', (floor,)):
                value = json.loads(context) if context else {}
                contexts.append((t, (value.get('app'), value.get('pid'))))
            for t, detail in db.execute('''SELECT epoch_ms, detail FROM events
                    WHERE kind=6 AND epoch_ms>=? AND detail LIKE '%"url"%' ''', (floor,)):
                value = json.loads(detail)
                if value.get('url'):
                    urls.append((t, (value.get('pid'), url_pattern(value['url']))))
            for t, detail in db.execute('SELECT epoch_ms, detail FROM events WHERE kind=13 AND epoch_ms>=?', (floor,)):
                if detail:
                    clicks.append((t, json.loads(detail)))
            for t, key_code, flags in db.execute('''SELECT epoch_ms, key_code, flags FROM events
                    WHERE kind=2 AND epoch_ms>=? AND COALESCE(is_repeat,0)=0 AND (flags & ?)!=0''',
                                                 (floor, COMMAND | CONTROL)):
                keys.append((t, key_code, flags))
    return contexts, urls, clicks, keys


def top(counter, days, limit, min_count, min_days):
    """Most frequent keys that recur on enough separate days; ties break by key for stable output."""
    ranked = sorted(counter.items(), key=lambda item: (-item[1], repr(item[0])))
    return [(key, count) for key, count in ranked
            if count >= min_count and len(days[key]) >= min_days][:limit]


def collect(contexts, urls, clicks, keys, limit=3, ubiquity=0.5, include_editing=False, hotkeys=None,
            keep_editing=()):
    """Assign every click and shortcut to a scope and a visit. Returns the per-scope counters
    and ordered action streams that the rankings (and the hotkey planner) are built from."""
    hotkeys = hotkeys or {}
    context_at = Timeline(contexts)
    url_at = Timeline(urls)
    segments = visit_segments(context_at, url_at)
    starts = [start for start, _ in segments]
    visits = collections.Counter(scope for _, scope in segments)

    def visit_of(t, scope):
        """Index of the visit holding this event, or None when the timeline disagrees."""
        i = bisect.bisect_right(starts, t) - 1
        return i if i >= 0 and segments[i][1] == scope else None

    scopes = collections.defaultdict(lambda: dict(
        clicks=0, named=0, days=set(), actions=collections.Counter(), action_days=collections.defaultdict(set),
        action_visits=collections.defaultdict(set), describe={}, labels=collections.defaultdict(collections.Counter),
        shortcuts=collections.Counter(), shortcut_days=collections.defaultdict(set), stream=[],
        variants=collections.defaultdict(lambda: collections.defaultdict(collections.Counter)),
        pressable=collections.Counter(),
        menus=collections.defaultdict(collections.Counter)))

    for t, detail in clicks:
        if detail.get('status') != 'ok':
            continue
        context = detail.get('context_at_click') or {}
        app, pid = context.get('app'), context.get('pid')
        if app is None:
            app, pid = context_at.at(t)[1] or (None, None)
        name = scope_of(app, pid, t, url_at)
        scope = scopes[name]
        scope['clicks'] += 1
        scope['days'].add(t // DAY_MS)
        action = click_action(detail, name.startswith('web:'))
        if action is None:
            continue
        key, description = action
        visit = visit_of(t, name)
        scope['named'] += 1
        scope['actions'][key] += 1
        scope['action_days'][key].add(t // DAY_MS)
        if visit is not None:
            scope['action_visits'][key].add(visit)
        scope['describe'][key] = description
        facts = replay_facts(detail, name.startswith('web:'))
        for source, exact in facts['identities'].items():
            if exact:
                scope['variants'][key][source][exact] += 1
        scope['pressable'][key] += facts['pressable']
        scope['menus'][key][facts['menu']] += 1
        scope['labels'][key][description['label']] += 1
        scope['stream'].append((t, key, visit))

    # Shortcuts: first find the ones that move between apps, then give the rest to their scope.
    presses = []
    hop_presses = collections.Counter()
    hop_days = collections.defaultdict(set)
    hops = collections.defaultdict(collections.Counter)
    for t, key_code, flags in keys:
        combo = combo_name(key_code, flags)
        app, pid = context_at.at(t)[1] or (None, None)
        if combo is None or app is None or (is_editing(combo) and not include_editing and combo not in hotkeys
                                             and combo not in keep_editing):
            continue
        after = (context_at.at(t + HOP_MS)[1] or (None, None))[0]
        hop_presses[combo] += 1
        hop_days[combo].add(t // DAY_MS)
        if after and after != app:
            hops[combo][(app, after)] += 1
        presses.append((t, combo, app, pid))
    hopping = set(hotkeys) | {combo for combo, n in hop_presses.items()
                              if n >= HOP_MIN_PRESSES and sum(hops[combo].values()) / n >= 0.5}
    global_hotkeys = []
    for combo in sorted(hopping, key=lambda c: (-hop_presses[c], c)):
        moved = sum(hops[combo].values())
        known = hotkeys.get(combo)
        global_hotkeys.append(dict(
            combo=combo, source='alfred' if known else 'observed',
            workflow=known['workflow'] if known else None, target=known['target'] if known else None,
            presses=hop_presses[combo], days=len(hop_days[combo]), hops=moved,
            hop_rate=round(moved / hop_presses[combo], 3) if hop_presses[combo] else None,
            top_hops=[dict(source=a, destination=b, count=n) for (a, b), n in
                      sorted(hops[combo].items(), key=lambda pair: (-pair[1], pair[0]))[:limit]]))

    for t, combo, app, pid in presses:
        if combo in hopping:
            continue
        name = scope_of(app, pid, t, url_at)
        scope = scopes[name]
        scope['shortcuts'][combo] += 1
        scope['shortcut_days'][combo].add(t // DAY_MS)
        scope['days'].add(t // DAY_MS)
        scope['stream'].append((t, ('key', combo), visit_of(t, name)))

    # A combination used in most scopes is a system or browser shortcut,
    # not something specific to one app or site.
    busy = [s for s in scopes.values() if sum(s['shortcuts'].values()) >= 20]
    spread = collections.Counter(combo for s in busy for combo in s['shortcuts'])
    everywhere = {combo for combo, n in spread.items() if len(busy) >= 4 and n / len(busy) >= ubiquity}
    return types.SimpleNamespace(scopes=scopes, visits=visits, url_at=url_at, global_hotkeys=global_hotkeys,
                                 hopping=hopping, everywhere=everywhere)


def describe_action(scope, key):
    """JSON-ready description of one stream item of a scope."""
    if key[0] == 'key':
        return dict(type='key', combo=key[1])
    value = dict(scope['describe'][key])
    value['label'] = scope['labels'][key].most_common(1)[0][0]
    return value


def analyze(contexts, urls, clicks, keys, limit=3, min_count=3, min_days=2, chain_gap_ms=30_000,
            ubiquity=0.5, include_editing=False, min_chain_share=0.1, hotkeys=None):
    """Rank actions per scope. Returns the JSON-ready result."""
    state = collect(contexts, urls, clicks, keys, limit=limit, ubiquity=ubiquity,
                    include_editing=include_editing, hotkeys=hotkeys)
    scopes, visits, url_at = state.scopes, state.visits, state.url_at
    global_hotkeys, everywhere = state.global_hotkeys, state.everywhere

    # Entry pages and page transitions come from the URL samples alone.
    entries = collections.defaultdict(collections.Counter)
    transitions = collections.defaultdict(collections.Counter)
    transition_days = collections.defaultdict(lambda: collections.defaultdict(set))
    previous = None
    for t, (_, pattern) in zip(url_at.times, url_at.values):
        if pattern is None:
            previous = None
            continue
        host, path = pattern
        if previous and previous[0] == host and t - previous[2] <= VISIT_GAP_MS:
            if path != previous[1]:
                transitions[host][(previous[1], path)] += 1
                transition_days[host][(previous[1], path)].add(t // DAY_MS)
        else:
            entries[host][path] += 1
        previous = (host, path, t)

    describe = describe_action

    def share(part, whole):
        return round(min(1.0, part / whole), 3) if whole else None

    result = []
    for name, scope in scopes.items():
        host = name[4:] if name.startswith('web:') else None
        opened = visits[name]
        actions = [dict(describe(scope, key), count=count, days=len(scope['action_days'][key]),
                        visits=len(scope['action_visits'][key]),
                        visit_share=share(len(scope['action_visits'][key]), opened))
                   for key, count in top(scope['actions'], scope['action_days'], limit, min_count, min_days)]
        specific = collections.Counter({c: n for c, n in scope['shortcuts'].items() if c not in everywhere})
        shortcuts = [dict(combo=combo, count=count, days=len(scope['shortcut_days'][combo]))
                     for combo, count in top(specific, scope['shortcut_days'], limit, min_count, min_days)]

        # Ordered chains: consecutive actions inside one visit with short gaps between them,
        # ranked by how many visits contain them.
        stream = sorted((item for item in scope['stream']
                         if item[2] is not None and (item[1][0] != 'key' or item[1][1] not in everywhere)),
                        key=lambda item: item[0])
        chain_count = collections.Counter()
        chain_days = collections.defaultdict(set)
        chain_visits = collections.defaultdict(set)
        for length in (2, 3):
            for i in range(len(stream) - length + 1):
                window = stream[i:i + length]
                if any(b[0] - a[0] > chain_gap_ms or b[2] != a[2] for a, b in zip(window, window[1:])):
                    continue
                steps = tuple(item[1] for item in window)
                if len(set(steps)) < length:      # the same control pressed again is not a chain
                    continue
                chain_count[steps] += 1
                chain_days[steps].add(window[0][0] // DAY_MS)
                chain_visits[steps].add(window[0][2])
        in_visits = collections.Counter({steps: len(v) for steps, v in chain_visits.items()
                                         if chain_count[steps] >= min_count and opened
                                         and len(v) / opened >= min_chain_share})
        sequences = [dict(steps=[describe(scope, key) for key in steps], count=chain_count[steps],
                          days=len(chain_days[steps]), visits=n, visit_share=share(n, opened))
                     for steps, n in top(in_visits, chain_days, limit, min_count, min_days)]

        item = dict(scope=name, kind='web' if host else 'app', name=host or name[4:],
                    visits=opened, clicks=scope['clicks'], named_clicks=scope['named'],
                    coverage=round(scope['named'] / scope['clicks'], 3) if scope['clicks'] else None,
                    days=len(scope['days']), actions=actions, shortcuts=shortcuts, sequences=sequences)
        if host:
            item['entry_pages'] = [dict(path=path, count=count) for path, count in
                                   sorted(entries[host].items(), key=lambda pair: (-pair[1], pair[0]))[:limit]]
            item['transitions'] = [dict(source=a, destination=b, count=count, days=len(transition_days[host][(a, b)]))
                                   for (a, b), count in top(transitions[host], transition_days[host],
                                                            limit, min_count, min_days)]
        result.append(item)
    result.sort(key=lambda item: (-(item['clicks'] + sum(scopes[item['scope']]['shortcuts'].values())), item['scope']))
    times = [t for t, _ in clicks] + [t for t, _, _ in keys]
    return dict(first_ms=min(times) if times else None, last_ms=max(times) if times else None,
                parameters=dict(limit=limit, min_count=min_count, min_days=min_days, chain_gap_ms=chain_gap_ms,
                                ubiquity=ubiquity, include_editing=include_editing, min_chain_share=min_chain_share),
                global_hotkeys=global_hotkeys, ubiquitous_shortcuts=sorted(everywhere), scopes=result)


def render_text(result, out):
    print('global hotkeys (app hops)', file=out)
    for hotkey in result['global_hotkeys']:
        target = ' -> %s' % hotkey['target'] if hotkey['target'] else ''
        routes = ', '.join('%s>%s x%d' % (h['source'], h['destination'], h['count']) for h in hotkey['top_hops'])
        print('  %-16s %-8s presses=%-5d hop=%3d%%%s   %s' % (
            hotkey['combo'], hotkey['source'], hotkey['presses'], round((hotkey['hop_rate'] or 0) * 100),
            target, routes), file=out)
    for scope in result['scopes']:
        coverage = '-' if scope['coverage'] is None else '%d%%' % round(scope['coverage'] * 100)
        print('\n%s  visits=%d clicks=%d named=%s days=%d' % (
            scope['scope'], scope['visits'], scope['clicks'], coverage, scope['days']), file=out)
        for action in scope['actions']:
            where = action['url'] or action['label'] or action['selector']
            print('  click  %4d  %3d%% of visits  %-12s %s' % (
                action['count'], round((action['visit_share'] or 0) * 100), action['role'], where), file=out)
        for shortcut in scope['shortcuts']:
            print('  key    %4d  %s' % (shortcut['count'], shortcut['combo']), file=out)
        for entry in scope.get('entry_pages', []):
            print('  entry  %4d  %s' % (entry['count'], entry['path']), file=out)
        for move in scope.get('transitions', []):
            print('  page   %4d  %s -> %s' % (move['count'], move['source'], move['destination']), file=out)
        for chain in scope['sequences']:
            steps = [s.get('combo') or s.get('url') or s['label'] or s['selector'] for s in chain['steps']]
            print('  chain  %4d  %3d%% of visits  %s' % (
                chain['count'], round(chain['visit_share'] * 100), '  >  '.join(steps)), file=out)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--directory', type=Path, default=DEFAULT)
    parser.add_argument('--device', help='device name or hardware UUID (or its first 8+ characters)')
    parser.add_argument('--days', type=float, help='only the most recent N days (default: everything)')
    parser.add_argument('--top', type=int, default=3, help='entries per list per scope (default 3)')
    parser.add_argument('--min-count', type=int, default=3, help='ignore anything done fewer times (default 3)')
    parser.add_argument('--min-days', type=int, default=2, help='ignore anything seen on fewer UTC days (default 2)')
    parser.add_argument('--chain-gap', type=float, default=30, help='max seconds between steps of a chain (default 30)')
    parser.add_argument('--min-chain-share', type=float, default=0.1,
                        help='keep a chain only if it occurs in at least this share of visits to its scope (default 0.1)')
    parser.add_argument('--include-editing', action='store_true',
                        help='keep caret/selection/delete/undo/clipboard shortcuts')
    parser.add_argument('--alfred', type=Path, help='Alfred.alfredpreferences folder (default: from Alfred prefs.json)')
    parser.add_argument('--no-alfred', action='store_true', help='find hop hotkeys from the logs only')
    parser.add_argument('--scopes', type=int, help='keep only the N busiest scopes')
    parser.add_argument('--format', choices=('json', 'text'), default='json')
    parser.add_argument('--output', type=Path, help='write here instead of standard output')
    args = parser.parse_args()
    paths = [item['path'] for item in discover(args.directory)
             if item['source'] == 'native' and matches_device(item, args.device)]
    if not paths:
        parser.error('no monthly files found under %s' % args.directory)
    since = int((time.time() - args.days * 86400) * 1000) if args.days else None
    result = analyze(*load(paths, since), limit=args.top, min_count=args.min_count, min_days=args.min_days,
                     chain_gap_ms=int(args.chain_gap * 1000), include_editing=args.include_editing,
                     min_chain_share=args.min_chain_share,
                     hotkeys={} if args.no_alfred else alfred_hotkeys(args.alfred))
    if args.scopes:
        result['scopes'] = result['scopes'][:args.scopes]
    with contextlib.ExitStack() as stack:
        out = stack.enter_context(open(args.output, 'w')) if args.output else sys.stdout
        if args.format == 'text':
            render_text(result, out)
        else:
            json.dump(result, out, ensure_ascii=False, indent=1)
            out.write('\n')


if __name__ == '__main__':
    main()
