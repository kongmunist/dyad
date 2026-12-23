#!/usr/bin/env python3
"""Dyad: loopback-only, authenticated, read-only timeline."""
import argparse
from bisect import bisect_right
from collections import Counter, deque
import datetime as dt
from functools import lru_cache
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import secrets
import signal
import sqlite3
import sys
sys.path.insert(0,str(Path(__file__).resolve().parent))
from archive_storage import install_read_views, first_epoch
from focus_analysis import compute_focus_analysis, compute_focus_buckets
from phone_activity import (
    discover_biome_devices,
    read_biome_segments,
    summarize_cross_device,
    _device_id_matches as biome_device_matches,
)
from typing_activity import is_game_context, typing_context_lookup, TypingRhythm
import subprocess
import threading
import time
from urllib.parse import parse_qs, unquote, urlparse

ASSETS = Path(__file__).parent
try:
    from personal_config import resolve_data_dir as _resolve_data_dir
except ImportError:
    from viewer.personal_config import resolve_data_dir as _resolve_data_dir
DEFAULT = _resolve_data_dir()


def segments_from_events(events, start, end, now, input_times=()):
    """Only confirmed intervals, plus a bounded, explicitly provisional live tail."""
    # A captured key/mouse event is stronger evidence than an erroneous idle
    # context. Join input bursts using the recorder's ten-minute idle grace.
    input_coverage = []
    for timestamp in sorted(input_times):
        if input_coverage and timestamp <= input_coverage[-1][1]:
            input_coverage[-1][1] = max(input_coverage[-1][1], timestamp + 600_000)
        else:
            input_coverage.append([timestamp, timestamp + 600_000])
    input_ends = [right for _, right in input_coverage]
    by_session = {}
    for row in events:
        by_session.setdefault(row['session'], []).append(row)
    segments = []
    for session, rows in by_session.items():
        current, last = None, None
        def append(a, b, context, provisional=False, inferred=False):
            a, b = max(start, a), min(end, b)
            if b <= a or context is None:
                return
            if context.get('state') == 'idle':
                if not input_coverage:
                    return
                idx = bisect_right(input_ends, a)
                while idx < len(input_coverage):
                    left, right = input_coverage[idx]
                    if left >= b:
                        break
                    active = dict(context, state='active')
                    append(max(a, left), min(b, right), active, provisional, True)
                    idx += 1
                return
            if context.get('state') != 'active':
                return
            item = dict(start=a, end=b, context=context, session=session,
                        provisional=provisional, inferred_from_input=inferred)
            if (segments and segments[-1]['session'] == session and segments[-1]['end'] == a
                    and segments[-1]['context'] == context and segments[-1]['provisional'] == provisional
                    and segments[-1]['inferred_from_input'] == inferred):
                segments[-1]['end'] = b
            else:
                segments.append(item)
        for row in sorted(rows, key=lambda row: row['seq']):
            timestamp = row['epoch_ms']
            if last is not None and 0 <= timestamp - last <= 90_000:
                append(last, timestamp, current)
            if row['kind'] == 1:
                current = row.get('context')
            elif row['kind'] == 4:
                detail = row.get('detail') or ''
                if detail in {'start', 'stop', 'pause', 'sleep', 'locked', 'session_inactive', 'display_sleep'} or detail.startswith('ingress_dropped:'):
                    current = None
            last = timestamp
        if current and last is not None and 0 <= now - last <= 75_000:
            append(last, min(now, end), current, True)
    return sorted(segments, key=lambda item: (item['start'], item['end']))


def device_of(path):
    """A file's recording device: its schema-3 `meta` table, else a `device.json` sidecar
    in its folder (imported data), else unknown."""
    device = dict(device_uuid=None, device_name=None)
    try:
        db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
        try:
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='meta'").fetchone():
                values = dict(db.execute("SELECT key,value FROM meta WHERE key IN ('device_uuid','device_name')"))
                device.update({k: v for k, v in values.items() if v})
        finally:
            db.close()
    except sqlite3.Error:
        pass
    if device['device_uuid'] is None:
        try:
            sidecar = json.loads((path.parent / 'device.json').read_text())
            device.update({k: sidecar.get(k) for k in ('device_uuid', 'device_name') if sidecar.get(k)})
        except (OSError, ValueError, AttributeError):
            pass
    return device


_device_cache, _first_native_cache = {}, {}


def discover_sources(directory):
    """Monthly files of every device: devices/<name>-<uuid8>/, legacy-import/, and the
    pre-device flat layout directly in the data folder."""
    folders = [(directory, 'native')]
    devices = directory / 'devices'
    if devices.is_dir():
        folders += [(folder, 'native') for folder in sorted(devices.iterdir()) if folder.is_dir()]
    folders.append((directory / 'legacy-import', 'legacy'))
    sources = []
    for folder, source in folders:
        for path in sorted(folder.glob('????-??.sqlite')):
            key = (str(path), (path.parent / 'device.json').exists())
            device = _device_cache.get(key) or device_of(path)
            if device['device_uuid']:
                _device_cache[key] = device  # only known identities are cached
            sources.append(dict(path=path, month=path.stem, source=source, **device))
    return sources


def device_matches(source, device):
    if not device:
        return True
    if isinstance(device, (list, tuple, set)):
        tokens = [str(item).strip() for item in device if str(item).strip()]
        if not tokens:
            return True
        if any(t.casefold() in ('all', '*') for t in tokens):
            return True
        return any(device_matches(source, t) for t in tokens)
    wanted = str(device).strip().casefold()
    if not wanted or wanted in ('all', '*'):
        return True
    if wanted == 'local' and not source.get('device_uuid'):
        return True
    return any(value and (value.casefold() == wanted or (len(wanted) >= 8 and value.casefold().startswith(wanted)))
               for value in (source['device_uuid'], source['device_name']))


def list_devices(directory, sources=None):
    devices = {}
    for source in (discover_sources(directory) if sources is None else sources):
        if source['device_uuid']:
            devices.setdefault(source['device_uuid'], dict(device_uuid=source['device_uuid'], device_name=source['device_name']))
    return sorted(devices.values(), key=lambda item: (item['device_name'] or '', item['device_uuid']))


def list_available_devices(directory, sources=None, biome_devices=None):
    """Unified list of Mac recorder devices + synced remote Biome devices (iPhone/iPad/Mac)."""
    sources = discover_sources(directory) if sources is None else sources
    mac_devices = list_devices(directory, sources=sources)
    result = [
        dict(
            device_uuid=item['device_uuid'],
            device_name=item['device_name'] or item['device_uuid'][:8],
            kind='macos',
            source='native',
            default_selected=True,
        )
        for item in mac_devices
    ]
    if not result and sources:
        result.append(
            dict(
                device_uuid='local',
                device_name='This Mac',
                kind='macos',
                source='native',
                default_selected=True,
            )
        )
    known_mac_uuids = {item['device_uuid'].casefold() for item in result if item.get('device_uuid')}
    remote = discover_biome_devices(directory) if biome_devices is None else biome_devices
    for item in remote:
        if item['device_uuid'].casefold() in known_mac_uuids:
            continue
        result.append(dict(item, default_selected=False))
    return result


def first_native_epoch(sources, device_uuid):
    """Earliest recorder event of a device (any device when unknown)."""
    natives = [s for s in sources if s['source'] == 'native' and (device_uuid is None or s['device_uuid'] == device_uuid)]
    if not natives:
        return None
    earliest = min(natives, key=lambda s: s['month'])['path']
    if str(earliest) not in _first_native_cache:
        try:
            db = sqlite3.connect(earliest.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
            try:
                _first_native_cache[str(earliest)] = first_epoch(db)
            finally:
                db.close()
        except sqlite3.Error:
            return None
    return _first_native_cache[str(earliest)]


def database_files(directory, start, end, device=None, sources=None):
    """(path, file_end) pairs. Imported legacy rows are only used before the device's first
    native recorder event, so the parallel trial period is never counted twice."""
    months = set()
    day = dt.datetime.fromtimestamp((start - 600_000) / 1000, dt.timezone.utc).date()
    final = dt.datetime.fromtimestamp(end / 1000, dt.timezone.utc).date()
    while day <= final:
        months.add(day.strftime('%Y-%m')); day += dt.timedelta(days=1)
    if sources is None:
        sources = discover_sources(directory)
    result = []
    for source in sources:
        if source['month'] not in months or not device_matches(source, device):
            continue
        file_end = end
        if source['source'] == 'legacy':
            cutoff = first_native_epoch(sources, source['device_uuid'])
            if cutoff is not None:
                file_end = min(end, cutoff)
            if file_end <= start - 600_000:
                continue
        result.append((source['path'], file_end))
    return sorted(result, key=lambda item: (item[0].stem, str(item[0])))


def prepare_game_exclusions(db, end):
    """Mark mouse events after a game context until the next foreground change."""
    columns = {row['name'] for row in db.execute('PRAGMA table_info(events)')}
    if not {'seq', 'context_id', 'session_id'} <= columns:
        return False  # Older test/legacy databases cannot attribute input to windows.
    candidates = db.execute('''SELECT id,json FROM contexts WHERE
        lower(json) LIKE '%jstris%' OR lower(json) LIKE '%openfront%' OR
        lower(json) LIKE '%bigwalk%' OR lower(json) LIKE '%big walk%' ''')
    game_contexts = set()
    for row in candidates:
        try:
            if is_game_context(json.loads(row['json'])):
                game_contexts.add(row['id'])
        except (ValueError, TypeError):
            pass
    if not game_contexts:
        return False
    active = {}
    ranges = []
    rows = db.execute('''SELECT e.session_id,e.seq,e.kind,e.detail,e.context_id
        FROM events e
        WHERE e.kind IN (1,4) AND e.epoch_ms<? ORDER BY e.session_id,e.seq''', (end,))
    for row in rows:
        session, seq = row['session_id'], row['seq']
        if row['kind'] == 1:
            if session in active:
                ranges.append((session, active.pop(session), seq))
            if row['context_id'] in game_contexts:
                active[session] = seq
        elif row['detail'] in {'stop', 'pause', 'sleep', 'locked', 'session_inactive', 'display_sleep'} or (row['detail'] or '').startswith('ingress_dropped:'):
            if session in active:
                ranges.append((session, active.pop(session), seq))
    ranges.extend((session, seq, 9223372036854775807) for session, seq in active.items())
    by_session = {}
    for session, first, last in ranges:
        starts, ends = by_session.setdefault(session, ([], []))
        starts.append(first); ends.append(last)
    def game_mouse(session, seq):
        pair = by_session.get(session)
        if not pair or seq is None:
            return 0
        starts, ends = pair
        index = bisect_right(starts, seq) - 1
        return int(index >= 0 and seq < ends[index])
    db.create_function('game_mouse', 2, game_mouse, deterministic=True)
    return bool(ranges)


GAME_MOUSE_FILTER = 'NOT game_mouse(e.session_id,e.seq)'


def coalesce_app_segments(segments):
    """Keep exact coverage while combining touching observations of one app."""
    result = []
    for segment in segments:
        if not segment['context'].get('app'):
            continue
        if (result and result[-1]['session'] == segment['session']
                and result[-1]['end'] == segment['start']
                and result[-1]['context']['app'] == segment['context']['app']
                and result[-1]['provisional'] == segment['provisional']
                and result[-1]['inferred_from_input'] == segment['inferred_from_input']):
            result[-1]['end'] = segment['end']
            result[-1]['context'] = segment['context']
            result[-1]['observations'] += 1
        else:
            result.append(dict(segment, observations=1))
    return result


def usage_breakdown(segments):
    """Aggregate only fields observed on confirmed foreground intervals."""
    websites, paths, keywords = Counter(), Counter(), Counter()
    ignored = {'about', 'after', 'dyad', 'activity', 'application', 'chrome', 'document',
               'from', 'google', 'home', 'https', 'person', 'profile', 'untitled',
               'with', 'window', 'your'}
    # Request-local bounds prevent accumulated titles/URLs across viewer refreshes.
    home = str(Path.home()) + '/'
    parse_document = lru_cache(maxsize=4096)(urlparse)
    title_words = lru_cache(maxsize=4096)(lambda title: set(re.findall(r'[A-Za-z]{4,}', title.lower())))
    for segment in segments:
        context = segment['context']
        if not context.get('app'):
            continue
        milliseconds = segment['end'] - segment['start']
        document = context.get('document') or ''
        try:
            parsed = parse_document(document)
            hostname = parsed.hostname
        except ValueError:
            parsed, hostname = None, None
        if parsed and parsed.scheme in ('http', 'https') and hostname:
            websites[hostname.lower().removeprefix('www.')] += milliseconds
        elif parsed and parsed.scheme == 'file' and parsed.path:
            path = unquote(parsed.path)
            paths['~/' + path[len(home):] if path.startswith(home) else path] += milliseconds
        title = context.get('title') or ''
        for word in title_words(title):
            if word not in ignored and word not in context['app'].lower():
                keywords[word] += milliseconds
    def rows(counter):
        return [dict(name=name, milliseconds=value) for name, value in counter.most_common(30)]
    return dict(websites=rows(websites), paths=rows(paths), keywords=rows(keywords))


def _idle_window(events, start, end, now):
    """Tight [min, max] bounds of idle intervals needing input evidence, or None."""
    if not any(row['context'] and row['context'].get('state') == 'idle' for row in events):
        return None
    by_session = {}
    for row in events:
        by_session.setdefault(row['session'], []).append(row)
    idle_min = idle_max = None
    def mark(a, b, context):
        nonlocal idle_min, idle_max
        if context is None or context.get('state') != 'idle':
            return
        a, b = max(start, a), min(end, b)
        if b <= a:
            return
        idle_min = a if idle_min is None else min(idle_min, a)
        idle_max = b if idle_max is None else max(idle_max, b)
    for rows in by_session.values():
        current, last = None, None
        for row in sorted(rows, key=lambda r: r['seq']):
            timestamp = row['epoch_ms']
            if last is not None and 0 <= timestamp - last <= 90_000:
                mark(last, timestamp, current)
            if row['kind'] == 1:
                current = row.get('context')
            elif row['kind'] == 4:
                detail = row.get('detail') or ''
                if detail in {'start', 'stop', 'pause', 'sleep', 'locked', 'session_inactive', 'display_sleep'} or detail.startswith('ingress_dropped:'):
                    current = None
            last = timestamp
        if current and last is not None and 0 <= now - last <= 75_000:
            mark(last, min(now, end), current)
    return (idle_min, idle_max) if idle_min is not None else None


def _read_idle_input_times(path, in_start, in_end):
    """Read 5-second input timestamps only across the tight idle window."""
    db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
    try:
        # Hold one consistent read transaction across the archive probe, view install, and SELECT
        # so an archive_worker commit between probe and raw query can never hide input rows.
        db.execute('PRAGMA temp_store=FILE')
        db.execute('BEGIN')
        has_input_archive = (
            db.execute("SELECT 1 FROM main.sqlite_master WHERE type='table' AND name='archive_blocks'").fetchone()
            and db.execute(
                "SELECT 1 FROM main.archive_blocks WHERE group_name IN ('mouse','keys') AND last_ms>=? AND first_ms<=? LIMIT 1",
                (in_start, in_end),
            ).fetchone()
        )
        if has_input_archive:
            install_read_views(db, in_start, in_end, kinds=(2, 10, 11, 12), windowed=True, include_mouse_events=False)
            table = 'events'
        else:
            table = 'main.events'
        return [row[0] for row in db.execute(
            f'''SELECT MIN(epoch_ms) FROM {table}
                WHERE kind IN (2,10,11) AND epoch_ms BETWEEN ? AND ?
                GROUP BY epoch_ms / 5000 ORDER BY epoch_ms''', (in_start, in_end))]
    finally:
        db.close()


def read_dashboard(directory, start, end, now=None, device=None, include_raw_segments=False, devices=None, include_system_ui=True):
    now = int(time.time() * 1000) if now is None else now
    # Context rows are shared by many events in one response. Keep decoded values
    # only for this request so repeated JSON payloads are parsed once without
    # retaining titles or URLs between viewer refreshes.
    parse_context = lru_cache(maxsize=16_384)(json.loads)
    events, metadata, url_changes, telemetry, input_times, errors = [], [], [], [], [], []
    listening = []
    sources = discover_sources(directory)
    biome_devices = discover_biome_devices(directory)
    available_devices = list_available_devices(directory, sources=sources, biome_devices=biome_devices)

    selected_tokens = None
    if devices is not None:
        raw_list = devices.split(',') if isinstance(devices, str) else list(devices)
        selected_tokens = [str(t).strip() for t in raw_list if str(t).strip()]
        if not selected_tokens:
            selected_tokens = None

    mac_filter = selected_tokens if selected_tokens is not None else device
    files = database_files(directory, start, end, mac_filter, sources=sources)
    path_to_source = {source['path']: source for source in sources}
    canonical_mac_name = {d['device_uuid']: d['device_name'] for d in available_devices if d['source'] != 'biome'}
    session_device = {}
    for path, file_end in files:
        src_info = path_to_source.get(path, {})
        dev_uuid = src_info.get('device_uuid') or 'local'
        dev_info = dict(
            device_id=dev_uuid,
            device_name=canonical_mac_name.get(dev_uuid) or src_info.get('device_name') or 'This Mac',
            device_kind='macos',
            source=src_info.get('source') or 'native',
        )
        db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
        try:
            db.execute('PRAGMA temp_store=FILE')
            db.execute('BEGIN')
            # Foreground/lifecycle events (kinds 1, 4, 5) are never archived.
            select = '''SELECT s.uuid,e.seq,e.epoch_ms,e.kind,e.pid,e.detail,c.json
                        FROM main.events e JOIN main.sessions s ON s.id=e.session_id
                        LEFT JOIN main.contexts c ON c.id=e.context_id'''
            rows = db.execute(select + ' WHERE e.kind IN (1,4,5) AND e.epoch_ms>=? AND e.epoch_ms<=? ORDER BY e.epoch_ms', (start - 120_000, file_end)).fetchall()
            previous = db.execute(select + ' WHERE e.kind=1 AND e.epoch_ms<? ORDER BY e.epoch_ms DESC LIMIT 1', (start - 120_000,)).fetchall()
            for session, seq, epoch_ms, kind, pid, detail, ctx_json in previous + rows:
                session_device.setdefault(session, dev_info)
                events.append(dict(session=session, seq=seq, epoch_ms=epoch_ms, kind=kind, pid=pid, detail=detail,
                                   context=parse_context(ctx_json) if ctx_json else None))
            # Only restore metadata/network/listening archives on the primary connection;
            # mouse/key archives are decoded below strictly if idle intervals exist in the range.
            install_read_views(db, start - 600_000, file_end, kinds=(6, 8, 15), metadata_tail=True, listening_tail=True,
                               metadata_limit=180, windowed=True, include_mouse_events=False)
            for epoch_ms, kind, detail in db.execute('SELECT epoch_ms,kind,detail FROM events WHERE kind IN (7,8,9) AND epoch_ms BETWEEN ? AND ? ORDER BY epoch_ms DESC LIMIT 300', (start, file_end)):
                telemetry.append(dict(epoch_ms=epoch_ms, kind=kind, data=json.loads(detail)))
            for epoch_ms, detail in db.execute('SELECT epoch_ms,detail FROM events WHERE kind=6 AND epoch_ms BETWEEN ? AND ? ORDER BY epoch_ms DESC LIMIT 180', (start, file_end)):
                metadata.append(dict(epoch_ms=epoch_ms, data=json.loads(detail)))
            # Event-driven listening states can be older than the bounded metadata
            # tail. Query the small dedicated kind independently, including the
            # last state before this range; its observation time stays visible.
            has_listening = db.execute("SELECT 1 FROM sqlite_master WHERE type='index' AND name='events_listening_time'").fetchone()
            for field in ('audio', 'audio_activity', 'spotify', 'spotify_error') if has_listening else ():
                for epoch_ms, detail in db.execute("""SELECT epoch_ms,detail FROM events WHERE kind=15 AND epoch_ms<=?
                                         AND json_valid(detail) AND json_extract(detail,?) IS NOT NULL
                                         ORDER BY epoch_ms DESC LIMIT 1""", (file_end, '$.' + field)):
                    listening.append(dict(epoch_ms=epoch_ms, data=json.loads(detail)))
            # URL transitions can precede the bounded recent Spotify / status samples.
            for epoch_ms, detail, session in db.execute('''SELECT e.epoch_ms,e.detail,s.uuid FROM events e JOIN sessions s ON s.id=e.session_id WHERE kind=6 AND epoch_ms<=?
                                     AND json_valid(detail) AND json_extract(detail,'$.url') IS NOT NULL
                                     ORDER BY epoch_ms DESC LIMIT 100''', (file_end,)):
                url_changes.append(dict(epoch_ms=epoch_ms, session=session, data=json.loads(detail)))
        except (sqlite3.Error, ValueError) as error:
            errors.append(f'{path.name}: {error}')
        finally:
            db.close()
    idle_bounds = _idle_window(events, start, end, now)
    if idle_bounds is not None:
        in_start = max(start - 600_000, idle_bounds[0] - 605_000)
        in_end_limit = idle_bounds[1]
        for path, file_end in files:
            in_end = min(file_end, in_end_limit)
            if in_end < in_start:
                continue
            try:
                input_times.extend(_read_idle_input_times(path, in_start, in_end))
            except (sqlite3.Error, ValueError) as error:
                errors.append(f'{path.name}: {error}')
    mac_segments = segments_from_events(events, start, end, now, input_times)
    for segment in mac_segments:
        info = session_device.get(segment['session']) or dict(device_id='local', device_name='This Mac', device_kind='macos', source='native')
        segment.update(info)

    # Read remote Biome segments only when explicitly requested via `devices` or matching `device`.
    remote_tokens = selected_tokens if selected_tokens is not None else ([device] if device else None)
    selected_biome = [d for d in biome_devices if remote_tokens and biome_device_matches(d, remote_tokens)]
    remote_segments = []
    if selected_biome:
        remote_segments, biome_errors = read_biome_segments(
            directory, start, end,
            device_ids=[d['device_uuid'] for d in selected_biome],
            include_system_ui=include_system_ui,
            biome_devices=biome_devices,
        )
        errors.extend(biome_errors)

    all_raw_segments = sorted(mac_segments + remote_segments, key=lambda item: (item['start'], item['end'], item.get('device_id') or ''))
    # Coalesce per-device so interleaved multi-device blocks still coalesce cleanly within each device.
    coalesced = coalesce_app_segments(mac_segments)
    if remote_segments:
        by_remote_device = {}
        for seg in remote_segments:
            by_remote_device.setdefault(seg['device_id'], []).append(seg)
        for dev_segs in by_remote_device.values():
            coalesced.extend(coalesce_app_segments(dev_segs))
        coalesced.sort(key=lambda item: (item['start'], item['end'], item.get('device_id') or ''))

    totals = {}
    app_devices = {}
    for segment in all_raw_segments:
        context = segment['context']
        app = context.get('app')
        if app:
            totals[app] = totals.get(app, 0) + segment['end'] - segment['start']
            dev_name = segment.get('device_name')
            if dev_name:
                app_devices.setdefault(app, set()).add(dev_name)
    listening.sort(key=lambda item: item['epoch_ms'], reverse=True)
    metadata.sort(key=lambda item: item['epoch_ms'], reverse=True)
    url_changes.sort(key=lambda item: item['epoch_ms'], reverse=True)
    latest = {}
    for item in sorted(telemetry, key=lambda item: item['epoch_ms']):
        latest[str(item['kind'])] = item
    last_seen = max((row['epoch_ms'] for row in events), default=None)
    if last_seen is None and remote_segments:
        last_seen = max((seg['end'] for seg in remote_segments), default=None)
    parity = None
    report = directory / 'comparison' / 'latest-report.json'
    if report.exists():
        try:
            parity = json.loads(report.read_text())
        except (ValueError, OSError):
            pass

    selected_device_ids = []
    for item in available_devices:
        if item['source'] == 'biome':
            if any(d['device_uuid'] == item['device_uuid'] for d in selected_biome):
                selected_device_ids.append(item['device_uuid'])
        else:
            if mac_filter is None or device_matches(item, mac_filter):
                selected_device_ids.append(item['device_uuid'])

    cross_device = summarize_cross_device(mac_segments, remote_segments) if (mac_segments or remote_segments) and selected_biome else None

    out = dict(start=start, end=end, now=now, last_seen=last_seen,
               segments=coalesced, recent_segments=all_raw_segments[-100:],
               totals=sorted((dict(app=app, milliseconds=duration, devices=sorted(app_devices.get(app, ()))) for app, duration in totals.items()), key=lambda item: -item['milliseconds']),
               **usage_breakdown(all_raw_segments),
               listening=listening, metadata=metadata[:180], url_changes=url_changes[:100], telemetry=telemetry, latest=latest, errors=errors, comparison=parity,
               devices=list_devices(directory, sources=sources), device=device,
               available_devices=available_devices, selected_devices=selected_device_ids, cross_device=cross_device)
    if include_raw_segments:
        out['raw_segments'] = mac_segments
    return out


def read_input_activity(directory, start, end, exclude_game_mouse=True, device=None):
    """Bounded summaries of the full range; no reconstructed text or unbounded event arrays."""
    span = end - start
    bucket_ms = (300_000 if span <= 93_600_000 else
                 900_000 if span <= 3 * 86_400_000 else
                 3_600_000 if span <= 7 * 86_400_000 else 10_800_000)
    bins = [dict(start=t, keys=0, clicks=0, moves=0, drags=0, scrolls=0) for t in range(start, end, bucket_ms)]
    totals = dict(keys=0, key_releases=0, repeats=0, modifiers=0, clicks=0, releases=0, moves=0, drags=0, observations=0, scrolls=0)
    keys, buttons, cells = Counter(), Counter(), {}
    recent = deque(maxlen=150)
    paths = deque(maxlen=600)
    errors = []
    first = last = None
    for path, file_end in database_files(directory, start, end, device):
        db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
        db.row_factory = sqlite3.Row
        try:
            install_read_views(db,start,file_end,kinds=(2,3,10,11,12,16),windowed=True)
            filtered = exclude_game_mouse and prepare_game_exclusions(db, end)
            mouse_filter = f' AND {GAME_MOUSE_FILTER}' if filtered else ''
            mixed_filter = f' AND (e.kind NOT IN (10,11,12) OR {GAME_MOUSE_FILTER})' if filtered else ''
            has_mouse = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mouse_events'").fetchone()
            event_columns = {r['name'] for r in db.execute('PRAGMA table_info(events)')}
            source_ns = 'e.source_ns' if 'source_ns' in event_columns else 'NULL'
            detail = 'e.detail' if 'detail' in event_columns else 'NULL'
            join = 'LEFT JOIN mouse_events m ON m.event_id=e.id' if has_mouse else ''
            # Aggregate in SQLite instead of constructing a Python object for every
            # recorded event each refresh. Only bounded log/path tails leave SQLite.
            button,event_type,observations = ('m.button','m.event_type','COALESCE(m.observations,1)') if has_mouse else ('NULL','NULL','1')
            where = 'e.epoch_ms>=? AND e.epoch_ms<?'
            rows = db.execute(f"""SELECT e.kind,e.key_code,e.is_repeat,{button} AS button,
                {event_type} AS event_type,CAST((e.epoch_ms-?)/? AS INTEGER) AS bucket,
                COUNT(*) AS n,SUM({observations}) AS observations,
                MIN(e.epoch_ms) AS first,MAX(e.epoch_ms) AS last
                FROM events e {join} WHERE {where} AND e.kind IN (2,3,10,11,12,16){mixed_filter}
                GROUP BY e.kind,e.key_code,e.is_repeat,button,event_type,bucket""",
                (start,bucket_ms,start,file_end))
            for row in rows:
                kind,n=row['kind'],row['n'];bucket=bins[row['bucket']]
                first=row['first'] if first is None else min(first,row['first'])
                last=row['last'] if last is None else max(last,row['last'])
                if kind==2:
                    totals['keys']+=n;bucket['keys']+=n;keys[row['key_code']]+=n
                    if row['is_repeat']: totals['repeats']+=n
                elif kind==16: totals['key_releases']+=n
                elif kind==3: totals['modifiers']+=n
                elif kind==11:
                    totals['clicks']+=n;bucket['clicks']+=n;buttons[row['button']]+=n
                elif kind==12: totals['releases']+=n
                elif kind==10:
                    if row['event_type'] == 22:
                        totals['scrolls'] = totals.get('scrolls',0)+n; bucket['scrolls'] = bucket.get('scrolls',0)+n
                        continue
                    totals['moves']+=n;bucket['moves']+=n;totals['observations']+=row['observations']
                    if row['event_type'] in (6,7,27): totals['drags']+=n;bucket['drags']+=n
            if has_mouse:
                # SQLite integer casts truncate toward zero; correct to floor for
                # displays positioned left of / above the origin.
                floor_x='CAST(m.x/64 AS INTEGER)-(m.x/64<CAST(m.x/64 AS INTEGER))'
                floor_y='CAST(m.y/64 AS INTEGER)-(m.y/64<CAST(m.y/64 AS INTEGER))'
                for row in db.execute(f"""SELECT ({floor_x})*64 AS x,({floor_y})*64 AS y,
                    SUM(e.kind=11) AS clicks,SUM(e.kind=10) AS moves
                    FROM events e JOIN mouse_events m ON m.event_id=e.id
                    WHERE {where} AND e.kind IN (10,11){mouse_filter} AND (m.event_type IS NULL OR m.event_type!=22) AND ABS(m.x)<=100000 AND ABS(m.y)<=100000
                    GROUP BY 1,2 LIMIT 25000""",(start,file_end)):
                    key=(row['x'],row['y'])
                    if key not in cells and len(cells)<25000: cells[key]=dict(x=row['x'],y=row['y'],clicks=0,moves=0)
                    if key in cells:
                        cells[key]['clicks']+=row['clicks'];cells[key]['moves']+=row['moves']
                tail=db.execute(f"""SELECT e.session_id,e.epoch_ms,e.kind,m.x,m.y,m.event_type
                    FROM events e JOIN mouse_events m ON m.event_id=e.id
                    WHERE {where} AND e.kind IN (10,11,12){mouse_filter} ORDER BY e.epoch_ms DESC,e.id DESC LIMIT 601""",(start,file_end)).fetchall()
                previous=None
                for row in reversed(tail):
                    valid=row['x'] is not None and row['y'] is not None and math.isfinite(row['x']) and math.isfinite(row['y']) and abs(row['x'])<=100000 and abs(row['y'])<=100000
                    if row['kind']!=10 or row['event_type']==22 or not valid: previous=None;continue
                    if previous and previous['session_id']==row['session_id'] and 0<=row['epoch_ms']-previous['epoch_ms']<=200:
                        paths.append([previous['x'],previous['y'],row['x'],row['y'],row['epoch_ms'],row['event_type'] in (6,7,27)])
                    previous=row
            tail=db.execute(f"""SELECT e.epoch_ms,e.kind,e.key_code,e.flags,e.is_repeat,{button} AS button,
                {source_ns} AS source_ns,{detail} AS detail
                FROM events e {join} WHERE {where} AND e.kind IN (2,11,12,16){mixed_filter}
                ORDER BY e.epoch_ms DESC,e.id DESC LIMIT 150""",(start,file_end)).fetchall()
            for row in reversed(tail):
                item = dict(timestamp=row['epoch_ms'],kind=row['kind'],code=row['key_code'],flags=row['flags'],repeat=bool(row['is_repeat']),button=row['button'],source_ns=row['source_ns'])
                try:
                    details = json.loads(row['detail']) if row['detail'] else None
                    if isinstance(details, dict): item['event_details'] = details
                except (ValueError, TypeError):
                    pass
                recent.append(item)
        except sqlite3.Error as error:
            errors.append(f'{path.name}: {error}')
        finally:
            db.close()
    layout = None
    try:
        candidate = json.loads((directory/'runtime'/'display-layout.json').read_text())
        displays = candidate.get('displays', []) if isinstance(candidate,dict) else None
        if isinstance(displays,list) and all(isinstance(d,dict) and all(isinstance(d.get(k), (float,int)) and math.isfinite(d[k]) for k in ('x','y','width','height')) and d['width']>0 and d['height']>0 for d in displays):
            layout = candidate
    except (OSError, ValueError, TypeError):
        pass
    return dict(start=start, end=end, bucket_ms=bucket_ms, totals=totals, bins=bins, display_layout=layout,
                keys=[dict(code=code,count=count) for code,count in keys.most_common()],
                buttons=[dict(button=button,count=count) for button,count in buttons.most_common()],
                cells=list(cells.values()), cell_size=64, paths=list(paths),
                recent=sorted(recent,key=lambda row:row['timestamp'],reverse=True), recent_limit=150,
                first=first,last=last,errors=errors)


TIMING_NAMES = ('double_click_interval', 'mouse_speed', 'mouse_pace', 'movement_duration', 'movement_distance', 'key_interval', 'key_hold', 'click_interval', 'click_hold', 'scroll_speed', 'scroll_interval')

def read_timing_metrics(directory, start, end, exclude_game_mouse=True, overlay_days=False, day_start_minutes=420, device=None):
    """Timing summaries across the selected range; no raw events leave the server."""
    if not 0 <= day_start_minutes < 1440:
        raise ValueError('Invalid day start')
    span = end - start
    bucket_ms = 900_000 if overlay_days else (300_000 if span <= 93_600_000 else
                 900_000 if span <= 4 * 86_400_000 else
                 3_600_000 if span <= 8 * 86_400_000 else 10_800_000)
    count = 86_400_000 // bucket_ms if overlay_days else math.ceil((end - start) / bucket_ms)
    names = TIMING_NAMES
    buckets = {name: [dict(count=0, mean=0.0, m2=0.0) for _ in range(count)] for name in names} if not overlay_days else {name: {} for name in names}
    minute_cache, day_lengths = {}, {}
    errors = []

    def add(name, epoch, value, weight=1.0, duration_ms=0.0, distance=0.0):
        if overlay_days:
            minute = epoch // 60_000
            location = minute_cache.get(minute)
            if location is None:
                local = dt.datetime.fromtimestamp(minute * 60)
                shifted = local - dt.timedelta(minutes=day_start_minutes)
                date = shifted.date()
                first, following = TimingDayCache.bounds(date, day_start_minutes)
                day_lengths[date.isoformat()] = math.ceil((following-first)/bucket_ms)
                location = (date.isoformat(), (minute*60_000-first)//bucket_ms)
                minute_cache[minute] = location
            day, index = location
            day_buckets = buckets[name].get(day)
            if day_buckets is None:
                day_buckets = [dict(count=0, mean=0.0, m2=0.0) for _ in range(day_lengths[day])]
                buckets[name][day] = day_buckets
            samples = day_buckets
        else:
            index = (epoch - start) // bucket_ms
            samples = buckets[name]
        if not (0 <= index < len(samples) and math.isfinite(value)):
            return
        sample = samples[index]
        sample['count'] += 1
        sample['weighted'] = name == 'mouse_pace'
        sample['weight'] = sample.get('weight', 0.0) + weight
        delta = value - sample['mean']
        sample['mean'] += delta * weight / sample['weight']
        sample['m2'] += weight * delta * (value - sample['mean'])
        sample['duration_ms'] = sample.get('duration_ms', 0.0) + duration_ms
        sample['distance'] = sample.get('distance', 0.0) + distance
        sample['min'] = min(sample.get('min', value), value)
        sample['max'] = max(sample.get('max', value), value)

    for path, file_end in database_files(directory, start, end, device):
        db = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.5)
        db.row_factory = sqlite3.Row
        previous_move, previous_click, previous_scroll, movements, typing = {}, {}, {}, {}, {}
        def finish_movement(session):
            movement = movements.pop(session, None)
            if movement:
                add('movement_duration', movement[0], movement[1] * 1000)
                add('movement_distance', movement[0], movement[2])
        try:
            install_read_views(db,start,file_end,kinds=(2,3,10,11,12,16),windowed=True)
            filtered = exclude_game_mouse and prepare_game_exclusions(db, end)
            typing_context = typing_context_lookup(db, end)
            has_mouse = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mouse_events'").fetchone()
            columns = {row['name'] for row in db.execute('PRAGMA table_info(mouse_events)')} if has_mouse else set()
            event_columns = {row['name'] for row in db.execute('PRAGMA table_info(events)')}
            detail = 'e.detail' if 'detail' in event_columns else 'NULL'
            join = 'LEFT JOIN mouse_events m ON m.event_id=e.id' if has_mouse else ''
            mouse = lambda field: f'm.{field}' if field in columns else 'NULL'
            rows = db.execute(f'''SELECT e.session_id,{('e.seq' if 'seq' in event_columns else 'NULL')} AS seq,e.epoch_ms,e.source_ns,e.kind,e.is_repeat,
                {('e.key_code' if 'key_code' in event_columns else 'NULL')} AS key_code,
                {('e.flags' if 'flags' in event_columns else '0')} AS flags,
                {mouse('x')} AS x,{mouse('y')} AS y,{mouse('button')} AS button,
                {mouse('click_count')} AS click_count, {mouse('event_type')} AS event_type,
                {mouse('scroll_dx')} AS scroll_dx, {mouse('scroll_dy')} AS scroll_dy, {detail} AS detail,
                {('game_mouse(e.session_id,e.seq)' if filtered else '0')} AS game_mouse
                FROM events e {join}
                WHERE e.epoch_ms>=? AND e.epoch_ms<? AND e.kind IN (2,10,11,12,16)
                ORDER BY e.session_id,e.source_ns,e.id''', (start, file_end))
            for row in rows:
                session, epoch, source = row['session_id'], row['epoch_ms'], row['source_ns']
                if source is None:
                    if row['kind'] == 2 and session in typing: typing[session].reset()
                    continue
                kind, x, y = row['kind'], row['x'], row['y']
                if kind in (10,11,12) and row['game_mouse']:
                    if kind == 10:
                        previous_move.pop(session, None); previous_scroll.pop(session, None); finish_movement(session)
                    else: previous_click.pop((session, row['button']), None)
                    continue
                position_ok = x is not None and y is not None and math.isfinite(x) and math.isfinite(y)
                if kind in (12,16) and row['detail']:
                    try:
                        hold = json.loads(row['detail']).get('hold_ns')
                        if isinstance(hold, (int,float)) and not isinstance(hold,bool) and 0 <= hold <= 3_600_000_000_000:
                            add('key_hold' if kind == 16 else 'click_hold', epoch, hold / 1e6)
                    except (ValueError, TypeError, AttributeError):
                        pass
                if kind == 10 and row['event_type'] == 22:
                    previous_move.pop(session, None); finish_movement(session)
                    distance = math.hypot(row['scroll_dx'] or 0, row['scroll_dy'] or 0)
                    old = previous_scroll.get(session)
                    if distance and old is not None:
                        milliseconds = (source-old) / 1e6
                        if 0 < milliseconds <= 2000: add('scroll_interval', epoch, milliseconds)
                        if 10 <= milliseconds <= 200: add('scroll_speed', epoch, distance * 1000 / milliseconds)
                    if distance: previous_scroll[session] = source
                    continue
                if kind == 10 and position_ok:
                    old = previous_move.get(session)
                    if old:
                        seconds = (source - old[0]) / 1e9
                        distance = math.hypot(x - old[1], y - old[2])
                        if 0.01 <= seconds <= 0.2 and 0 < distance <= 2000:
                            add('mouse_speed', epoch, distance / seconds, duration_ms=seconds*1000, distance=distance)
                            add('mouse_pace', epoch, seconds * 100_000 / distance, weight=distance)
                            movement_day = minute_cache[epoch//60_000][0] if overlay_days else None
                            if session in movements and movements[session][3] != movement_day:
                                finish_movement(session)
                            movement = movements.setdefault(session, [epoch, 0.0, 0.0, movement_day])
                            movement[1] += seconds; movement[2] += distance
                        else:
                            finish_movement(session)
                    previous_move[session] = (source, x, y)
                elif kind == 11 and position_ok:
                    key = (session, row['button'])
                    old = previous_click.get(key)
                    if old:
                        milliseconds = (source - old[0]) / 1e6
                        if 0 < milliseconds <= 2000: add('click_interval', epoch, milliseconds)
                    if row['click_count'] == 2 and old:
                        milliseconds = (source - old[0]) / 1e6
                        if 50 <= milliseconds <= 1000 and math.hypot(x - old[1], y - old[2]) <= 20:
                            add('double_click_interval', epoch, milliseconds)
                    previous_click[key] = (source, x, y)
                elif kind == 2:
                    rhythm = typing.get(session)
                    if rhythm is None:
                        rhythm = typing[session] = TypingRhythm()
                    for key_epoch, _, milliseconds in rhythm.push(epoch, source, row['key_code'], row['flags'],
                            row['is_repeat'], typing_context(session, row['seq'])):
                        add('key_interval', key_epoch, milliseconds)
        except sqlite3.Error as error:
            errors.append(f'{path.name}: {error}')
        finally:
            for session in list(movements): finish_movement(session)
            db.close()

    def export(sample, epoch):
        n = sample['count']
        if not n: return dict(start=epoch, count=0, mean=None, sd=None)
        weight = sample.get('weight', n)
        denominator = weight if sample.get('weighted') else n-1
        return dict(start=epoch, count=n, mean=sample['mean'] if n else None,
                    sd=math.sqrt(max(0, sample['m2']) / denominator) if n>1 and denominator>0 else None,
                    weight=weight, duration_ms=sample.get('duration_ms',0), distance=sample.get('distance',0),
                    min=sample.get('min'), max=sample.get('max'))

    series, daily_series = {}, {}
    for name, samples in buckets.items():
        if overlay_days:
            daily_series[name] = [dict(day=day, series=[export(sample, index * bucket_ms)
                for index, sample in enumerate(day_buckets)]) for day, day_buckets in sorted(samples.items())]
        else:
            series[name] = [export(sample, start + index * bucket_ms) for index, sample in enumerate(samples)]
    if overlay_days:
        series = combine_daily_series(daily_series, bucket_ms)
    return dict(start=start, end=end, bucket_ms=bucket_ms, series=series, daily_series=daily_series,
                overlay_days=overlay_days, day_start_minutes=day_start_minutes, errors=errors)


def combine_daily_series(daily_series, bucket_ms):
    """Give sampled days equal weight at each elapsed-time bucket from day start."""
    count = 86_400_000 // bucket_ms
    result = {}
    for name, days in daily_series.items():
        result[name] = []
        for index in range(count):
            present = [day['series'][index] for day in days if index < len(day['series']) and day['series'][index]['count']]
            means = [row['mean'] for row in present]
            mean = sum(means) / len(means) if means else None
            sd = math.sqrt(sum((value - mean) ** 2 for value in means) / (len(means) - 1)) if len(means) > 1 else None
            result[name].append(dict(start=index * bucket_ms, count=sum(row['count'] for row in present),
                                     days=len(means), mean=mean, sd=sd))
    return result


class TimingDayCache:
    """Reuse completed local days; only the unfinished day needs another raw scan."""
    def __init__(self, directory):
        self.file = directory / 'runtime' / 'timing-day-cache-v5.json'
        self.lock = threading.Lock()
        try:
            loaded = json.loads(self.file.read_text())
            self.days = loaded if isinstance(loaded, dict) else {}
        except (OSError, ValueError):
            self.days = {}

    @staticmethod
    def bounds(day, day_start_minutes):
        base = dt.datetime.combine(day, dt.time()) + dt.timedelta(minutes=day_start_minutes)
        following = dt.datetime.combine(day + dt.timedelta(days=1), dt.time()) + dt.timedelta(minutes=day_start_minutes)
        return round(base.timestamp() * 1000), round(following.timestamp() * 1000)

    def read(self, directory, start, end, exclude_game_mouse, day_start_minutes, device=None):
        day = (dt.datetime.fromtimestamp(start / 1000) - dt.timedelta(minutes=day_start_minutes)).date()
        if self.bounds(day, day_start_minutes)[0] != start:
            return read_timing_metrics(directory, start, end, exclude_game_mouse, True, day_start_minutes, device)
        complete = []
        while True:
            first, following = self.bounds(day, day_start_minutes)
            if first < start or following > end - 120_000:
                break
            complete.append(day)
            day += dt.timedelta(days=1)
        keys = []
        for date in complete:
            first, following = self.bounds(date, day_start_minutes)
            sources = database_files(directory, first, following, device)
            identity = ','.join(f'{path.parent.name}/{path.name}-{path.stat().st_ino}-{limit}' for path, limit in sources)
            keys.append(f'{day_start_minutes}:{int(exclude_game_mouse)}:{date.isoformat()}:{device or ""}:{identity}')
        with self.lock:
            cached = [self.days.get(key) for key in keys]
        cached = [value if isinstance(value, dict) and
                  all(name in value for name in TIMING_NAMES)
                  else None for value in cached]
        if not complete or all(value is None for value in cached):
            result = read_timing_metrics(directory, start, end, exclude_game_mouse, True, day_start_minutes, device)
            if not result['errors'] and complete:
                profiles = {name: {entry['day']: entry for entry in result['daily_series'][name]}
                            for name in result['daily_series']}
                with self.lock:
                    for key, date in zip(keys, complete):
                        self.days[key] = {name: profiles[name].get(date.isoformat()) for name in profiles}
                    try:
                        self.save()
                    except OSError:
                        pass  # A cache write must never prevent a fresh calculation.
            return result
        missing = [index for index,value in enumerate(cached) if value is None]
        updates = {}
        while missing:
            first_index = missing.pop(0); last_index = first_index
            while missing and missing[0] == last_index+1: last_index = missing.pop(0)
            block_start = self.bounds(complete[first_index], day_start_minutes)[0]
            block_end = self.bounds(complete[last_index], day_start_minutes)[1]
            block = read_timing_metrics(directory, max(start,block_start-2000), block_end,
                                        exclude_game_mouse, True, day_start_minutes, device)
            if block['errors']:
                return read_timing_metrics(directory,start,end,exclude_game_mouse,True,day_start_minutes,device)
            profiles = {name:{entry['day']:entry for entry in block['daily_series'][name]} for name in TIMING_NAMES}
            for index in range(first_index,last_index+1):
                value = {name:profiles[name].get(complete[index].isoformat()) for name in TIMING_NAMES}
                cached[index]=value; updates[keys[index]]=value
        if updates:
            with self.lock:
                self.days.update(updates)
                try: self.save()
                except OSError: pass
        daily_series = {name: [] for name in TIMING_NAMES}
        for date, value in zip(complete, cached):
            for name in daily_series:
                if value.get(name):
                    daily_series[name].append(value[name])
        tail_start = self.bounds(day, day_start_minutes)[0]
        errors = []
        if tail_start < end:
            tail = read_timing_metrics(directory, max(start, tail_start - 2000), end,
                                       exclude_game_mouse, True, day_start_minutes, device)
            errors = tail['errors']
            for name in daily_series:
                daily_series[name].extend(entry for entry in tail['daily_series'][name]
                                          if entry['day'] == day.isoformat())
        return dict(start=start, end=end, bucket_ms=900_000,
                    series=combine_daily_series(daily_series, 900_000), daily_series=daily_series,
                    overlay_days=True, day_start_minutes=day_start_minutes, errors=errors)

    def save(self):
        self.file.parent.mkdir(parents=True, exist_ok=True)
        temporary = self.file.with_suffix('.pending')
        temporary.write_text(json.dumps(self.days, separators=(',', ':')))
        temporary.chmod(0o600)
        temporary.replace(self.file)


class AppIcons:
    """Cached native icons; extraction never blocks a hover or timeline response."""
    def __init__(self, directory, helper=None):
        self.helper=helper
        self.file=directory/'runtime'/'app-icons.json'
        self.values={}
        self.attempted=set()
        self.lock=threading.Lock()
        self.busy=False
        try:
            data=json.loads(self.file.read_text())
            if isinstance(data,dict): self.values={k:v for k,v in data.items() if self.valid(v)}
        except (OSError,ValueError): pass

    @staticmethod
    def valid(value):
        return isinstance(value,str) and value.startswith('data:image/png;base64,') and len(value)<50000

    def get(self, segments):
        paths={s['context'].get('app'):s['context'].get('appPath') for s in segments}
        with self.lock:
            result={app:self.values[path] for app,path in paths.items() if app and path in self.values}
            pending=sorted({p for p in paths.values() if isinstance(p,str) and p.endswith('.app') and p not in self.values and p not in self.attempted})[:64]
            if self.helper and pending and not self.busy:
                self.attempted.update(pending);self.busy=True
                threading.Thread(target=self.extract,args=(pending,),daemon=True).start()
            return result

    def extract(self, paths):
        try:
            process=subprocess.run([str(self.helper),'--app-icons'],input=json.dumps(paths),capture_output=True,text=True,timeout=8,check=True)
            icons=json.loads(process.stdout)
            if isinstance(icons,dict):
                with self.lock:
                    self.values.update({p:v for p,v in icons.items() if p in paths and self.valid(v)})
                    self.file.parent.mkdir(parents=True,exist_ok=True)
                    self.file.write_text(json.dumps(self.values))
                    self.file.chmod(0o600)
        except (OSError,ValueError,subprocess.SubprocessError): pass
        finally:
            with self.lock: self.busy=False


class Server(ThreadingHTTPServer):
    daemon_threads = True
    def __init__(self, address, directory, token, icon_helper=None):
        self.directory, self.token = directory, token
        self.icons=AppIcons(directory,icon_helper)
        self.timing_cache=TimingDayCache(directory)
        super().__init__(address, Handler)


def _section_labels_path(directory):
    return Path(directory) / 'section_labels.json'


def read_section_labels(directory, start=None, end=None):
    path = _section_labels_path(directory)
    if not path.exists():
        return []
    try:
        items = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(items, list):
            return []
    except (OSError, json.JSONDecodeError):
        return []
    out = []
    for item in items:
        if not isinstance(item, dict):
            continue
        s, e, lbl = item.get('start'), item.get('end'), str(item.get('label') or '').strip()
        if not (isinstance(s, (int, float)) and isinstance(e, (int, float)) and s < e and lbl):
            continue
        if start is not None and e <= start:
            continue
        if end is not None and s >= end:
            continue
        out.append({'start': int(s), 'end': int(e), 'label': lbl[:120]})
    out.sort(key=lambda row: (row['start'], row['end']))
    return out


def save_section_label(directory, start, end, label):
    start, end = int(start), int(end)
    if not (0 <= start < end):
        raise ValueError('Invalid section time span')
    clean = str(label or '').strip()[:120]
    path = _section_labels_path(directory)
    existing = read_section_labels(directory)
    kept = [row for row in existing if not (abs(row['start'] - start) <= 60_000 and abs(row['end'] - end) <= 60_000)]
    if clean:
        kept.append({'start': start, 'end': end, 'label': clean})
    kept.sort(key=lambda row: (row['start'], row['end']))
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(kept, ensure_ascii=False, indent=2), encoding='utf-8')
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, path)
    return kept


_DASH_CACHE_LOCK = threading.Lock()
_DASH_CACHE = {}  # (str(directory), start, end, device) -> (cached_at, segments, metadata, errors)


def _cached_dashboard_segments(directory, start, end, now, device=None):
    key = (str(directory), start, end, device or '')
    ttl = 5.0 if end >= now - 90_000 else 60.0
    now_mono = time.monotonic()
    with _DASH_CACHE_LOCK:
        hit = _DASH_CACHE.get(key)
        if hit and (now_mono - hit[0]) < ttl:
            return hit[1], hit[2], hit[3]
    dash = read_dashboard(directory, start, end, now, device, include_raw_segments=True)
    segs = dash.get('raw_segments') if dash.get('raw_segments') is not None else dash['segments']
    meta, errs = dash.get('metadata') or [], dash.get('errors', [])
    with _DASH_CACHE_LOCK:
        if len(_DASH_CACHE) > 8:
            _DASH_CACHE.clear()
        _DASH_CACHE[key] = (time.monotonic(), segs, meta, errs)
    return segs, meta, errs


def read_focus_report(directory, start, end, now, day_start_minutes=420, device=None):
    segs, meta, errs = _cached_dashboard_segments(directory, start, end, now, device)
    recorded = [item for item in meta if isinstance(item.get('data'), dict) and 'focus_score' in item['data']]
    report = compute_focus_analysis(segs, start, end, day_start_minutes=day_start_minutes, recorded_samples=recorded)
    report['now'] = now
    report['errors'] = errs
    return report


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _valid_origin(self):
        port = self.server.server_address[1]
        hosts = {f'127.0.0.1:{port}', f'localhost:{port}'}
        if self.headers.get('Host') not in hosts:
            self.respond(403, b'Invalid host', 'text/plain')
            return False
        origin = self.headers.get('Origin')
        if origin and origin not in {f'http://{host}' for host in hosts}:
            self.respond(403, b'Invalid origin', 'text/plain')
            return False
        return True

    def do_POST(self):
        if not self._valid_origin():
            return
        parsed = urlparse(self.path)
        if parsed.path != '/api/labels':
            return self.respond(404, b'Not found', 'text/plain')
        expected = 'Bearer ' + self.server.token
        if not hmac.compare_digest(self.headers.get('Authorization', ''), expected):
            return self.respond(401, b'Unauthorized', 'text/plain')
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if length <= 0 or length > 16_384:
                raise ValueError('Invalid request size')
            payload = json.loads(self.rfile.read(length).decode('utf-8'))
            labels = save_section_label(self.server.directory, payload['start'], payload['end'], payload.get('label', ''))
            body = json.dumps({'labels': labels}, ensure_ascii=False).encode()
            return self.respond(200, body, 'application/json; charset=utf-8')
        except (ValueError, KeyError, json.JSONDecodeError, OSError) as error:
            return self.respond(400, json.dumps({'error': str(error)}).encode(), 'application/json')

    def do_GET(self):
        port = self.server.server_address[1]
        hosts = {f'127.0.0.1:{port}', f'localhost:{port}'}
        if self.headers.get('Host') not in hosts:
            return self.respond(403, b'Invalid host', 'text/plain')
        origin = self.headers.get('Origin')
        if origin and origin not in {f'http://{host}' for host in hosts}:
            return self.respond(403, b'Invalid origin', 'text/plain')
        parsed = urlparse(self.path)
        if parsed.path in ('/api/timeline', '/api/input', '/api/metrics', '/api/focus'):
            expected = 'Bearer ' + self.server.token
            if not hmac.compare_digest(self.headers.get('Authorization', ''), expected):
                return self.respond(401, b'Unauthorized', 'text/plain')
            try:
                query = parse_qs(parsed.query)
                now = int(time.time() * 1000)
                start = int(query.get('start', [now - 3600000])[0])
                end = int(query.get('end', [now])[0])
                if not (0 <= start < end and end - start <= 93 * 86_400_000):
                    raise ValueError('Choose a range of at most 93 days')
                exclude_game_mouse = query.get('exclude_game_mouse', ['1'])[0] != '0'
                overlay_days = query.get('overlay_days', ['0'])[0] == '1'
                day_start_minutes = int(query.get('day_start_minutes', ['420'])[0])
                device = query.get('device', [''])[0] or None  # name or hardware UUID; default: all devices
                devices_param = query.get('devices', [''])[0] or None
                include_system_ui = query.get('include_system_ui', ['1'])[0] != '0'
                result = (read_dashboard(self.server.directory, start, end, now, device, include_raw_segments=True, devices=devices_param, include_system_ui=include_system_ui) if parsed.path=='/api/timeline'
                          else read_focus_report(self.server.directory, start, end, now, day_start_minutes, device) if parsed.path=='/api/focus'
                          else (self.server.timing_cache.read(self.server.directory, start, end, exclude_game_mouse, day_start_minutes, device)
                                if overlay_days else read_timing_metrics(self.server.directory, start, end, exclude_game_mouse, False, day_start_minutes, device)) if parsed.path=='/api/metrics'
                          else read_input_activity(self.server.directory, start, end, exclude_game_mouse, device))
                if parsed.path=='/api/timeline':
                    raw_mac_segs = result.pop('raw_segments', [])
                    if devices_param is None:
                        with _DASH_CACHE_LOCK:
                            if len(_DASH_CACHE) > 8:
                                _DASH_CACHE.clear()
                            _DASH_CACHE[(str(self.server.directory), start, end, device or '')] = (
                                time.monotonic(), raw_mac_segs, result.get('metadata') or [], result.get('errors', [])
                            )
                    result['icons']=self.server.icons.get(result['segments'])
                    result['section_labels']=read_section_labels(self.server.directory, start, end)
                    if end - start <= 93_600_000 and raw_mac_segs:
                        result['focus_buckets']=compute_focus_buckets(raw_mac_segs, start, end)
                    elif end - start <= 93_600_000:
                        result['focus_buckets']=[]
                body = json.dumps(result, ensure_ascii=False, separators=(',', ':')).encode()
                return self.respond(200, body, 'application/json; charset=utf-8')
            except (ValueError, sqlite3.Error, OSError) as error:
                return self.respond(400, json.dumps({'error': str(error)}).encode(), 'application/json')
        assets = {'/': ('index.html', 'text/html'), '/app.js': ('app.js', 'text/javascript'), '/focus.js': ('focus.js', 'text/javascript'), '/input.js': ('input.js', 'text/javascript'), '/timing.js': ('timing.js', 'text/javascript'), '/ui.js': ('ui.js', 'text/javascript'), '/style.css': ('style.css', 'text/css'), '/vertical.css': ('vertical.css', 'text/css'), '/shell.css': ('shell.css', 'text/css')}
        if parsed.path not in assets:
            return self.respond(404, b'Not found', 'text/plain')
        file, mime = assets[parsed.path]
        self.respond(200, (ASSETS / file).read_bytes(), mime + '; charset=utf-8')

    def respond(self, status, body, content_type):
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Referrer-Policy', 'no-referrer')
        self.send_header('Content-Security-Policy', "default-src 'self'; connect-src 'self'; img-src 'self' data:; script-src 'self'; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'")
        self.end_headers()
        self.wfile.write(body)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--directory', type=Path, default=DEFAULT)
    parser.add_argument('--port', type=int, default=8765)
    parser.add_argument('--parent-pid', type=int)
    parser.add_argument('--icon-helper', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    token = secrets.token_urlsafe(32)
    server = Server(('127.0.0.1', args.port), args.directory, token, args.icon_helper)
    signal.signal(signal.SIGTERM, lambda *_: (_ for _ in ()).throw(SystemExit(0)))
    if args.parent_pid:
        def watch_parent():
            while os.getppid() == args.parent_pid:
                time.sleep(5)
            server.shutdown()
        threading.Thread(target=watch_parent, daemon=True).start()
    port = server.server_address[1]
    endpoint = args.directory / 'viewer.json'
    endpoint.write_text(json.dumps(dict(url=f'http://127.0.0.1:{port}/#{token}', pid=os.getpid())))
    try:
        server.serve_forever(poll_interval=1)
    finally:
        server.server_close()
        try:
            if json.loads(endpoint.read_text()).get('pid') == os.getpid():
                endpoint.unlink(missing_ok=True)
        except (OSError, ValueError):
            pass


if __name__ == '__main__':
    main()
