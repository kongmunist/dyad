#!/usr/bin/env python3
"""Read/export logs and create consistent compressed backups. Python standard library plus the bundled Zstd codec for schema 6."""
import argparse
import contextlib
import datetime as dt
import gzip
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import struct
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'viewer'))
from personal_config import resolve_data_dir
DEFAULT = resolve_data_dir()
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'viewer'))
from archive_storage import connect_readonly as connect_archived
from phone_activity import discover_biome_devices, summarize_cross_device


def connect_readonly(path):
    return connect_archived(path)


def device_of(path):
    """Device identity of one monthly file: its schema-3 `meta` table, else a `device.json`
    sidecar in its folder (used for imported data), else unknown."""
    device = dict(device_uuid=None, device_name=None)
    try:
        with contextlib.closing(sqlite3.connect(path.resolve().as_uri()+'?mode=ro',uri=True,timeout=1)) as db:
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='meta'").fetchone():
                values = dict(db.execute("SELECT key, value FROM meta WHERE key IN ('device_uuid','device_name')"))
                device.update({k: v for k, v in values.items() if v})
    except sqlite3.Error:
        pass
    if device['device_uuid'] is None:
        try:
            sidecar = json.loads((path.parent / 'device.json').read_text())
            device.update({k: sidecar.get(k) for k in ('device_uuid', 'device_name') if sidecar.get(k)})
        except (OSError, ValueError, AttributeError):
            pass
    return device


def discover(directory):
    """Every monthly file under a data folder: per-device `devices/<name>-<uuid8>/`, the
    `legacy-import/` folder, and files directly in the folder (pre-device layout, or a
    folder passed explicitly). Returns dicts with path, source and device identity."""
    found = []
    folders = [(directory, 'native'), (directory / 'legacy-import', 'legacy')]
    devices = directory / 'devices'
    if devices.is_dir():
        folders[1:1] = [(folder, 'native') for folder in sorted(devices.iterdir()) if folder.is_dir()]
    for folder, source in folders:
        if directory.name == 'legacy-import':
            source = 'legacy'
        for path in sorted(folder.glob('????-??.sqlite')):
            found.append(dict(path=path, source=source, **device_of(path)))
    return found


def matches_device(item, device):
    if not device:
        return True
    wanted = device.casefold()
    return any(value and (value.casefold() == wanted or (len(wanted) >= 8 and value.casefold().startswith(wanted)))
               for value in (item['device_uuid'], item['device_name']))


def stats(directory, device=None):
    for item in discover(directory):
        if not matches_device(item, device):
            continue
        path = item['path']
        with connect_readonly(path) as db:
            rows = db.execute('SELECT kind, count(*) FROM events GROUP BY kind').fetchall()
            first, last = db.execute('SELECT min(epoch_ms), max(epoch_ms) FROM events').fetchone()
        total = sum(p.stat().st_size for p in [path, Path(str(path) + '-wal'), Path(str(path) + '-shm')] if p.exists())
        print(json.dumps(dict(file=str(path.relative_to(directory)), bytes=total, counts=dict(rows), first_ms=first, last_ms=last,
                              source=item['source'], device_uuid=item['device_uuid'], device_name=item['device_name']),
                         ensure_ascii=False))


def export(path, kind=None):
    with connect_readonly(path) as db:
        db.row_factory = sqlite3.Row
        query = '''SELECT s.uuid AS session, e.seq, e.epoch_ms, e.continuous_ns, e.kind,
                   e.pid, c.json AS context, e.detail, e.key_code, e.flags, e.is_repeat, e.source_ns
                   FROM events e JOIN sessions s ON s.id=e.session_id
                   LEFT JOIN contexts c ON c.id=e.context_id'''
        has_mouse = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='mouse_events'").fetchone()
        if has_mouse:
            query = query.replace('e.source_ns\n', 'e.source_ns, m.x AS mouse_x, m.y AS mouse_y, m.event_type AS mouse_event_type, m.button AS mouse_button, m.click_count AS mouse_click_count, m.observations AS mouse_observations\n')
            query += ' LEFT JOIN mouse_events m ON m.event_id=e.id'
            if 'scroll_dy' in {row[1] for row in db.execute('PRAGMA table_info(mouse_events)')}:
                query = query.replace('m.observations AS mouse_observations\n', 'm.observations AS mouse_observations, m.scroll_dx AS mouse_scroll_dx, m.scroll_dy AS mouse_scroll_dy, m.scroll_phase AS mouse_scroll_phase, m.momentum_phase AS mouse_momentum_phase\n')
        has_imu = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='imu_chunks'").fetchone()
        if has_imu:
            query = query.replace('FROM events e', ', i.encoding AS imu_encoding, i.sample_count AS imu_count, i.samples AS imu_data FROM events e', 1)
            query += ' LEFT JOIN imu_chunks i ON i.event_id=e.id'
        parameters = ()
        if kind is not None:
            query += ' WHERE e.kind=?'
            parameters = (kind,)
        query += ' ORDER BY e.id'
        for row in db.execute(query, parameters):
            value = dict(row)
            if value['context'] is not None:
                value['context'] = json.loads(value['context'])
            if has_imu:
                data = value.pop('imu_data')
                encoding = value.pop('imu_encoding')
                count = value.pop('imu_count')
                if data is not None:
                    value['imu'] = decode_imu(data, encoding, count)
            print(json.dumps(value, ensure_ascii=False))


def decode_imu(data, encoding, count):
    if encoding != 1 or len(data) != count * 17:
        raise ValueError('Unsupported or corrupt IMU chunk')
    result = []
    for offset_us, usage, x, y, z in struct.iter_unpack('<IBiii', data):
        if usage not in (3, 9):
            raise ValueError('Unknown IMU sensor usage')
        result.append(dict(offset_us=offset_us, sensor='accelerometer' if usage == 3 else 'gyroscope',
                           unit='g' if usage == 3 else 'deg/s',
                           x=x / 65536, y=y / 65536, z=z / 65536))
    return result


def backup(path, destination):
    destination.mkdir(parents=True, exist_ok=True, mode=0o700)
    output = destination / (path.name + '.gz')
    if output.exists():
        raise FileExistsError(f'Refusing to overwrite {output}')
    # Snapshot in a private temp directory; never copy a live SQLite file directly.
    with tempfile.TemporaryDirectory(prefix='dyad-backup-') as temp:
        snapshot = Path(temp) / path.name
        started = time.monotonic()
        def progress(status, remaining, total):
            if time.monotonic() - started > 60:
                raise TimeoutError('Snapshot exceeded 60 seconds; try again when the writer is less busy')
        source = sqlite3.connect(path.resolve().as_uri()+'?mode=ro',uri=True,timeout=1)
        target = sqlite3.connect(snapshot)
        try:
            source.backup(target, pages=256, progress=progress, sleep=0.1)
            target.execute('PRAGMA journal_mode=DELETE')
            if target.execute('PRAGMA quick_check').fetchone()[0] != 'ok':
                raise RuntimeError('Backup integrity check failed')
        finally:
            target.close(); source.close()
        digest = hashlib.sha256()
        # Write a temporary archive, verify it, then publish without overwriting existing files.
        descriptor, temporary_name = tempfile.mkstemp(prefix='.backup-', dir=destination)
        temporary = Path(temporary_name)
        try:
            with os.fdopen(descriptor, 'wb') as raw:
                with gzip.GzipFile(filename=path.name, mode='wb', fileobj=raw, compresslevel=6, mtime=0) as zipped:
                    with snapshot.open('rb') as data:
                        while chunk := data.read(1024 * 1024):
                            digest.update(chunk); zipped.write(chunk)
                raw.flush(); os.fsync(raw.fileno())
            check = hashlib.sha256()
            with gzip.open(temporary, 'rb') as data:
                while chunk := data.read(1024 * 1024):
                    check.update(chunk)
            if check.digest() != digest.digest():
                raise RuntimeError('Compressed backup verification failed')
            os.link(temporary, output)  # Atomic, fails if the destination already exists.
            print(json.dumps(dict(file=str(output), snapshot_sha256=digest.hexdigest(), bytes=output.stat().st_size)))
        finally:
            temporary.unlink(missing_ok=True)
    # Source remains intact. Use a fresh destination for later snapshots of an active month.
    return output


def _parse_timestamp_ms(value):
    text = str(value).strip()
    if text.isdigit():
        num = int(text)
        return num * 1000 if num < 10_000_000_000 else num
    parsed = dt.datetime.fromisoformat(text.replace('Z', '+00:00'))
    if parsed.tzinfo is None:
        parsed = parsed.astimezone()
    return int(parsed.timestamp() * 1000)


def list_all_devices(directory=DEFAULT):
    """Return all local Mac recorder devices plus synced remote Biome devices (iPhone/iPad/Mac)."""
    import server as viewer_server
    return viewer_server.list_available_devices(Path(directory))


def read_unified_intervals(directory=DEFAULT, start_ms=None, end_ms=None, devices='all', include_system_ui=True):
    """Return canonical time-sorted intervals across Mac and synced remote/iOS devices."""
    import server as viewer_server
    now_ms = int(time.time() * 1000)
    end_ms = now_ms if end_ms is None else int(end_ms)
    start_ms = end_ms - 86_400_000 if start_ms is None else int(start_ms)
    dash = viewer_server.read_dashboard(
        Path(directory),
        start_ms,
        end_ms,
        now=now_ms,
        devices=devices,
        include_raw_segments=True,
        include_system_ui=include_system_ui,
    )
    # Use raw_segments for Mac + remote biome segments from recent/coalesced?
    # Re-read raw biome segments directly so nothing is coalesced away for analysis.
    from phone_activity import read_biome_segments, _device_id_matches
    mac_segs = dash.get('raw_segments') or []
    tokens = devices.split(',') if isinstance(devices, str) else list(devices or ())
    tokens = [t.strip() for t in tokens if t.strip()]
    biome_devs = discover_biome_devices(Path(directory))
    selected_biome = [d for d in biome_devs if tokens and _device_id_matches(d, tokens)]
    remote_segs = []
    if selected_biome:
        remote_segs, _ = read_biome_segments(
            Path(directory),
            start_ms,
            end_ms,
            device_ids=[d['device_uuid'] for d in selected_biome],
            include_system_ui=include_system_ui,
            biome_devices=biome_devs,
        )
    intervals = []
    for seg in sorted(mac_segs + remote_segs, key=lambda s: (s['start'], s['end'], s.get('device_id') or '')):
        ctx = seg.get('context') or {}
        if not ctx.get('app'):
            continue
        intervals.append(dict(
            start_ms=seg['start'],
            end_ms=seg['end'],
            duration_ms=seg['end'] - seg['start'],
            device_id=seg.get('device_id'),
            device_name=seg.get('device_name'),
            device_kind=seg.get('device_kind') or 'macos',
            source=seg.get('source') or 'native',
            app=ctx.get('app'),
            bundle_id=ctx.get('bundleID'),
            title=ctx.get('title'),
            url=ctx.get('document'),
            launch_reason=ctx.get('launchReason'),
            system_ui=bool(ctx.get('systemUI', False)),
            inferred_from_input=bool(seg.get('inferred_from_input', False)),
        ))
    return intervals


def summarize_device_overlap(intervals):
    """Exact union/overlap breakdown between Mac and remote/iOS intervals."""
    mac = [dict(start=r['start_ms'], end=r['end_ms']) for r in intervals if r.get('source') != 'biome']
    remote = [dict(start=r['start_ms'], end=r['end_ms']) for r in intervals if r.get('source') == 'biome']
    by_device = {}
    for row in intervals:
        key = row.get('device_name') or row.get('device_id') or 'unknown'
        by_device[key] = by_device.get(key, 0) + row['duration_ms']
    return dict(
        count=len(intervals),
        by_device_ms=by_device,
        **summarize_cross_device(mac, remote),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('stats'); p.add_argument('--directory', type=Path, default=DEFAULT)
    p.add_argument('--device', help='device name or hardware UUID (or its first 8+ characters)')
    p = sub.add_parser('devices'); p.add_argument('--directory', type=Path, default=DEFAULT)
    p = sub.add_parser('intervals'); p.add_argument('--directory', type=Path, default=DEFAULT)
    p.add_argument('--start', help='start timestamp (ISO-8601 or epoch s/ms)')
    p.add_argument('--end', help='end timestamp (ISO-8601 or epoch s/ms; default now)')
    p.add_argument('--hours', type=float, default=24.0, help='lookback hours when --start is omitted (default 24)')
    p.add_argument('--devices', default='all', help='comma-separated device names/UUIDs/kinds or "all" (default all)')
    p.add_argument('--no-system-ui', action='store_true', help='exclude iOS/macOS system UI overlays like Lock Screen / Control Center')
    p.add_argument('--summary', action='store_true', help='print cross-device active & overlap summary JSON instead of JSONL rows')
    p = sub.add_parser('export'); p.add_argument('database', type=Path)
    p.add_argument('--kind', type=int, choices=range(1, 16))
    p = sub.add_parser('backup'); p.add_argument('database', type=Path); p.add_argument('destination', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == 'stats':
            stats(args.directory, args.device)
        elif args.command == 'devices':
            print(json.dumps(list_all_devices(args.directory), ensure_ascii=False, indent=2))
        elif args.command == 'intervals':
            now_ms = int(time.time() * 1000)
            end_ms = _parse_timestamp_ms(args.end) if args.end else now_ms
            start_ms = _parse_timestamp_ms(args.start) if args.start else int(end_ms - args.hours * 3_600_000)
            rows = read_unified_intervals(
                args.directory,
                start_ms=start_ms,
                end_ms=end_ms,
                devices=args.devices,
                include_system_ui=not args.no_system_ui,
            )
            if args.summary:
                print(json.dumps(summarize_device_overlap(rows), ensure_ascii=False, indent=2))
            else:
                for row in rows:
                    print(json.dumps(row, ensure_ascii=False))
        elif args.command == 'export':
            export(args.database, args.kind)
        else:
            backup(args.database, args.destination)
    except (OSError, sqlite3.Error, RuntimeError, ValueError) as error:
        parser.exit(1, f'{error}\n')


if __name__ == '__main__':
    main()
