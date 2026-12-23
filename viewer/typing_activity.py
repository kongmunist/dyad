"""Physical-key interval proxy and optional burst sensitivity filter; no text decoding."""
from bisect import bisect_right
from collections import deque
import json
import re

BROWSERS = {'com.google.Chrome', 'com.google.Chrome.canary', 'org.chromium.Chromium',
            'com.brave.Browser', 'com.apple.Safari', 'org.webkit.nightly.WebKit',
            'com.microsoft.edgemac', 'com.operasoftware.OperaGX', 'company.thebrowser.Browser'}
BOUNDARIES = {'start', 'stop', 'pause', 'sleep', 'locked', 'session_inactive', 'display_sleep',
              'secure_input_on', 'secure_input_off'}


def is_game_context(context):
    if context.get('bundleID') == 'com.panic.bigwalk' or (context.get('app') or '').casefold() == 'big walk':
        return True
    return (context.get('bundleID') in BROWSERS and
            bool(re.match(r'^(?:jstris\b|openfront\b)', (context.get('title') or '').casefold())))


def is_non_typing_context(context):
    # A port can be reused for ordinary development; match the actual foreground task.
    return is_game_context(context) or (context.get('bundleID') in BROWSERS and
            bool(re.match(r'^face search\b', (context.get('title') or '').casefold())))


def typing_context_lookup(db, end):
    """Resolve foreground windows and recording boundaries by session/sequence."""
    columns = {r['name'] for r in db.execute('PRAGMA table_info(events)')}
    if not {'seq', 'context_id', 'session_id'} <= columns:
        return lambda session, seq: 1  # Legacy data has no foreground attribution.
    contexts = {}
    for row in db.execute('SELECT id,json FROM contexts'):
        try:
            context = json.loads(row['json'])
            if not isinstance(context, dict) or is_non_typing_context(context):
                continue
            contexts[row['id']] = (context.get('bundleID'), context.get('app'), context.get('pid'),
                                   context.get('windowToken'), context.get('document'))
        except (ValueError, TypeError):
            continue
    ranges, current, generation = {}, {}, 0
    for row in db.execute('''SELECT session_id,seq,kind,context_id,detail FROM events
            WHERE kind IN (1,4) AND epoch_ms<? ORDER BY session_id,seq''', (end,)):
        session = row['session_id']
        if row['kind'] == 1:
            identity = contexts.get(row['context_id'])
        elif row['detail'] in BOUNDARIES or (row['detail'] or '').startswith('ingress_dropped:'):
            identity = None
        else:
            continue
        if session in current and current[session] == identity:
            continue
        current[session] = identity
        generation += 1
        starts, values = ranges.setdefault(session, ([], []))
        starts.append(row['seq']); values.append(generation if identity is not None else 0)

    def lookup(session, seq):
        starts, values = ranges.get(session, ((), ()))
        index = bisect_right(starts, seq) - 1 if seq is not None else -1
        return values[index] if index >= 0 else 0
    return lookup


class TypingRhythm:
    """Text-like physical-key intervals, retaining short and repetitive real text.

    require_burst enables an unvalidated, stricter sensitivity analysis requiring
    five keys and three distinct non-space positions. It is not the default:
    control presses and actual typing cannot be separated perfectly from keys.
    """
    def __init__(self, require_burst=False):
        self.require_burst = require_burst
        self.reset()

    def reset(self):
        self.keys = deque(maxlen=5)
        self.context = None
        self.emitted = -1

    def push(self, epoch, source, code, flags=0, repeat=False, context=1):
        if (not context or source is None or repeat or code is None or not 0 <= code <= 50 or
                code in (36, 48) or (flags or 0) & ((1 << 18) | (1 << 19) | (1 << 20))):
            self.reset()
            return []
        if (context != self.context or
                self.keys and not 0 < source - self.keys[-1][1] <= 2_000_000_000):
            self.reset()
        self.context = context
        self.keys.append((epoch, source, code))
        if not self.require_burst:
            if len(self.keys) < 2:
                return []
            a, b = self.keys[-2], self.keys[-1]
            gap = (b[1] - a[1]) / 1e6
            return [(b[0], b[1], gap)] if 40 <= gap <= 2000 else []
        if len(self.keys) < 5 or len({key[2] for key in self.keys if key[2] != 49}) < 3:
            return []
        keys = list(self.keys)
        intervals = [(b[0], b[1], (b[1] - a[1]) / 1e6) for a, b in zip(keys, keys[1:])
                     if b[1] > self.emitted and 40_000_000 <= b[1] - a[1] <= 2_000_000_000]
        self.emitted = self.keys[-1][1]
        return intervals
