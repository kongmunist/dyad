#!/usr/bin/env python3
"""Read synced iOS/remote Biome Screen Time intervals from phone/screentime.sqlite.

Stdlib-only module shared by the local timeline viewer (`viewer/server.py`) and
analysis/export CLI (`tools/logs.py`). Reconstructs exact paired foreground
intervals from Biome `App.InFocus` transitions in the same canonical segment
format used by Mac ActivityTracker observations, making multi-device timeline
rendering and Mac+iPhone correlation straightforward.
"""
import contextlib
import json
from pathlib import Path
import re
import sqlite3

LOOKBACK_MS = 24 * 3_600_000
LOOKAHEAD_MS = 6 * 3_600_000
MAX_INTERVAL_MS = 24 * 3_600_000

IOS_BUNDLE_HINTS = {
    'com.apple.mobilesafari',
    'com.apple.mobilemail',
    'com.apple.mobilephone',
    'com.apple.mobileslideshow',
    'com.apple.sleeplockscreen',
    'com.apple.incallservice',
    'com.apple.camera',
    'com.apple.passbook',
    'com.apple.preferences',
    'com.apple.mobiletimer',
    'com.apple.mobilecal',
    'com.apple.mobilenotes',
    'com.apple.control-center',
    'com.apple.screenshotservicesservice',
    'com.apple.springboard.home-screen-open-folder',
}

MACOS_BUNDLE_HINTS = {
    'com.apple.finder',
    'com.apple.loginwindow',
    'com.apple.activitymonitor',
    'com.apple.systempreferences',
    'com.mitchellh.ghostty',
    'com.googlecode.iterm2',
    'com.apple.terminal',
    'com.apple.usernotificationcenter',
}

SYSTEM_UI_BUNDLES = {
    'com.apple.sleeplockscreen',
    'com.apple.control-center',
    'com.apple.screenshotservicesservice',
    'com.apple.springboard.home-screen-open-folder',
    'com.apple.springboard.spotlight',
    'com.apple.loginwindow',
    'com.apple.usernotificationcenter',
    'com.apple.followupui',
    'com.apple.simsetupuiservice',
}

BUNDLE_DISPLAY_NAMES = {
    # Apple iOS / macOS built-ins
    'com.apple.mobilesms': 'Messages',
    'com.apple.mobilemail': 'Mail',
    'com.apple.mail': 'Mail',
    'com.apple.mobilesafari': 'Safari',
    'com.apple.safari': 'Safari',
    'com.apple.mobileslideshow': 'Photos',
    'com.apple.photos': 'Photos',
    'com.apple.camera': 'Camera',
    'com.apple.incallservice': 'Phone Call',
    'com.apple.mobilephone': 'Phone',
    'com.apple.sleeplockscreen': 'Lock Screen',
    'com.apple.preferences': 'Settings',
    'com.apple.systempreferences': 'System Settings',
    'com.apple.mobilecal': 'Calendar',
    'com.apple.ical': 'Calendar',
    'com.apple.mobilenotes': 'Notes',
    'com.apple.notes': 'Notes',
    'com.apple.mobiletimer': 'Clock',
    'com.apple.passbook': 'Wallet',
    'com.apple.findmy': 'Find My',
    'com.apple.health': 'Health',
    'com.apple.appstore': 'App Store',
    'com.apple.maps': 'Apple Maps',
    'com.apple.control-center': 'Control Center',
    'com.apple.screenshotservicesservice': 'Screenshot',
    'com.apple.springboard.home-screen-open-folder': 'Home Screen',
    'com.apple.springboard.spotlight': 'Spotlight',
    'com.apple.weather': 'Weather',
    'com.apple.music': 'Apple Music',
    'com.apple.podcasts': 'Podcasts',
    'com.apple.reminders': 'Reminders',
    'com.apple.books': 'Books',
    'com.apple.facetime': 'FaceTime',
    'com.apple.voicememos': 'Voice Memos',
    'com.apple.calculator': 'Calculator',
    'com.apple.shortcuts': 'Shortcuts',
    'com.apple.documentsapp': 'Files',
    'com.apple.finder': 'Finder',
    'com.apple.loginwindow': 'Login Window',
    'com.apple.activitymonitor': 'Activity Monitor',
    'com.apple.terminal': 'Terminal',
    'com.apple.usernotificationcenter': 'Notifications',
    'com.apple.simsetupuiservice': 'SIM Setup',
    # Common third-party iOS / macOS apps
    'com.atebits.tweetie2': 'X',
    'com.tencent.xin': 'WeChat',
    'com.tencent.xinwechat': 'WeChat',
    'com.automattic.beeper': 'Beeper',
    'com.automattic.beeper.desktop': 'Beeper',
    'com.burbn.instagram': 'Instagram',
    'com.openai.chat': 'ChatGPT',
    'com.anthropic.claude': 'Claude',
    'com.anthropic.claudefordesktop': 'Claude',
    'com.zimride.instant': 'Lyft',
    'com.ubercab.uberclient': 'Uber',
    'com.waymo.client': 'Waymo',
    'com.google.ios.youtube': 'YouTube',
    'com.google.maps': 'Google Maps',
    'com.google.gvdialer': 'Google Voice',
    'com.google.chrome': 'Google Chrome',
    'com.google.chrome.ios': 'Chrome',
    'com.google.gmail': 'Gmail',
    'com.google.authenticator': 'Authenticator',
    'com.spotify.client': 'Spotify',
    'com.duckduckgo.mobile.ios': 'DuckDuckGo',
    'com.superhuman.superhuman': 'Superhuman',
    'com.superhuman.mail': 'Superhuman',
    'com.alipay.iphoneclient': 'Alipay',
    'com.taobao.taobao4iphone': 'Taobao',
    'com.meituan.imeituan': 'Meituan',
    'com.ctrip.ebooking': 'Trip.com',
    'com.zhiliaoapp.musically': 'TikTok',
    'net.whatsapp.whatsapp': 'WhatsApp',
    'org.whispersystems.signal': 'Signal',
    'org.whispersystems.signal-desktop': 'Signal',
    'ph.telegra.telegraph': 'Telegram',
    'com.hammerandchisel.discord': 'Discord',
    'com.tinyspeck.chatlyio': 'Slack',
    'com.robinhood.release.robinhood': 'Robinhood',
    'com.mercury.iosapp': 'Mercury',
    'com.pnc.pncmobile': 'PNC Mobile',
    'com.pleco.chinesesystem': 'Pleco',
    'com.ihoment.goveesensor': 'Govee',
    'com.cleargrass.app.iot': 'Qingping+',
    'net.mullvad.mullvadvpn': 'Mullvad VPN',
    'com.therabot1.app': 'Therabot',
    'com.mio.next': 'Mio',
    'io.lonepalm.retro': 'Retro',
    'com.mitchellh.ghostty': 'Ghostty',
    'com.googlecode.iterm2': 'iTerm2',
    'md.obsidian': 'Obsidian',
    'com.granola.app': 'Granola',
    'com.sublimetext.4': 'Sublime Text',
    'com.getdropbox.dropbox': 'Dropbox',
    'com.operasoftware.operagx': 'Opera GX',
    'io.tailscale.ipn.macsys': 'Tailscale',
}

_VERSION_RE = re.compile(r'^\d+(?:\.\d+)+$')
_GENERIC_SEGMENTS = {'app', 'ios', 'iosapp', 'mobile', 'client', 'iphone', 'iphoneclient', 'release', 'desktop', 'next'}


def is_version_string(value):
    return bool(value and _VERSION_RE.match(value.strip()))


def is_system_ui_bundle(bundle_id):
    return bool(bundle_id and bundle_id.strip().lower() in SYSTEM_UI_BUNDLES)


def friendly_app_name(bundle_id):
    """Human-readable app name while keeping raw bundle_id in segment context."""
    raw = (bundle_id or '').strip()
    if not raw:
        return 'Unknown App'
    lower = raw.lower()
    try:
        try:
            from personal_config import load_personal_config
        except ImportError:
            from viewer.personal_config import load_personal_config
        custom_names = (load_personal_config().get('focus') or {}).get('phoneAppNames') or {}
        if isinstance(custom_names, dict):
            for k, v in custom_names.items():
                if str(k).strip().lower() == lower and str(v).strip():
                    return str(v).strip()
    except Exception:
        pass
    if lower in BUNDLE_DISPLAY_NAMES:
        return BUNDLE_DISPLAY_NAMES[lower]
    if is_version_string(raw):
        return f'Unknown App ({raw})'
    parts = [p for p in raw.split('.') if p]
    if len(parts) >= 2:
        # Walk backwards to find the most descriptive non-generic component.
        for part in reversed(parts[1:]):
            if part.lower() not in _GENERIC_SEGMENTS:
                name = re.sub(r'[-_]+', ' ', part).strip()
                if name:
                    return name[0].upper() + name[1:] if name.islower() else name
        fallback = parts[-1]
        return fallback[0].upper() + fallback[1:] if fallback.islower() else fallback
    return raw


def _format_launch_reason(reason):
    if not reason:
        return None
    short = reason.split('.')[-1] if '.' in reason else reason
    mapping = {
        'homescreen': 'Home Screen',
        'spotlight': 'Spotlight',
        'SBFullScreenSwitcherSceneLiveContentOverlay': 'App Switcher',
        'BLSBacklight': 'Screen Wake',
        'CSPasscodeViewController': 'Unlock',
        '_SBDashBoardHostedAppEntityViewController': 'Lock Screen',
        'SBRemoteTransientOverlayViewController': 'System Overlay',
    }
    return mapping.get(short, mapping.get(reason, short))


def discover_screentime_dbs(directory):
    """Find every phone/screentime.sqlite file under a data folder."""
    directory = Path(directory)
    candidates = [directory / 'phone' / 'screentime.sqlite']
    devices_dir = directory / 'devices'
    if devices_dir.is_dir():
        for folder in sorted(devices_dir.iterdir()):
            if folder.is_dir():
                candidates.append(folder / 'phone' / 'screentime.sqlite')
    found, seen = [], set()
    for path in candidates:
        if path.is_file():
            resolved = str(path.resolve())
            if resolved not in seen:
                seen.add(resolved)
                found.append(path)
    return found


def _connect_ro(path):
    db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=2.0)
    db.execute('PRAGMA busy_timeout=2000')
    return db


def _has_v3_tables(db):
    tables = {row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    return {'biome_events_v3', 'biome_streams', 'biome_entities', 'biome_devices'} <= tables


def _has_biome_view(db):
    return bool(db.execute("SELECT 1 FROM sqlite_master WHERE name='biome_events'").fetchone())


def _infer_device_kind(bundle_ids, model_hint=None):
    if model_hint:
        m = model_hint.lower()
        if 'iphone' in m:
            return 'ios', 'iPhone'
        if 'ipad' in m:
            return 'ios', 'iPad'
        if 'mac' in m:
            return 'macos', 'Mac'
    ios_hits = sum(1 for b in bundle_ids if b.lower() in IOS_BUNDLE_HINTS or b.lower().startswith('com.apple.springboard.'))
    mac_hits = sum(1 for b in bundle_ids if b.lower() in MACOS_BUNDLE_HINTS)
    if ios_hits > mac_hits:
        return 'ios', 'iPhone'
    if mac_hits > 0:
        return 'macos', 'Mac'
    return 'remote', 'Remote'


def discover_biome_devices(directory):
    """Return descriptors for every synced remote device in phone/screentime.sqlite."""
    by_id = {}
    for db_path in discover_screentime_dbs(directory):
        try:
            with contextlib.closing(_connect_ro(db_path)) as db:
                meta = {}
                if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='meta'").fetchone():
                    meta = dict(db.execute("SELECT key, value FROM meta WHERE key IN ('biome_last_success_ms','last_success_ms')"))
                last_sync_ms = None
                for k in ('biome_last_success_ms', 'last_success_ms'):
                    if meta.get(k) and str(meta[k]).isdigit():
                        val = int(meta[k])
                        last_sync_ms = max(last_sync_ms, val) if last_sync_ms is not None else val

                # Optional model hints from app_usage if ever populated.
                model_hints = {}
                if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='app_usage'").fetchone():
                    for dev_id, model in db.execute(
                        "SELECT DISTINCT device_id, device_model FROM app_usage WHERE is_remote=1 AND device_id IS NOT NULL AND device_model IS NOT NULL"
                    ):
                        model_hints[dev_id] = model

                if _has_v3_tables(db):
                    rows = db.execute(
                        """SELECT d.device_id, COUNT(*), MIN(e.ts_ms), MAX(e.ts_ms)
                           FROM biome_events_v3 e
                           JOIN biome_streams s ON s.id = e.stream_id
                           JOIN biome_devices d ON d.id = e.device_fk
                           WHERE s.name = 'App.InFocus' AND e.is_remote = 1
                           GROUP BY d.device_id"""
                    ).fetchall()
                    for dev_id, count, first_ms, last_ms in rows:
                        if not dev_id:
                            continue
                        bundles = {
                            r[0]
                            for r in db.execute(
                                """SELECT DISTINCT en.value
                                   FROM biome_events_v3 e
                                   JOIN biome_streams s ON s.id = e.stream_id
                                   JOIN biome_devices d ON d.id = e.device_fk
                                   JOIN biome_entities en ON en.id = e.entity_id
                                   WHERE s.name = 'App.InFocus' AND e.is_remote = 1 AND d.device_id = ?""",
                                (dev_id,),
                            )
                        }
                        entry = by_id.setdefault(
                            dev_id,
                            dict(
                                device_uuid=dev_id,
                                event_count=0,
                                first_ms=first_ms,
                                last_ms=last_ms,
                                last_sync_ms=last_sync_ms,
                                bundles=set(),
                                model=model_hints.get(dev_id),
                                db_paths=[],
                            ),
                        )
                        entry['event_count'] += count
                        if first_ms is not None:
                            entry['first_ms'] = first_ms if entry['first_ms'] is None else min(entry['first_ms'], first_ms)
                        if last_ms is not None:
                            entry['last_ms'] = last_ms if entry['last_ms'] is None else max(entry['last_ms'], last_ms)
                        if last_sync_ms is not None:
                            entry['last_sync_ms'] = last_sync_ms if entry['last_sync_ms'] is None else max(entry['last_sync_ms'], last_sync_ms)
                        entry['bundles'].update(bundles)
                        if model_hints.get(dev_id) and not entry['model']:
                            entry['model'] = model_hints[dev_id]
                        entry['db_paths'].append(db_path)
                elif _has_biome_view(db):
                    rows = db.execute(
                        """SELECT device_id, COUNT(*), MIN(ts_ms), MAX(ts_ms)
                           FROM biome_events
                           WHERE stream = 'App.InFocus' AND is_remote = 1 AND device_id IS NOT NULL
                           GROUP BY device_id"""
                    ).fetchall()
                    for dev_id, count, first_ms, last_ms in rows:
                        bundles = {
                            r[0]
                            for r in db.execute(
                                "SELECT DISTINCT bundle_or_domain FROM biome_events WHERE stream='App.InFocus' AND is_remote=1 AND device_id=?",
                                (dev_id,),
                            )
                        }
                        entry = by_id.setdefault(
                            dev_id,
                            dict(
                                device_uuid=dev_id,
                                event_count=0,
                                first_ms=first_ms,
                                last_ms=last_ms,
                                last_sync_ms=last_sync_ms,
                                bundles=set(),
                                model=model_hints.get(dev_id),
                                db_paths=[],
                            ),
                        )
                        entry['event_count'] += count
                        if first_ms is not None:
                            entry['first_ms'] = first_ms if entry['first_ms'] is None else min(entry['first_ms'], first_ms)
                        if last_ms is not None:
                            entry['last_ms'] = last_ms if entry['last_ms'] is None else max(entry['last_ms'], last_ms)
                        entry['bundles'].update(bundles)
                        entry['db_paths'].append(db_path)
        except sqlite3.Error:
            continue

    # Infer kind + clean display name, disambiguating duplicates and remote Macs.
    raw_items = []
    kind_counts = {}
    for dev_id, entry in by_id.items():
        kind, base_name = _infer_device_kind(entry['bundles'], entry['model'])
        kind_counts[base_name] = kind_counts.get(base_name, 0) + 1
        raw_items.append((dev_id, entry, kind, base_name))

    devices = []
    for dev_id, entry, kind, base_name in raw_items:
        short_id = dev_id.split('-')[0][:8]
        # Remote Macs don't include their hostname in Biome, so include short ID for clarity.
        if kind == 'macos' or kind_counts.get(base_name, 0) > 1:
            name = f'{base_name} ({short_id})'
        else:
            name = base_name
        devices.append(
            dict(
                device_uuid=dev_id,
                device_name=name,
                device_model=entry['model'],
                kind=kind,
                source='biome',
                event_count=entry['event_count'],
                first_ms=entry['first_ms'],
                last_ms=entry['last_ms'],
                last_sync_ms=entry['last_sync_ms'],
            )
        )
    # Sort iOS devices first, then by event count descending, then name/uuid.
    devices.sort(key=lambda d: (0 if d['kind'] == 'ios' else 1, -d['event_count'], d['device_name'], d['device_uuid']))
    return devices


def _device_id_matches(device_info, wanted_tokens):
    if not wanted_tokens:
        return True
    uuid_cf = (device_info.get('device_uuid') or '').casefold()
    name_cf = (device_info.get('device_name') or '').casefold()
    kind_cf = (device_info.get('kind') or '').casefold()
    for raw in wanted_tokens:
        w = raw.casefold()
        if w in ('all', '*'):
            return True
        if w in (uuid_cf, name_cf, kind_cf):
            return True
        if len(w) >= 8 and uuid_cf.startswith(w):
            return True
    return False


def reconstruct_biome_intervals(events, start, end, device_info, include_system_ui=True, max_duration_ms=MAX_INTERVAL_MS):
    """Pair Biome App.InFocus `is_starting=1 -> 0` transitions into canonical segments."""
    open_starts = {}
    segments = []
    dev_id = device_info['device_uuid']
    dev_name = device_info['device_name']
    dev_kind = device_info['kind']

    for ts_ms, bundle_id, is_starting, extra_json in events:
        if not bundle_id or is_starting is None:
            continue
        if is_starting == 1:
            open_starts[bundle_id] = (ts_ms, extra_json)
        elif is_starting == 0:
            started = open_starts.pop(bundle_id, None)
            if started is None:
                continue
            s_ms, s_extra = started
            if ts_ms <= s_ms or (ts_ms - s_ms) > max_duration_ms:
                continue
            clipped_s = max(start, s_ms)
            clipped_e = min(end, ts_ms)
            if clipped_e <= clipped_s:
                continue
            sys_ui = is_system_ui_bundle(bundle_id)
            if not include_system_ui and sys_ui:
                continue
            meta = {}
            for raw_json in (s_extra, extra_json):
                if not raw_json:
                    continue
                try:
                    parsed = json.loads(raw_json)
                    if isinstance(parsed, dict):
                        for k, v in parsed.items():
                            if k not in meta and v is not None:
                                meta[k] = v
                except (ValueError, TypeError):
                    pass
            app_name = friendly_app_name(bundle_id)
            launch_reason = _format_launch_reason(meta.get('launch_reason'))
            title_parts = [dev_name]
            if launch_reason:
                title_parts.append(launch_reason)
            if is_version_string(bundle_id):
                title_parts.append('unmapped bundle')
            context = dict(
                app=app_name,
                bundleID=bundle_id,
                title=' · '.join(title_parts),
                state='active',
                accessibility='biome_sync',
                device=dev_name,
                deviceID=dev_id,
                deviceKind=dev_kind,
                systemUI=sys_ui,
            )
            if launch_reason:
                context['launchReason'] = launch_reason
            if meta.get('launch_reason'):
                context['rawLaunchReason'] = meta['launch_reason']
            if meta.get('short_version'):
                context['shortVersion'] = str(meta['short_version'])
            segments.append(
                dict(
                    start=clipped_s,
                    end=clipped_e,
                    context=context,
                    session=f'biome:{dev_id}',
                    provisional=False,
                    inferred_from_input=False,
                    observations=1,
                    device_id=dev_id,
                    device_name=dev_name,
                    device_kind=dev_kind,
                    source='biome',
                )
            )
    segments.sort(key=lambda item: (item['start'], item['end'], item['device_id']))
    return segments


def read_biome_segments(directory, start, end, device_ids=None, include_system_ui=True, biome_devices=None):
    """Read paired App.InFocus segments for selected remote Biome devices in [start, end]."""
    devices = discover_biome_devices(directory) if biome_devices is None else biome_devices
    if not devices:
        return [], []
    wanted = None
    if device_ids is not None:
        wanted = [device_ids] if isinstance(device_ids, str) else list(device_ids)
        devices = [d for d in devices if _device_id_matches(d, wanted)]
    if not devices:
        return [], []

    by_id = {d['device_uuid']: d for d in devices}
    target_ids = list(by_id.keys())
    query_start = max(0, start - LOOKBACK_MS)
    query_end = end + LOOKAHEAD_MS
    events_by_device = {dev_id: [] for dev_id in target_ids}
    seen_uids = set()
    errors = []

    placeholders = ','.join('?' for _ in target_ids)
    for db_path in discover_screentime_dbs(directory):
        try:
            with contextlib.closing(_connect_ro(db_path)) as db:
                if _has_v3_tables(db):
                    rows = db.execute(
                        f"""SELECT d.device_id, e.uid_hash, e.ts_ms, en.value, e.is_starting, x.extra_json
                            FROM biome_events_v3 e
                            JOIN biome_streams s ON s.id = e.stream_id
                            JOIN biome_devices d ON d.id = e.device_fk
                            JOIN biome_entities en ON en.id = e.entity_id
                            LEFT JOIN biome_extras x ON x.id = e.extra_fk
                            WHERE s.name = 'App.InFocus'
                              AND e.is_remote = 1
                              AND d.device_id IN ({placeholders})
                              AND e.ts_ms BETWEEN ? AND ?
                            ORDER BY e.ts_ms ASC, e.id ASC""",
                        (*target_ids, query_start, query_end),
                    )
                    for dev_id, uid, ts_ms, bundle_id, is_starting, extra_json in rows:
                        key = (dev_id, uid)
                        if key in seen_uids:
                            continue
                        seen_uids.add(key)
                        events_by_device[dev_id].append((ts_ms, bundle_id, is_starting, extra_json))
                elif _has_biome_view(db):
                    rows = db.execute(
                        f"""SELECT device_id, event_uid, ts_ms, bundle_or_domain, is_starting, extra_json
                            FROM biome_events
                            WHERE stream = 'App.InFocus'
                              AND is_remote = 1
                              AND device_id IN ({placeholders})
                              AND ts_ms BETWEEN ? AND ?
                            ORDER BY ts_ms ASC, event_uid ASC""",
                        (*target_ids, query_start, query_end),
                    )
                    for dev_id, uid, ts_ms, bundle_id, is_starting, extra_json in rows:
                        key = (dev_id, uid)
                        if key in seen_uids:
                            continue
                        seen_uids.add(key)
                        events_by_device[dev_id].append((ts_ms, bundle_id, is_starting, extra_json))
        except sqlite3.Error as error:
            errors.append(f'{db_path.name}: {error}')

    segments = []
    for dev_id in target_ids:
        ev = events_by_device[dev_id]
        ev.sort(key=lambda item: (item[0], 0 if item[2] == 0 else 1))
        segments.extend(
            reconstruct_biome_intervals(
                ev, start, end, by_id[dev_id], include_system_ui=include_system_ui
            )
        )
    segments.sort(key=lambda item: (item['start'], item['end'], item['device_id']))
    return segments, errors


def _merge_spans(spans):
    if not spans:
        return []
    ordered = sorted(spans)
    merged = [[ordered[0][0], ordered[0][1]]]
    for s, e in ordered[1:]:
        if s <= merged[-1][1]:
            if e > merged[-1][1]:
                merged[-1][1] = e
        else:
            merged.append([s, e])
    return merged


def _span_total(spans):
    return sum(e - s for s, e in spans)


def _overlap_total(a_spans, b_spans):
    i = j = total = 0
    while i < len(a_spans) and j < len(b_spans):
        lo = max(a_spans[i][0], b_spans[j][0])
        hi = min(a_spans[i][1], b_spans[j][1])
        if hi > lo:
            total += hi - lo
        if a_spans[i][1] < b_spans[j][1]:
            i += 1
        else:
            j += 1
    return total


def read_biome_stream_events(directory, stream, start, end, device_ids=None, include_local=False, biome_devices=None):
    """Read raw normalized Biome events (e.g. Media.NowPlaying, Device.Wireless.Bluetooth) in UTC epoch ms."""
    devices = discover_biome_devices(directory) if biome_devices is None else biome_devices
    by_id = {d['device_uuid']: d for d in devices}
    wanted = None
    if device_ids is not None:
        wanted = [device_ids] if isinstance(device_ids, str) else list(device_ids)
        target_ids = {d['device_uuid'] for d in devices if _device_id_matches(d, wanted)}
    else:
        target_ids = None

    events = []
    seen = set()
    for db_path in discover_screentime_dbs(directory):
        try:
            with contextlib.closing(_connect_ro(db_path)) as db:
                if _has_v3_tables(db):
                    rows = db.execute(
                        """SELECT e.uid_hash, e.ts_ms, en.value, e.is_starting, e.is_remote, d.device_id, x.extra_json
                           FROM biome_events_v3 e
                           JOIN biome_streams s ON s.id = e.stream_id
                           JOIN biome_entities en ON en.id = e.entity_id
                           LEFT JOIN biome_devices d ON d.id = e.device_fk
                           LEFT JOIN biome_extras x ON x.id = e.extra_fk
                           WHERE s.name = ? AND e.ts_ms BETWEEN ? AND ?
                           ORDER BY e.ts_ms ASC, e.id ASC""",
                        (stream, start, end),
                    )
                elif _has_biome_view(db):
                    rows = db.execute(
                        """SELECT event_uid, ts_ms, bundle_or_domain, is_starting, is_remote, device_id, extra_json
                           FROM biome_events
                           WHERE stream = ? AND ts_ms BETWEEN ? AND ?
                           ORDER BY ts_ms ASC, event_uid ASC""",
                        (stream, start, end),
                    )
                else:
                    continue
                for uid, ts_ms, entity, is_starting, is_remote, dev_id, extra_json in rows:
                    if not is_remote and not include_local:
                        continue
                    if is_remote and target_ids is not None and dev_id not in target_ids:
                        continue
                    key = (dev_id or '', uid)
                    if key in seen:
                        continue
                    seen.add(key)
                    extra = {}
                    if extra_json:
                        try:
                            parsed = json.loads(extra_json)
                            if isinstance(parsed, dict):
                                extra = parsed
                        except (ValueError, TypeError):
                            pass
                    dev_info = by_id.get(dev_id) if dev_id else None
                    events.append(
                        dict(
                            ts_ms=ts_ms,
                            stream=stream,
                            entity=entity,
                            app=friendly_app_name(entity) if stream == 'Media.NowPlaying' else entity,
                            is_starting=is_starting,
                            is_remote=bool(is_remote),
                            device_id=dev_id,
                            device_name=dev_info['device_name'] if dev_info else ('This Mac' if not is_remote else dev_id),
                            device_kind=dev_info['kind'] if dev_info else ('macos' if not is_remote else 'remote'),
                            extra=extra,
                        )
                    )
        except sqlite3.Error:
            continue
    events.sort(key=lambda item: (item['ts_ms'], item['device_id'] or '', item['entity']))
    return events


def summarize_cross_device(mac_segments, remote_segments):
    """Compute exact union and concurrent-overlap totals across Mac and remote/iOS intervals."""
    mac_spans = _merge_spans([(s['start'], s['end']) for s in mac_segments if s['end'] > s['start']])
    remote_spans = _merge_spans([(s['start'], s['end']) for s in remote_segments if s['end'] > s['start']])
    mac_ms = _span_total(mac_spans)
    remote_ms = _span_total(remote_spans)
    overlap_ms = _overlap_total(mac_spans, remote_spans)
    union_ms = mac_ms + remote_ms - overlap_ms
    return dict(
        mac_ms=mac_ms,
        remote_ms=remote_ms,
        concurrent_overlap_ms=overlap_ms,
        remote_only_ms=remote_ms - overlap_ms,
        mac_only_ms=mac_ms - overlap_ms,
        union_active_ms=union_ms,
    )
