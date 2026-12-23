#!/usr/bin/env python3
"""Assign hotkey slots 1-3 to every app and website from what is usually done there.

This is the planning half of the hotkey layer; the app's `--run-hotkey` mode replays a slot.
It is deterministic: the same logs, run history and previous plan give the same plan.

For each scope (`app:<name>` or `web:<host>`, as in top_actions.py):

1. A candidate starts from a click that can be found again and pressed without a pointer:
   a control whose label or destination is the same nearly every time (not "Select CL-1042"),
   that accepted AXPress (or is a web control), takes keyboard focus, or is a menu-bar item.
   Context-menu items are excluded: they act on whatever was right-clicked.
2. The candidate grows into a chain while the next step usually follows: at least half of
   the times the last step happened, the same next step came within the chain gap. A chain
   stops before a step that cannot be replayed or that is risky.
3. Risky steps (buy, pay, send, delete, sign out and similar) are never automated. A chain
   stops in front of one and reports it as `stop_before`; a candidate that starts with one
   is dropped.
4. Candidates are ranked by the share of visits to the scope in which they happen. Hotkey
   runs count as use, because a replayed press leaves no click in the logs.
5. Slots are sticky. A slot keeps its action while that action still clears relaxed
   floors; only free slots are filled from the ranking, so numbers do not shuffle under the
   fingers. A slot that keeps failing when run is released.

`overrides.json` next to the plan can pin a slot (`{"scopes": {"web:x.com": {"1": {...}}}}`,
same shape as a plan slot) or clear one (`null`).
"""
import argparse
import collections
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from logs import DEFAULT, discover, matches_device
from top_actions import (COMMAND, CONTROL, DAY_MS, KEY_NAMES, OPTION, SHIFT, TEXT_ROLES, alfred_hotkeys, collect,
                         load, normalize_label)

VERSION = 1
SLOTS = ('1', '2', '3')
PASTE = 'cmd+V'                      # the one editing shortcut that may be a chain step
CONSTANT_SHARE = 0.8                 # a target is constant when one exact identity covers this much
IDENTITY_ORDER = ('url', 'name', 'inner', 'selector')
FAILURE_WINDOW_MS = 14 * DAY_MS
# Chrome lists AXPress for few web controls but performs it for all of these.
WEB_PRESS_ROLES = {'Link', 'Button', 'RadioButton', 'CheckBox', 'PopUpButton', 'MenuButton', 'Tab', 'MenuItem'}
NOT_STARTS = {'MenuBarItem', 'DockItem'}   # opening a menu or the Dock is not an activity
RISKY = re.compile(
    r'\b(buy|purchase|pay|payment|order|checkout|check out|submit|send|post|publish|reply|delete|remove|trash|'
    r'erase|discard|cancel|transfer|confirm|approve|accept|decline|reject|allow|deny|block|unsubscribe|'
    r'sign out|log out|logout|quit|force quit|restart|shut down|run payroll)\b', re.IGNORECASE)
MODIFIER_FLAGS = {'ctrl': CONTROL, 'alt': OPTION, 'shift': SHIFT, 'cmd': COMMAND}
KEY_CODES = {name: code for code, name in KEY_NAMES.items()}

DEFAULTS = dict(min_count=5, min_days=3, min_share=0.03, min_visits=10, follow=0.5, max_steps=4,
                chain_gap_ms=30_000)


def is_risky(step):
    return any(RISKY.search(str(step.get(field) or '')) for field in ('label', 'value'))


def key_step(combo):
    """A shortcut as a replayable step, or None for a key this tool cannot name."""
    *modifiers, key = combo.split('+')
    if key not in KEY_CODES or any(m not in MODIFIER_FLAGS for m in modifiers):
        return None
    flags = 0
    for modifier in modifiers:
        flags |= MODIFIER_FLAGS[modifier]
    return dict(type='key', combo=combo, key_code=KEY_CODES[key], flags=flags, label=combo)


def step_for(scope, key, web=False):
    """The replayable step for one stream item, or (None, reason)."""
    if key[0] == 'key':
        step = key_step(key[1])
        return (step, None) if step else (None, 'unknown key')
    role = scope['describe'][key]['role']
    # The first way of recognising the target that is the same nearly every time.
    total = scope['actions'][key]
    source = exact = None
    for candidate in IDENTITY_ORDER:
        seen = scope['variants'][key].get(candidate)
        if seen:
            value, most = sorted(seen.items(), key=lambda pair: (-pair[1], pair[0]))[0]
            if most / total >= CONSTANT_SHARE:
                source, exact = candidate, value
                break
    if source is None:
        return None, 'target varies'
    menu = scope['menus'][key].most_common(1)[0][0]
    if role == 'MenuItem' and menu == 'bar':
        action = 'menu'
    elif role == 'MenuItem' and menu == 'context':
        return None, 'context menu'
    elif role in TEXT_ROLES:
        action = 'focus'
    elif scope['pressable'][key] or (web and role in WEB_PRESS_ROLES):
        action = 'press'
    else:
        return None, 'not pressable'
    shown = exact if source == 'name' else scope['labels'][key].most_common(1)[0][0] or exact
    return dict(type='press', action=action, role=role, match=source, value=exact, label=shown), None


def slot_id(key):
    return json.dumps(key, ensure_ascii=False, separators=(',', ':'))


def title_of(steps, stop_before=None):
    names = [step.get('label') or step.get('value') or step.get('combo') for step in steps]
    return ' → '.join(names) + (' → (you) ' + stop_before if stop_before else '')


def candidates(scope, visits, runs, params, web=False):
    """Every replayable start in a scope with its most likely continuation, best first.
    `runs` maps slot id -> number of successful hotkey runs."""
    stream = sorted((item for item in scope['stream'] if item[2] is not None), key=lambda item: item[0])
    seen = collections.Counter(key for _, key, _ in stream)
    follows = collections.defaultdict(collections.Counter)
    for (t0, a, v0), (t1, b, v1) in zip(stream, stream[1:]):
        if v0 == v1 and t1 - t0 <= params['chain_gap_ms'] and a != b:
            follows[a][b] += 1
    found = []
    absorbed = set()
    for key in scope['actions']:
        role = scope['describe'][key]['role']
        first, _ = step_for(scope, key, web)
        if first is None or role in NOT_STARTS or is_risky(first):
            continue
        steps, chain, stop_before = [first], [key], None
        while len(steps) < params['max_steps']:
            options = sorted(follows[chain[-1]].items(), key=lambda pair: (-pair[1], repr(pair[0])))
            if not options or options[0][1] / max(seen[chain[-1]], 1) < params['follow'] or options[0][0] in chain:
                break
            following, _ = step_for(scope, options[0][0], web)
            if following is None or is_risky(following):
                if following is not None:
                    stop_before = following.get('label') or following.get('value')
                break
            # A step that mostly happens as this continuation is part of the chain, not a
            # separate hotkey of its own.
            if options[0][1] / max(seen[options[0][0]], 1) >= params['follow']:
                absorbed.add(slot_id(options[0][0]))
            steps.append(following); chain.append(options[0][0])
        identifier = slot_id(key)
        used = runs.get(identifier, 0)
        in_visits = len(scope['action_visits'][key]) + used
        found.append(dict(
            id=identifier, title=title_of(steps, stop_before), steps=steps, stop_before=stop_before,
            evidence=dict(count=scope['actions'][key] + used, days=len(scope['action_days'][key]),
                          visits=in_visits, scope_visits=visits, runs=used,
                          visit_share=round(min(1.0, in_visits / visits), 3) if visits else 0.0)))
    found.sort(key=lambda c: (-c['evidence']['visit_share'], -c['evidence']['count'], c['id']))
    return [c for c in found if c['id'] not in absorbed]


def clears(candidate, params, relaxed=False):
    evidence = candidate['evidence']
    if relaxed:      # hysteresis: an assigned slot is harder to lose than to win
        return evidence['count'] >= 3 and evidence['days'] >= 2 and evidence['visit_share'] >= params['min_share'] / 2
    return (evidence['count'] >= params['min_count'] and evidence['days'] >= params['min_days']
            and evidence['visit_share'] >= params['min_share'])


def assign(previous, ranked, params, failing=(), pins=None, now_ms=0):
    """Slots for one scope. `previous` is the old {slot: entry}; pins win, then held slots,
    then the ranking fills what is free, lowest number first."""
    pins = pins or {}
    by_id = {c['id']: c for c in ranked if c['id'] not in failing}
    slots = {}
    for number in SLOTS:
        if number in pins:
            if pins[number] is not None:
                slots[number] = dict(pins[number], pinned=True)
            continue
        held = (previous or {}).get(number)
        if held and not held.get('pinned') and held.get('id') in by_id and clears(by_id[held['id']], params, relaxed=True):
            slots[number] = dict(by_id[held['id']], since_ms=held.get('since_ms', now_ms))
    taken = {slot.get('id') for slot in slots.values()}
    free = [n for n in SLOTS if n not in slots and not (n in pins and pins[n] is None)]
    for candidate in ranked:
        if not free:
            break
        if candidate['id'] in taken or candidate['id'] in failing or not clears(candidate, params):
            continue
        slots[free.pop(0)] = dict(candidate, since_ms=now_ms)
        taken.add(candidate['id'])
    return slots


def read_runs(path, since_ms, now_ms):
    """Successful run counts and the slots that keep failing, per scope, from runs.jsonl."""
    used = collections.defaultdict(collections.Counter)
    recent = collections.defaultdict(lambda: [0, 0])
    try:
        lines = Path(path).read_text().splitlines()
    except OSError:
        lines = []
    for line in lines:
        try:
            run = json.loads(line)
            scope, identifier, when, ok = run['scope'], run['id'], run['t'], bool(run['ok'])
        except (ValueError, KeyError, TypeError):
            continue
        if run.get('dry_run') or when < (since_ms or 0):
            continue
        if ok:
            used[scope][identifier] += 1
        if now_ms - when <= FAILURE_WINDOW_MS:
            recent[(scope, identifier)][0] += 1
            recent[(scope, identifier)][1] += not ok
    failing = collections.defaultdict(set)
    for (scope, identifier), (attempts, failures) in recent.items():
        if attempts >= 3 and failures / attempts > 0.5:
            failing[scope].add(identifier)
    return used, failing


def build_plan(state, previous=None, used=None, failing=None, overrides=None, now_ms=0, **changes):
    """The whole plan from collected activity. Only scopes with at least one slot are listed."""
    params = dict(DEFAULTS, **changes)
    previous = (previous or {}).get('scopes', {})
    pinned = (overrides or {}).get('scopes', {})
    used = used or {}
    failing = failing or {}
    scopes = {}
    for name in sorted(set(state.scopes) | set(pinned)):
        scope = state.scopes.get(name)
        visits = state.visits.get(name, 0)
        ranked = candidates(scope, visits, used.get(name, {}), params, name.startswith('web:')) if scope and visits >= params['min_visits'] else []
        slots = assign((previous.get(name) or {}).get('slots'), ranked, params, failing.get(name, ()),
                       pinned.get(name), now_ms)
        if slots:
            scopes[name] = dict(visits=visits, slots=slots)
    return dict(version=VERSION, generated_ms=now_ms, parameters=params, scopes=scopes)


def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def write_atomically(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    handle, temporary = tempfile.mkstemp(prefix='.plan-', dir=path.parent)
    with os.fdopen(handle, 'w') as out:
        json.dump(value, out, ensure_ascii=False, indent=1)
        out.write('\n')
    os.replace(temporary, path)


def render_text(plan, out):
    order = sorted(plan['scopes'].items(), key=lambda pair: (-pair[1]['visits'], pair[0]))
    for name, scope in order:
        print('\n%s  visits=%d' % (name, scope['visits']), file=out)
        for number in SLOTS:
            slot = scope['slots'].get(number)
            if not slot:
                continue
            evidence = slot.get('evidence') or {}
            print('  %s  %3d%% of visits  %-4s %s%s' % (
                number, round(evidence.get('visit_share', 0) * 100), 'x%d' % evidence.get('count', 0),
                slot['title'], '  [pinned]' if slot.get('pinned') else ''), file=out)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--directory', type=Path, default=DEFAULT)
    parser.add_argument('--device', help='device name or hardware UUID (or its first 8+ characters)')
    parser.add_argument('--days', type=float, default=60, help='plan from the most recent N days (default 60)')
    parser.add_argument('--output', type=Path, help='plan file (default: <directory>/hotkeys/plan.json)')
    parser.add_argument('--dry-run', action='store_true', help='print the plan as text; write nothing')
    parser.add_argument('--fresh', action='store_true', help='ignore the previous plan (slots may move)')
    parser.add_argument('--min-share', type=float, default=DEFAULTS['min_share'],
                        help='share of visits an action needs to win a slot (default %(default)s)')
    parser.add_argument('--no-alfred', action='store_true')
    args = parser.parse_args()
    paths = [item['path'] for item in discover(args.directory)
             if item['source'] == 'native' and matches_device(item, args.device)]
    if not paths:
        parser.error('no monthly files found under %s' % args.directory)
    folder = args.directory / 'hotkeys'
    output = args.output or folder / 'plan.json'
    now_ms = int(time.time() * 1000)
    since = now_ms - int(args.days * DAY_MS)
    state = collect(*load(paths, since), hotkeys={} if args.no_alfred else alfred_hotkeys(), keep_editing={PASTE})
    used, failing = read_runs(folder / 'runs.jsonl', since, now_ms)
    plan = build_plan(state, None if args.fresh else read_json(output), used, failing,
                      read_json(folder / 'overrides.json'), now_ms, min_share=args.min_share)
    if args.dry_run:
        render_text(plan, sys.stdout)
    else:
        write_atomically(output, plan)
        print(json.dumps(dict(plan=str(output), scopes=len(plan['scopes']),
                              slots=sum(len(s['slots']) for s in plan['scopes'].values()))))


if __name__ == '__main__':
    main()
