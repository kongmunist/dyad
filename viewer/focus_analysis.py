"""Focus Score analysis engine for the Dyad viewer.

Mirrors Sources/DyadCore/FocusStateTracker.swift so historical timelines (1h..3mo)
and live Focus HUD scores use the exact same sustained-work scoring, taxonomy, and
5-second dwell-debounced switching model.
"""

from collections import defaultdict
import datetime
import math
from urllib.parse import urlparse

try:
    from personal_config import load_personal_config
except ImportError:
    from viewer.personal_config import load_personal_config

BUCKET_MS = 5 * 60 * 1000
MIN_SWITCH_DWELL_MS = 5_000

BROWSER_BUNDLES = {
    'com.google.chrome', 'com.google.chrome.canary', 'org.chromium.chromium',
    'com.apple.safari', 'com.brave.browser', 'company.thebrowser.browser',
    'com.operasoftware.operagx', 'org.mozilla.firefox', 'com.microsoft.edgemac',
    'net.mullvad.mullvadbrowser',
}
BROWSER_NAMES = {
    'google chrome', 'safari', 'arc', 'firefox', 'brave browser',
    'orion', 'zen', 'chromium', 'opera', 'mullvad browser',
}
CREATION_APPS = {
    'ghostty', 'pycharm', 'cursor', 'vs code', 'code', 'kicad', 'pcbnew', 'eeschema',
    'pcb editor', 'schematic editor', 'freecad', 'joulescope', 'antigravity',
    'arduino', 'arduino ide', 'python', 'python3', 'iterm2', 'terminal', 'xcode',
    'sublime text', 'blender', 'github desktop', 'bambu studio', 'lycheeslicer', 'plasticity',
    'coolterm', 'prusaslicer', 'nrf connect for desktop', 'codex', 'chatgpt', 'claude',
    'intellij idea', 'clion', 'webstorm', 'script editor', 'screen sharing',
    'obsidian', 'notes', 'keynote', 'preview', 'imovie', 'final cut pro',
    'granola', 'freeform', 'pages', 'numbers', 'inkscape', 'obs', 'textedit',
    'timing', 'wispr flow', 'dyad',
}
COMMS_APPS = {
    'messages', 'beeper', 'beeper desktop', 'superhuman', 'wechat', 'facetime',
    'zoom.us', 'zoom', 'signal', 'slack', 'discord', 'telegram', 'mail', 'whatsapp',
}
DISTRACTION_APPS = {
    'steam', 'steam_osx', 'ftl', 'muck', 'starbound', 'game.macos',
    'vlc', 'quicktime player', 'spotify', 'iphone mirroring', 'music', 'tv',
}
CREATION_DOMAINS = {
    'github.com', 'gist.github.com', 'gitlab.com', '127.0.0.1', 'localhost',
    'stackoverflow.com', 'cad.onshape.com', 'digikey.com', 'mouser.com', 'ti.com',
    'analog.com', 'chatgpt.com', 'chat.openai.com', 'chatgpt.site', 'admin.openai.com',
    'claude.ai', 'sunra.ai', 'jlcpcb.com', 'lcsc.com', 'cousinsuk.com', 'alibaba.com',
    'devzone.nordicsemi.com', 'developer.apple.com', 'vercel.com', 'vercel.app',
    'cloudflare.com', 'dash.cloudflare.com', 'aws.amazon.com', 'console.cloud.google.com',
    'docs.google.com', 'overleaf.com', 'figma.com', 'miro.com', 'airtable.com',
    'drive.google.com', 'notion.so',
    'canva.com', 'excalidraw.com', 'linear.app', 'runpod.io', 'studio.youtube.com',
    'app.mercury.com', 'app.kit.com', 'dashboard.stripe.com',
    'app.gusto.com', 'ship.pirateship.com', 'tools.usps.com', 'app.openseo.so', 'semrush.com',
    'us.posthog.com',
    'business.facebook.com', 'accountscenter.instagram.com', 'accountscenter.facebook.com',
    'wikipedia.org', 'en.wikipedia.org', 'google.com', 'arxiv.org', 'nature.com',
    'scholar.google.com', 'perplexity.ai', 'developer.spotify.com', 'substack.com', 'medium.com',
    'taobao.com', 'item.taobao.com', 'world.taobao.com', '1688.com',
    'expo.dev', 'appstoreconnect.apple.com', 'play.google.com', 'shippo.com',
    'apps.goshippo.com', 'calendly.com', 'luma.com', 'lu.ma', 'partiful.com',
}
COMMS_DOMAINS = {
    'mail.google.com', 'mail.superhuman.com', 'meet.google.com', 'messenger.com', 'app.slack.com',
    'discord.com', 'web.whatsapp.com', 'message.alibaba.com', 'teams.microsoft.com',
}
DISTRACTION_DOMAINS = {
    'youtube.com', 'm.youtube.com', 'youtu.be', 'x.com', 'twitter.com',
    'reddit.com', 'old.reddit.com', 'instagram.com', 'tiktok.com', 'facebook.com',
    'netflix.com', 'twitch.tv', 'hulu.com', 'max.com', 'disneyplus.com', 'primevideo.com',
    'jstris.jezevec10.com', 'tetr.io', 'openfront.io',
    'chess.com', 'lichess.org', 'news.ycombinator.com', 'amazon.com',
    'bilibili.com', 'espn.com', 'cosmos.so', 'pinterest.com',
}

# 3-Vector State Space sub-taxonomies
VECTOR_SHIP_APPS = {
    'kicad', 'pcbnew', 'eeschema', 'pcb editor', 'schematic editor', 'freecad',
    'joulescope', 'bambu studio', 'lycheeslicer', 'prusaslicer', 'nrf connect for desktop',
    'keynote', 'granola', 'xcode', 'github desktop',
}
VECTOR_SHIP_DOMAINS = {
    'github.com', 'gitlab.com',
    'expo.dev', 'appstoreconnect.apple.com', 'play.google.com', 'vercel.com', 'vercel.app',
    'cloudflare.com', 'dash.cloudflare.com', 'aws.amazon.com', 'console.cloud.google.com',
    'dashboard.stripe.com', 'app.mercury.com', 'app.kit.com', 'app.gusto.com',
    'ship.pirateship.com', 'tools.usps.com', 'shippo.com', 'apps.goshippo.com',
    'app.openseo.so', 'semrush.com', 'us.posthog.com',
    'business.facebook.com', 'studio.youtube.com', 'cad.onshape.com', 'jlcpcb.com', 'lcsc.com', 'alibaba.com',
    'digikey.com', 'mouser.com', 'canva.com', 'linear.app', 'runpod.io',
}
VECTOR_OUTBOUND_COMMS_APPS = {
    'superhuman', 'wechat', 'mail', 'slack', 'zoom', 'zoom.us', 'beeper', 'beeper desktop',
}
VECTOR_OUTBOUND_COMMS_DOMAINS = {
    'mail.google.com', 'mail.superhuman.com', 'meet.google.com', 'app.slack.com', 'message.alibaba.com',
    'teams.microsoft.com', 'calendly.com', 'luma.com', 'lu.ma',
}
VECTOR_PERSONAL_CHAT_APPS = {
    'messages', 'facetime', 'signal', 'discord', 'telegram', 'whatsapp',
}
VECTOR_READ_DOMAINS = {
    'arxiv.org', 'scholar.google.com', 'nature.com', 'wikipedia.org', 'en.wikipedia.org',
    'perplexity.ai', 'developer.spotify.com', 'substack.com', 'medium.com', 'lesswrong.com',
    'stackoverflow.com', 'devzone.nordicsemi.com', 'developer.apple.com',
    'digikey.com', 'mouser.com', 'ti.com', 'analog.com', 'lcsc.com',
    'cousinsuk.com', 'taobao.com', 'item.taobao.com', 'world.taobao.com', '1688.com',
    'google.com', 'github.com', 'gist.github.com',
}
VECTOR_WRITE_SYNTH_APPS = {'obsidian', 'notes', 'freeform', 'preview', 'pages'}
VECTOR_WRITE_SYNTH_DOMAINS = {
    'docs.google.com', 'overleaf.com', 'notion.so', 'figma.com', 'miro.com',
    'excalidraw.com', 'airtable.com',
}
VECTOR_AI_EXPLORE_APPS = {'claude', 'chatgpt', 'codex', 'antigravity'}
VECTOR_AI_EXPLORE_DOMAINS = {'claude.ai', 'chatgpt.com', 'chat.openai.com', 'perplexity.ai', 'sunra.ai'}
VECTOR_IMPULSE_HOSTS = {'youtube.com', 'm.youtube.com', 'youtu.be', 'jstris.jezevec10.com', 'tetr.io'}


def _focus_overrides():
    cfg = load_personal_config()
    f = cfg.get('focus')
    return f if isinstance(f, dict) else {}


def _effective_set(base, key):
    extra = _focus_overrides().get(key) or []
    if not extra:
        return base
    return base | {str(x).strip().lower() for x in extra if str(x).strip()}

# Fixed empirical calibration anchors from 67-day reference (2026-10-07..2026-12-12)
# Keeps scores invariant across 1d / 1wk / 1mo / 3mo viewer ranges.
_FLOW_ANCHORS = (0.28, 0.409, 0.838, 0.938)   # min, p5, p95, max
_EXT_ANCHORS = (0.0, 0.0, 8.931, 11.609)      # zero_floor, lo, p95, max
_RES_ANCHORS = (0.0, 0.0, 5.926, 9.646)       # zero_floor, lo, p95, max


def is_browser(app, bundle_id):
    return (bundle_id or '').lower() in BROWSER_BUNDLES or (app or '').lower() in BROWSER_NAMES


def is_transient_noise(app, bundle_id, url, title, role=None):
    app_name = (app or '').strip()
    la = app_name.lower()
    lb = (bundle_id or '').lower()
    ru = (url or '').strip()
    lu = ru.lower()
    lt = (title or '').strip().lower()
    clean_role = (role or '').strip()
    if not app_name and not ru:
        return True
    if la in ('alfred', 'spotlight', 'raycast', 'loginwindow', 'screensaverengine', 'usernotificationcenter', 'user notification center') or any(k in lb for k in ('alfred', 'spotlight', 'raycast', 'loginwindow', 'usernotificationcenter')):
        return True
    if (la == 'messages' or lb == 'com.apple.mobilesms') and not lt and not clean_role:
        return True
    if is_browser(app_name, lb):
        if not ru and not lt:
            return True
        if lu.startswith(('chrome://', 'chrome-extension://', 'about:', 'edge://', 'brave://', 'safari-extension://')):
            return True
    return False


def _extract_host(url, lower_title):
    if url:
        try:
            host = (urlparse(url).hostname or '').lower()
            if host:
                return host[4:] if host.startswith('www.') else host
        except ValueError:
            pass
    aliases = _focus_overrides().get('domainTitleAliases') or {}
    if isinstance(aliases, dict):
        for needle, host in aliases.items():
            if needle and str(needle).lower() in lower_title:
                return str(host).lower()
    for needle, host in (
        ('youtube', 'youtube.com'),
        ('gmail', 'mail.google.com'),
        (' - mail', 'mail.google.com'),
        ('github', 'github.com'),
        ('google docs', 'docs.google.com'),
        ('google sheets', 'docs.google.com'),
        ('google slides', 'docs.google.com'),
        ('chatgpt', 'chatgpt.com'),
        ('jstris', 'jstris.jezevec10.com'),
        ('reddit', 'reddit.com'),
        (' / x', 'x.com'),
        ('twitter', 'x.com'),
    ):
        if needle in lower_title:
            return host
    return None


def _longest_domain_match(host, domain_set):
    best = 0
    for d in domain_set:
        if host == d or host.endswith('.' + d):
            if len(d) > best:
                best = len(d)
    return best


def classify_segment(app, bundle_id, url, title):
    app_name = (app or '').strip()
    lb = (bundle_id or '').lower()
    lt = (title or '').lower()

    overrides = _focus_overrides()
    brand_keywords = [str(k).strip().lower() for k in (overrides.get('brandKeywords') or []) if str(k).strip()]

    if is_browser(app_name, lb):
        host = _extract_host(url, lt)
        lu = (url or '').lower()
        if host:
            if host == 'studio.youtube.com':
                return 'creation', host
            if host in ('youtube.com', 'm.youtube.com') and any(
                f'@{kw}' in lu or f'@{kw}' in lt or kw in lt for kw in brand_keywords
            ):
                return 'creation', 'youtube.com (Brand)'
            if host in ('instagram.com', 'facebook.com') and any(kw in lt for kw in brand_keywords):
                return 'creation', f'{host} (Work)'
            cr_len = _longest_domain_match(host, _effective_set(CREATION_DOMAINS, 'creationDomains'))
            cm_len = _longest_domain_match(host, COMMS_DOMAINS)
            ds_len = _longest_domain_match(host, DISTRACTION_DOMAINS)
            best = max(cr_len, cm_len, ds_len)
            if best > 0:
                if cm_len == best:
                    return 'comms', host
                if cr_len == best:
                    return 'creation', host
                return 'distraction', host
            if 'youtube' in lt:
                return 'distraction', host
            if 'overleaf' in lt or 'onshape' in lt:
                return 'creation', host
            return 'other', host
        if 'youtube' in lt:
            return 'distraction', 'Browser'
        if 'overleaf' in lt or 'onshape' in lt:
            return 'creation', 'Browser'
        return 'other', app_name or 'Browser'

    if lb == 'com.openai.codex':
        return 'creation', 'Codex'
    custom_bundles = {str(b).strip().lower() for b in (overrides.get('creationBundleIDs') or []) if str(b).strip()}
    if lb and lb in custom_bundles:
        return 'creation', app_name or lb

    la = app_name.lower()
    if la == 'messages':
        for thread in (overrides.get('priorityMessageThreads') or []):
            if not isinstance(thread, dict):
                continue
            kw = str(thread.get('keyword') or '').strip().lower()
            lbl = str(thread.get('label') or '').strip()
            if kw and lbl and kw in lt:
                return 'creation', f'Messages ({lbl})'
    if (
        la in _effective_set(CREATION_APPS, 'creationApps')
        or lb.startswith('org.kicad.')
        or lb == 'com.jetperch.joulescope'
        or any(k in lb for k in ('xcode', 'vscode', 'cursor', 'ghostty', 'freecad', 'antigravity'))
    ):
        return 'creation', app_name or lb
    if la in COMMS_APPS or lb == 'us.zoom.xos':
        return 'comms', app_name or lb
    if la in DISTRACTION_APPS:
        return 'distraction', app_name or lb
    return 'other', app_name or 'Unknown'


def compute_score(creation_frac, comms_frac, distraction_frac, osc_per_min):
    """Exact mirror of FocusStateTracker.computeScore."""
    non_distraction = max(0.0, 1.0 - distraction_frac)
    base = non_distraction * 100.0
    thrash_penalty = min(58.0, max(0.0, (osc_per_min - 0.30) * 58.0))
    drift_penalty = max(0.0, (distraction_frac - 0.15) * 50.0)
    return max(0, min(100, int(round(base - thrash_penalty - drift_penalty))))


def score_verdict(score, state=None):
    if state == 'drift' or score < 38:
        return 'Off track'
    if state == 'thrash':
        return 'Scattered'
    if state == 'slipping' or score < 52:
        return 'Slipping'
    if score >= 88:
        return 'Locked in'
    if score >= 70:
        return 'Doing well'
    return 'Doing okay'


def _classify_bucket_state(cr_f, cm_f, ds_f, osc_per_min, entropy, active_s, local_hour):
    if active_s < 20:
        return 'idle'
    drift_thr = 0.30 if 0 <= local_hour <= 4 else 0.45
    if ds_f >= drift_thr:
        return 'drift'
    if osc_per_min >= 1.00 and entropy >= 1.80:
        return 'thrash'
    ops_f = max(0.0, 1.0 - cr_f - cm_f - ds_f)
    if max(cr_f, cm_f, ops_f) >= 0.75 and ds_f <= 0.10 and osc_per_min <= 0.45:
        return 'flow'
    if ds_f >= 0.20:
        return 'slipping'
    if cr_f >= 0.50:
        return 'deepWork'
    if cm_f >= 0.40:
        return 'comms'
    if ops_f >= 0.40:
        return 'ops'
    return 'working'


def _segments_to_spans(segments, start_ms, end_ms):
    spans = []
    for seg in segments or []:
        ctx = seg.get('context') or {}
        if ctx.get('state', 'active') != 'active':
            continue
        app = ctx.get('app')
        bundle = ctx.get('bundleID')
        url = ctx.get('url') or ctx.get('document')
        title = ctx.get('title')
        role = ctx.get('role')
        if is_transient_noise(app, bundle, url, title, role=role):
            continue
        s = max(int(seg['start']), start_ms)
        e = min(int(seg['end']), end_ms)
        if e <= s:
            continue
        cat, label = classify_segment(app, bundle, url, title)
        if spans and spans[-1][2] == cat and spans[-1][3] == label and s - spans[-1][1] <= 2000:
            spans[-1] = (spans[-1][0], max(spans[-1][1], e), cat, label)
        else:
            spans.append((s, e, cat, label))
    return spans


def _aggregate_spans(spans, win_start, win_end):
    total_ms = 0
    cr_ms = cm_ms = ds_ms = 0
    ctx_ms = defaultdict(int)
    cat_runs = []

    for s0, e0, cat, label in spans:
        if e0 <= win_start:
            continue
        if s0 >= win_end:
            break
        s = max(s0, win_start)
        e = min(e0, win_end)
        dur = e - s
        if dur <= 0:
            continue
        total_ms += dur
        if cat == 'creation':
            cr_ms += dur
        elif cat == 'comms':
            cm_ms += dur
        elif cat == 'distraction':
            ds_ms += dur
        ctx_ms[label] += dur
        if cat_runs and cat_runs[-1][2] == cat and s - cat_runs[-1][1] <= 5000:
            cat_runs[-1] = (cat_runs[-1][0], max(cat_runs[-1][1], e), cat)
        else:
            cat_runs.append((s, e, cat))

    if total_ms <= 0:
        return None

    debounced = []
    for rs, re, rcat in cat_runs:
        if re - rs < MIN_SWITCH_DWELL_MS:
            continue
        if debounced and debounced[-1][2] == rcat and rs - debounced[-1][1] <= 15_000:
            debounced[-1] = (debounced[-1][0], max(debounced[-1][1], re), rcat)
        else:
            debounced.append((rs, re, rcat))

    cross_count = 0
    for i in range(1, len(debounced)):
        if debounced[i][2] != debounced[i - 1][2] and debounced[i][0] - debounced[i - 1][1] <= 120_000:
            cross_count += 1

    active_s = total_ms / 1000.0
    active_min = max(active_s / 60.0, 0.5)
    osc_per_min = cross_count / active_min

    entropy = 0.0
    dom_label, dom_ms = '', -1
    for lbl, d in ctx_ms.items():
        p = d / total_ms
        if p > 0:
            entropy -= p * math.log2(p)
        if d > dom_ms:
            dom_ms = d
            dom_label = lbl

    cr_f = min(1.0, cr_ms / total_ms)
    cm_f = min(1.0, cm_ms / total_ms)
    ds_f = min(1.0, ds_ms / total_ms)
    ops_f = max(0.0, 1.0 - cr_f - cm_f - ds_f)
    score = compute_score(cr_f, cm_f, ds_f, osc_per_min)
    local_hour = datetime.datetime.fromtimestamp(win_start / 1000.0).hour
    state = _classify_bucket_state(cr_f, cm_f, ds_f, osc_per_min, entropy, active_s, local_hour)
    return {
        'start': win_start,
        'end': win_end,
        'active_ms': total_ms,
        'score': score,
        'state': state,
        'verdict': score_verdict(score, state),
        'creation_frac': round(cr_f, 3),
        'comms_frac': round(cm_f, 3),
        'ops_frac': round(ops_f, 3),
        'distraction_frac': round(ds_f, 3),
        'osc_per_min': round(osc_per_min, 2),
        'dominant_context': dom_label,
    }


def compute_focus_buckets(segments, start_ms, end_ms):
    """Return 5-minute Focus Score buckets across [start_ms, end_ms] (fast single pass)."""
    spans = _segments_to_spans(segments, start_ms, end_ms)
    if not spans:
        return []

    # Bucket-indexed sweep: O(N + B) instead of O(N * B) so 3-month ranges stay fast!
    by_bucket = defaultdict(list)
    for s, e, cat, label in spans:
        b0 = s // BUCKET_MS
        b1 = (e - 1) // BUCKET_MS
        for bi in range(b0, b1 + 1):
            by_bucket[bi].append((s, e, cat, label))

    buckets = []
    for bi in sorted(by_bucket.keys()):
        b_start = bi * BUCKET_MS
        b_end = min(end_ms, b_start + BUCKET_MS)
        agg = _aggregate_spans(by_bucket[bi], max(b_start, start_ms), b_end)
        if agg and agg['active_ms'] >= 15_000:
            agg['bucket_index'] = bi
            buckets.append(agg)
    return buckets


def compute_focus_analysis(segments, start_ms, end_ms, day_start_minutes=420, recorded_samples=None):
    """Full Focus Score report for /api/focus: 5-min buckets, daily trend, 24h circadian rhythm, and top contexts."""
    buckets = compute_focus_buckets(segments, start_ms, end_ms)

    # Overlay any persisted live focus_score records if a bucket wasn't reconstructed (or record live count).
    recorded_by_idx = {}
    for row in recorded_samples or []:
        fs = (row.get('data') or {}).get('focus_score') if isinstance(row, dict) else None
        if isinstance(fs, dict) and 'bucket_index' in fs:
            recorded_by_idx[int(fs['bucket_index'])] = fs
    for b in buckets:
        if b['bucket_index'] in recorded_by_idx:
            b['recorded'] = True

    # Aggregate overall summary, daily bars (using Settings day_start_minutes), and 24-hour circadian profile.
    total_active_ms = 0
    weighted_score_sum = 0.0
    weighted_osc_sum = 0.0
    good_ms = okay_ms = off_ms = 0
    creating_ms = comms_ms = ops_ms = distraction_ms = 0
    thrash_buckets = 0

    daily_acc = defaultdict(lambda: {
        'active_ms': 0, 'score_sum': 0.0, 'osc_sum': 0.0,
        'good_ms': 0, 'okay_ms': 0, 'off_ms': 0,
        'creating_ms': 0, 'comms_ms': 0, 'ops_ms': 0, 'distraction_ms': 0,
    })
    hourly_acc = {h: {'active_ms': 0, 'score_sum': 0.0, 'buckets': 0} for h in range(24)}
    ctx_acc = defaultdict(lambda: {'active_ms': 0, 'score_sum': 0.0, 'cat_counts': defaultdict(int)})

    day_shift_sec = int(day_start_minutes) * 60
    for b in buckets:
        ms = b['active_ms']
        sc = b['score']
        total_active_ms += ms
        weighted_score_sum += sc * ms
        weighted_osc_sum += b['osc_per_min'] * ms
        if sc >= 70:
            good_ms += ms
        elif sc >= 52:
            okay_ms += ms
        else:
            off_ms += ms
        cr = int(round(ms * b['creation_frac']))
        cm = int(round(ms * b['comms_frac']))
        ds = int(round(ms * b['distraction_frac']))
        op = max(0, ms - cr - cm - ds)
        creating_ms += cr
        comms_ms += cm
        ops_ms += op
        distraction_ms += ds
        if b['state'] == 'thrash':
            thrash_buckets += 1

        # Logical day key respecting day_start_minutes
        dt = datetime.datetime.fromtimestamp(b['start'] / 1000.0)
        logical_dt = dt - datetime.timedelta(seconds=day_shift_sec)
        dkey = logical_dt.strftime('%Y-%m-%d')
        da = daily_acc[dkey]
        da['active_ms'] += ms
        da['score_sum'] += sc * ms
        da['osc_sum'] += b['osc_per_min'] * ms
        if sc >= 70:
            da['good_ms'] += ms
        elif sc >= 52:
            da['okay_ms'] += ms
        else:
            da['off_ms'] += ms
        da['creating_ms'] += cr
        da['comms_ms'] += cm
        da['ops_ms'] += op
        da['distraction_ms'] += ds

        ha = hourly_acc[dt.hour]
        ha['active_ms'] += ms
        ha['score_sum'] += sc * ms
        ha['buckets'] += 1

        dom = b['dominant_context']
        if dom:
            ca = ctx_acc[dom]
            ca['active_ms'] += ms
            ca['score_sum'] += sc * ms
            main_cat = max(
                (('creation', b['creation_frac']), ('comms', b['comms_frac']), ('distraction', b['distraction_frac']), ('other', b['ops_frac'])),
                key=lambda x: x[1],
            )[0]
            ca['cat_counts'][main_cat] += ms

    avg_score = int(round(weighted_score_sum / total_active_ms)) if total_active_ms else 0
    avg_osc = round(weighted_osc_sum / total_active_ms, 2) if total_active_ms else 0.0

    daily = []
    for dkey in sorted(daily_acc.keys()):
        da = daily_acc[dkey]
        am = da['active_ms']
        if am <= 0:
            continue
        sc = int(round(da['score_sum'] / am))
        daily.append({
            'date': dkey,
            'avg_score': sc,
            'verdict': score_verdict(sc),
            'active_ms': am,
            'good_ms': da['good_ms'],
            'okay_ms': da['okay_ms'],
            'off_ms': da['off_ms'],
            'creating_ms': da['creating_ms'],
            'comms_ms': da['comms_ms'],
            'ops_ms': da['ops_ms'],
            'distraction_ms': da['distraction_ms'],
            'avg_osc': round(da['osc_sum'] / am, 2),
        })

    hourly = []
    start_hour = (int(day_start_minutes) // 60) % 24
    for offset in range(24):
        h = (start_hour + offset) % 24
        ha = hourly_acc[h]
        hourly.append({
            'hour': h,
            'active_ms': ha['active_ms'],
            'avg_score': int(round(ha['score_sum'] / ha['active_ms'])) if ha['active_ms'] else None,
            'buckets': ha['buckets'],
        })

    contexts = []
    for name, ca in sorted(ctx_acc.items(), key=lambda kv: -kv[1]['active_ms'])[:16]:
        am = ca['active_ms']
        top_cat = max(ca['cat_counts'].items(), key=lambda kv: kv[1])[0] if ca['cat_counts'] else 'other'
        contexts.append({
            'name': name,
            'category': top_cat,
            'active_ms': am,
            'avg_score': int(round(ca['score_sum'] / am)) if am else 0,
        })

    return {
        'start': start_ms,
        'end': end_ms,
        'summary': {
            'avg_score': avg_score,
            'verdict': score_verdict(avg_score) if total_active_ms else 'No data',
            'active_ms': total_active_ms,
            'good_ms': good_ms,
            'okay_ms': okay_ms,
            'off_ms': off_ms,
            'creating_ms': creating_ms,
            'comms_ms': comms_ms,
            'ops_ms': ops_ms,
            'distraction_ms': distraction_ms,
            'avg_osc': avg_osc,
            'thrash_buckets': thrash_buckets,
            'recorded_buckets': len(recorded_by_idx),
            'total_buckets': len(buckets),
        },
        # Return full 5-min buckets for <= 7 days; for 1mo/3mo daily + hourly + contexts carry the trend cleanly
        'buckets': buckets if (end_ms - start_ms) <= 8 * 86_400_000 else buckets[-288:],
        'daily': daily,
        'hourly': hourly,
        'contexts': contexts,
        'vectors': compute_founder_vectors(segments, start_ms, end_ms, day_start_minutes=day_start_minutes),
    }


def _scale_anchored(val, anchors, zero_floor=False):
    mn, lo, hi, mx = anchors
    if val is None:
        return 0.0
    if zero_floor and val <= lo:
        return 0.0
    if val <= lo:
        if lo <= mn:
            return 0.0
        return round(max(0.0, min(8.0, 8.0 * (val - mn) / (lo - mn))), 1)
    if val <= hi:
        base_lo = 0.0 if zero_floor else 8.0
        return round(base_lo + (92.0 - base_lo) * (val - lo) / max(1e-9, hi - lo), 1)
    # Smooth tail above p95 toward 100
    extra = (val - hi) / max(1e-9, mx - hi)
    return round(min(100.0, 92.0 + 8.0 * (extra / (1.0 + 0.25 * max(0.0, extra - 1.0)))), 1)


def _vector_archetype(flow, external, research, active_h, hard_m):
    hi_f, hi_e, hi_r = flow >= 60.0, external >= 60.0, research >= 60.0
    if active_h < 2.0 or (flow < 35.0 and external < 35.0 and research < 35.0) or (flow < 20.0 and research < 25.0 and hard_m >= 120.0):
        return 'Rest / Leisure'
    if hi_f and hi_e and hi_r:
        return 'Triple-Threat Peak'
    if hi_f and hi_e:
        return 'Locked-In Shipper'
    if hi_f and hi_r:
        return 'Deep Researcher'
    if hi_e and hi_r and not hi_f:
        return 'High-Output Crunch'
    if hi_e and not hi_f:
        return 'Messy Shipper'
    if hi_r and not hi_f:
        return 'Scattered Explorer'
    if hi_f:
        return 'Clean Builder'
    return 'Moderate Grind'


def compute_founder_vectors(segments, start_ms, end_ms, day_start_minutes=420):
    """Compute the 3 orthogonal founder basis vectors per logical day (pure stdlib, fixed 67d anchors):
      1. flow     — Flow Ease (rate-based absorption, low core distraction, low YT/Tetris flow breaks, low thrash)
      2. external — External / User-Touching Output (shipping, hardware/ops surfaces, outbound comms)
      3. research — Research & Synthesis (specs/writing, technical reading/datasheets, AI exploration)
    """
    day_shift_sec = int(day_start_minutes) * 60
    by_day = defaultdict(list)

    for seg in segments or []:
        ctx = seg.get('context') or {}
        if ctx.get('state', 'active') != 'active':
            continue
        app = (ctx.get('app') or '').strip()
        bundle = (ctx.get('bundleID') or '').strip()
        url = (ctx.get('url') or ctx.get('document') or '').strip()
        title = (ctx.get('title') or '').strip()
        role = ctx.get('role')
        if is_transient_noise(app, bundle, url, title, role=role):
            continue
        s = max(int(seg['start']), start_ms)
        e = min(int(seg['end']), end_ms)
        if e <= s:
            continue
        cat, label = classify_segment(app, bundle, url, title)
        la = app.lower()
        lb = bundle.lower()
        lt = title.lower()
        host = _extract_host(url, lt) if is_browser(app, lb) else None

        # Split across logical day boundaries respecting Settings day_start_minutes
        cur = s
        while cur < e:
            dt = datetime.datetime.fromtimestamp(cur / 1000.0)
            logical = dt - datetime.timedelta(seconds=day_shift_sec)
            dkey = logical.strftime('%Y-%m-%d')
            next_logical_midnight = datetime.datetime(logical.year, logical.month, logical.day) + datetime.timedelta(days=1)
            next_wall = next_logical_midnight + datetime.timedelta(seconds=day_shift_sec)
            piece_end = min(e, int(next_wall.timestamp() * 1000))
            if piece_end <= cur:
                piece_end = e
            by_day[dkey].append((cur, piece_end, cat, label, la, host))
            cur = piece_end

    daily = []
    intraday = []
    want_intraday = (end_ms - start_ms) <= 2 * 86_400_000
    for dkey in sorted(by_day.keys()):
        items = sorted(by_day[dkey], key=lambda x: x[0])
        active_ms = sum(b - a for a, b, *_ in items)
        if active_ms < 60_000:
            continue

        def _score_items(sub_items):
            cr_bouts = []
            cur_cr = 0
            cur_cr_end = None
            first_act = sub_items[0][0]
            first_d15 = None

            hard_bouts = []
            cur_h = 0
            cur_h_end = None
            hard_tot_ms = 0
            hard_core_ms = 0
            yt_tet_breaks = 0
            cr_streak = 0

            ship_ms = 0
            out_comms_ms = 0
            pchat_ms = 0
            read_ms = 0
            write_ms = 0
            ai_ms = 0
            ship_hosts = set()
            res_hosts = set()
            cat_runs = []
            prev = None
            sub_active_ms = 0

            for a, b, cat, label, la, host in sub_items:
                dur = b - a
                if dur <= 0:
                    continue
                sub_active_ms += dur
                if cat_runs and cat_runs[-1][2] == cat and a - cat_runs[-1][1] <= 5_000:
                    cat_runs[-1] = (cat_runs[-1][0], max(cat_runs[-1][1], b), cat)
                else:
                    cat_runs.append((a, b, cat))
                mid_hr = datetime.datetime.fromtimestamp(((a + b) // 2) / 1000.0).hour

                if cat == 'distraction':
                    hard_tot_ms += dur
                    if 5 <= mid_hr < 23:
                        hard_core_ms += dur
                    if cur_h_end is not None and a - cur_h_end <= 20_000:
                        cur_h += dur
                    else:
                        if cur_h > 0:
                            hard_bouts.append(cur_h)
                        cur_h = dur
                        is_impulse = (host in VECTOR_IMPULSE_HOSTS) or (label in ('YouTube', 'youtube.com', 'jstris.jezevec10.com', 'tetr.io'))
                        if dur >= 3_000 and is_impulse and cr_streak >= 180_000:
                            yt_tet_breaks += 1
                    cur_h_end = b
                else:
                    if cur_h > 0 and b - (cur_h_end or b) > 20_000:
                        hard_bouts.append(cur_h)
                        cur_h = 0
                        cur_h_end = None

                if cat == 'creation':
                    if cur_cr_end is not None and a - cur_cr_end <= 90_000:
                        cur_cr += dur
                    else:
                        if cur_cr > 0:
                            cr_bouts.append(cur_cr)
                        cur_cr = dur
                    cur_cr_end = b
                    cr_streak = (cr_streak + dur) if (prev and a - prev[1] <= 60_000) else dur
                    if first_d15 is None and cur_cr >= 10 * 60_000:
                        first_d15 = a
                else:
                    if cat == 'distraction' and dur >= 15_000:
                        if cur_cr > 0:
                            cr_bouts.append(cur_cr)
                            cur_cr = 0
                            cur_cr_end = None
                    elif cur_cr_end is not None and b - cur_cr_end > 120_000:
                        if cur_cr > 0:
                            cr_bouts.append(cur_cr)
                            cur_cr = 0
                            cur_cr_end = None
                    if dur >= 30_000 or cat in ('distraction', 'comms'):
                        cr_streak = 0

                if (
                    la in _effective_set(VECTOR_SHIP_APPS, 'shipApps')
                    or (host and _longest_domain_match(host, _effective_set(VECTOR_SHIP_DOMAINS, 'shipDomains')) > 0)
                    or label == 'youtube.com (Brand)'
                    or label.startswith('Messages (')
                ):
                    ship_ms += dur
                    ship_hosts.add(host or label)
                if la in VECTOR_OUTBOUND_COMMS_APPS or (host and _longest_domain_match(host, VECTOR_OUTBOUND_COMMS_DOMAINS) > 0):
                    out_comms_ms += dur
                elif cat == 'comms' and (la in VECTOR_PERSONAL_CHAT_APPS or host in ('messenger.com', 'discord.com', 'web.whatsapp.com')):
                    pchat_ms += dur

                if host and _longest_domain_match(host, VECTOR_READ_DOMAINS) > 0:
                    read_ms += dur
                    res_hosts.add(host)
                if la in VECTOR_WRITE_SYNTH_APPS or (host and _longest_domain_match(host, VECTOR_WRITE_SYNTH_DOMAINS) > 0):
                    write_ms += dur
                if la in _effective_set(VECTOR_AI_EXPLORE_APPS, 'aiApps') or (host and _longest_domain_match(host, VECTOR_AI_EXPLORE_DOMAINS) > 0):
                    ai_ms += dur

                prev = (a, b, cat)

            if cur_cr > 0:
                cr_bouts.append(cur_cr)
            if cur_h > 0:
                hard_bouts.append(cur_h)

            debounced = []
            for ra, rb, rcat in cat_runs:
                if rb - ra < MIN_SWITCH_DWELL_MS:
                    continue
                if debounced and debounced[-1][2] == rcat and ra - debounced[-1][1] <= 15_000:
                    debounced[-1] = (debounced[-1][0], max(debounced[-1][1], rb), rcat)
                else:
                    debounced.append((ra, rb, rcat))
            switches = sum(
                1 for idx in range(1, len(debounced))
                if debounced[idx][2] != debounced[idx - 1][2]
                and (debounced[idx][0] - debounced[idx - 1][1]) <= 120_000
            )

            tot_cr_ms = sum(cr_bouts)
            active_h = sub_active_ms / 3_600_000.0
            cr_h = tot_cr_ms / 3_600_000.0

            def _bout_weight(ms):
                mins = ms / 60_000.0
                if mins >= 15.0:
                    return 1.0
                if mins <= 5.0:
                    return 0.0
                return (mins - 5.0) / 10.0

            deep15_ms = sum(x * _bout_weight(x) for x in cr_bouts)
            deep15_share = (deep15_ms / tot_cr_ms) if tot_cr_ms > 60_000 else 0.0
            longest_m = max(cr_bouts, default=0) / 60_000.0
            elapsed_m = min(180.0, max(1.0, sub_active_ms / 60_000.0))
            startup_m = min(180.0, max(0.0, (first_d15 - first_act) / 60_000.0)) if first_d15 is not None else elapsed_m

            derails_n = sum(1 for x in hard_bouts if x >= 300_000)
            core_hard_pct = 100.0 * hard_core_ms / max(sub_active_ms, 1)
            derails_h = derails_n / max(active_h, 0.5)
            imp_h = yt_tet_breaks / max(cr_h, 0.25)
            thrash_h = switches / max(active_h, 0.25)

            if active_h < 0.05 or cr_h < (2.0 / 60.0):
                flow_raw = None
            else:
                longest_target = min(55.0, max(15.0, cr_h * 35.0))
                absorption = 0.65 * deep15_share + 0.35 * min(1.0, longest_m / longest_target)
                cleanliness = (
                    1.0
                    - min(1.0, core_hard_pct / 22.0) * 0.45
                    - min(1.0, derails_h / 0.85) * 0.30
                    - min(1.0, imp_h / 0.70) * 0.25
                )
                low_friction = 1.0 - 0.65 * min(1.0, thrash_h / 60.0) - 0.35 * (startup_m / 180.0)
                flow_raw = 0.42 * absorption + 0.38 * cleanliness + 0.20 * low_friction

            ext_raw = (
                1.15 * (ship_ms / 3_600_000.0)
                + 0.90 * (out_comms_ms / 3_600_000.0)
                + 0.35 * math.log1p(len(ship_hosts))
                + 0.25 * math.log1p((pchat_ms / 3_600_000.0) * 2.0)
                + 0.22 * cr_h
            )
            res_raw = (
                1.40 * (write_ms / 3_600_000.0)
                + 1.00 * (read_ms / 3_600_000.0)
                + 1.15 * (ai_ms / 3_600_000.0)
                + 0.25 * math.log1p(len(res_hosts))
            )

            sc_flow = _scale_anchored(flow_raw, _FLOW_ANCHORS, zero_floor=False)
            sc_ext = _scale_anchored(ext_raw, _EXT_ANCHORS, zero_floor=True)
            sc_res = _scale_anchored(res_raw, _RES_ANCHORS, zero_floor=True)
            arch = _vector_archetype(sc_flow, sc_ext, sc_res, active_h, hard_tot_ms / 60_000.0)
            return {
                'active_ms': sub_active_ms,
                'creation_ms': tot_cr_ms,
                'flow': sc_flow,
                'external': sc_ext,
                'research': sc_res,
                'archetype': arch,
                'deep15_share': round(100.0 * deep15_share, 1),
                'longest_cr_m': round(longest_m, 1),
                'hard_core_pct': round(core_hard_pct, 1),
                'derails_n': derails_n,
                'yt_tet_breaks': yt_tet_breaks,
                'thrash_per_h': round(thrash_h, 1),
                'ship_ops_m': round(ship_ms / 60_000.0, 1),
                'outbound_comms_m': round(out_comms_ms / 60_000.0, 1),
                'write_synth_m': round(write_ms / 60_000.0, 1),
                'read_m': round(read_ms / 60_000.0, 1),
                'ai_explore_m': round(ai_ms / 60_000.0, 1),
                'res_hosts_n': len(res_hosts),
            }

        full_row = _score_items(items)
        full_row['date'] = dkey
        daily.append(full_row)

        if want_intraday:
            # Build hourly cumulative-so-far points across this logical day so the user watches Flow/Ext/Res evolve over the day
            first_ts = items[0][0]
            last_ts = items[-1][1]
            # Bucket on 30-min grid if range <= 6h, otherwise 60-min grid
            step_ms = 30 * 60_000 if (end_ms - start_ms) <= 6 * 3_600_000 else 60 * 60_000
            grid_start = (first_ts // step_ms) * step_ms + step_ms
            grid_end = ((last_ts + step_ms - 1) // step_ms) * step_ms
            t = grid_start
            while t <= grid_end:
                clipped = []
                for a, b, cat, label, la, host in items:
                    if a >= t:
                        break
                    clipped.append((a, min(b, t), cat, label, la, host))
                if clipped:
                    st = _score_items(clipped)
                    slot_dt = datetime.datetime.fromtimestamp((t - step_ms) / 1000.0)
                    intraday.append({
                        'date': dkey,
                        'epoch_ms': t - step_ms,
                        'end_ms': t,
                        'hour': slot_dt.hour,
                        'label': slot_dt.strftime('%H:%M'),
                        'active_ms': st['active_ms'],
                        'flow': st['flow'],
                        'external': st['external'],
                        'research': st['research'],
                        'archetype': st['archetype'],
                        'deep15_share': st['deep15_share'],
                        'derails_n': st['derails_n'],
                        'yt_tet_breaks': st['yt_tet_breaks'],
                        'ship_ops_m': st['ship_ops_m'],
                        'outbound_comms_m': st['outbound_comms_m'],
                        'write_synth_m': st['write_synth_m'],
                        'read_m': st['read_m'],
                        'ai_explore_m': st['ai_explore_m'],
                    })
                t += step_ms

    n = len(daily)
    if n:
        arch_counts = defaultdict(int)
        for d in daily:
            arch_counts[d['archetype']] += 1
        dom_arch = max(arch_counts.items(), key=lambda kv: kv[1])[0]
        summary = {
            'days_count': n,
            'avg_flow': round(sum(d['flow'] for d in daily) / n, 1),
            'avg_external': round(sum(d['external'] for d in daily) / n, 1),
            'avg_research': round(sum(d['research'] for d in daily) / n, 1),
            'clean_flow_days': sum(1 for d in daily if d['flow'] >= 60.0),
            'dominant_archetype': dom_arch,
        }
    else:
        summary = {
            'days_count': 0,
            'avg_flow': 0.0,
            'avg_external': 0.0,
            'avg_research': 0.0,
            'clean_flow_days': 0,
            'dominant_archetype': 'No data',
        }
    return {'summary': summary, 'daily': daily, 'intraday': intraday}
