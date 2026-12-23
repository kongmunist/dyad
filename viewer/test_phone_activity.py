#!/usr/bin/env python3
"""Unit tests for synced iOS/remote Biome activity, multi-device server API, and logs.py export."""
import hashlib
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

VIEWER_DIR = Path(__file__).resolve().parent
TOOLS_DIR = VIEWER_DIR.parent / 'tools'
sys.path.insert(0, str(VIEWER_DIR))
sys.path.insert(0, str(TOOLS_DIR))

import phone_activity as pa
import server as server_module
import logs as logs_module

MAC_SCHEMA = """CREATE TABLE sessions(id INTEGER PRIMARY KEY, uuid TEXT UNIQUE NOT NULL);
CREATE TABLE contexts(id INTEGER PRIMARY KEY, json TEXT UNIQUE NOT NULL);
CREATE TABLE events(id INTEGER PRIMARY KEY, session_id INTEGER NOT NULL, seq INTEGER NOT NULL,
    epoch_ms INTEGER NOT NULL, kind INTEGER NOT NULL, pid INTEGER, context_id INTEGER,
    detail TEXT, key_code INTEGER, flags INTEGER, is_repeat INTEGER, source_ns INTEGER);
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);"""

BIOME_SCHEMA = """CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE app_usage(source_pk INTEGER PRIMARY KEY, bundle_id TEXT NOT NULL, start_ms INTEGER NOT NULL,
    end_ms INTEGER NOT NULL, duration_s REAL NOT NULL, created_ms INTEGER, tz_offset_s INTEGER,
    device_id TEXT, device_model TEXT, is_remote INTEGER NOT NULL, source_id TEXT,
    first_imported_ms INTEGER NOT NULL, updated_ms INTEGER NOT NULL);
CREATE TABLE biome_streams(id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE);
CREATE TABLE biome_entities(id INTEGER PRIMARY KEY, value TEXT NOT NULL UNIQUE);
CREATE TABLE biome_devices(id INTEGER PRIMARY KEY, device_id TEXT NOT NULL UNIQUE);
CREATE TABLE biome_extras(id INTEGER PRIMARY KEY, extra_json TEXT NOT NULL UNIQUE);
CREATE TABLE biome_events_v3(
    id INTEGER PRIMARY KEY, uid_hash BLOB NOT NULL UNIQUE,
    stream_id INTEGER NOT NULL, ts_ms INTEGER NOT NULL,
    entity_id INTEGER NOT NULL, is_starting INTEGER,
    is_remote INTEGER NOT NULL, device_fk INTEGER,
    extra_fk INTEGER, imported_ms INTEGER NOT NULL
);"""


def create_mac_db(path, dev_uuid, dev_name, start_ms, app='Ghostty', minutes=20):
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path)
    db.executescript(MAC_SCHEMA)
    db.executemany('INSERT INTO meta VALUES (?,?)', [('device_uuid', dev_uuid), ('device_name', dev_name)])
    db.execute('INSERT INTO sessions(uuid) VALUES (?)', ('mac-sess-1',))
    db.execute('INSERT INTO contexts(id,json) VALUES (1,?)', (json.dumps(dict(app=app, state='active', title='Terminal')),))
    rows = [(1, 1, start_ms, 1, 1, None)] + [
        (1, 1 + m, start_ms + m * 60_000, 5, None, 'active') for m in range(1, minutes + 1)
    ]
    db.executemany('INSERT INTO events(session_id,seq,epoch_ms,kind,context_id,detail) VALUES (?,?,?,?,?,?)', rows)
    db.commit()
    db.close()


def create_biome_db(path, events, last_sync_ms):
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path)
    db.executescript(BIOME_SCHEMA)
    db.execute('INSERT INTO meta VALUES (?,?)', ('biome_last_success_ms', str(last_sync_ms)))
    db.execute("INSERT INTO biome_streams(id, name) VALUES (1, 'App.InFocus')")
    entities, devices, extras = {}, {}, {}
    for idx, (dev_id, ts_ms, bundle_id, is_starting, extra) in enumerate(events, start=1):
        if bundle_id not in entities:
            entities[bundle_id] = len(entities) + 1
            db.execute('INSERT INTO biome_entities VALUES (?,?)', (entities[bundle_id], bundle_id))
        if dev_id not in devices:
            devices[dev_id] = len(devices) + 1
            db.execute('INSERT INTO biome_devices VALUES (?,?)', (devices[dev_id], dev_id))
        extra_fk = None
        if extra is not None:
            ej = json.dumps(extra, sort_keys=True)
            if ej not in extras:
                extras[ej] = len(extras) + 1
                db.execute('INSERT INTO biome_extras VALUES (?,?)', (extras[ej], ej))
            extra_fk = extras[ej]
        uid_hash = hashlib.sha256(f'{idx}|{dev_id}|{ts_ms}|{bundle_id}|{is_starting}'.encode()).digest()
        db.execute(
            'INSERT INTO biome_events_v3(uid_hash,stream_id,ts_ms,entity_id,is_starting,is_remote,device_fk,extra_fk,imported_ms) VALUES (?,?,?,?,?,?,?,?,?)',
            (uid_hash, 1, ts_ms, entities[bundle_id], is_starting, 1, devices[dev_id], extra_fk, last_sync_ms),
        )
    db.commit()
    db.close()


class PhoneActivityTests(unittest.TestCase):
    MAC_UUID = '8384375B-7000-5842-B791-A10A832AD499'
    IPHONE_UUID = 'A837340E-7739-485D-B693-DDF68B46B61A'
    REMOTE_MAC_UUID = '834EA3D1-B1C7-440C-950F-40D8F0798807'

    def setUp(self):
        server_module._device_cache.clear()
        server_module._first_native_cache.clear()
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.t0 = 1_797_200_000_000  # 2026-12-13 UTC
        create_mac_db(self.root / 'devices/workmac-8384375B/2026-12.sqlite', self.MAC_UUID, 'workmac', self.t0, 'Ghostty', 20)
        # iPhone activity:
        # 1) Cross-boundary session starting 5m before t0, ending 5m after t0 (overlaps Mac 5m)
        # 2) Lock Screen 10s inside Mac session
        # 3) Away-from-Mac session 25m..35m after t0 (10m remote-only)
        # Remote Mac activity: brief Chrome session at 40m..42m
        events = [
            (self.IPHONE_UUID, self.t0 - 5 * 60_000, 'com.atebits.Tweetie2', 1, {'launch_reason': 'com.apple.SpringBoard.transitionReason.homescreen', 'short_version': '12.43'}),
            (self.IPHONE_UUID, self.t0 + 5 * 60_000, 'com.atebits.Tweetie2', 0, {'short_version': '12.43'}),
            (self.IPHONE_UUID, self.t0 + 10 * 60_000, 'com.apple.SleepLockScreen', 1, {'launch_reason': 'BLSBacklight'}),
            (self.IPHONE_UUID, self.t0 + 10 * 60_000 + 10_000, 'com.apple.SleepLockScreen', 0, None),
            (self.IPHONE_UUID, self.t0 + 25 * 60_000, 'com.apple.MobileSMS', 1, {'launch_reason': 'SBFullScreenSwitcherSceneLiveContentOverlay', 'short_version': '26.0'}),
            (self.IPHONE_UUID, self.t0 + 35 * 60_000, 'com.apple.MobileSMS', 0, {'short_version': '26.0'}),
            (self.REMOTE_MAC_UUID, self.t0 + 40 * 60_000, 'com.google.Chrome', 1, None),
            (self.REMOTE_MAC_UUID, self.t0 + 42 * 60_000, 'com.google.Chrome', 0, None),
            (self.REMOTE_MAC_UUID, self.t0 + 42 * 60_000, 'com.apple.finder', 1, None),
            (self.REMOTE_MAC_UUID, self.t0 + 43 * 60_000, 'com.apple.finder', 0, None),
        ]
        create_biome_db(self.root / 'devices/workmac-8384375B/phone/screentime.sqlite', events, self.t0 + 50 * 60_000)

    def tearDown(self):
        self.temp.cleanup()

    def test_friendly_names_and_version_handling(self):
        self.assertEqual(pa.friendly_app_name('com.atebits.Tweetie2'), 'X')
        self.assertEqual(pa.friendly_app_name('com.apple.MobileSMS'), 'Messages')
        self.assertEqual(pa.friendly_app_name('com.mitchellh.ghostty'), 'Ghostty')
        self.assertEqual(pa.friendly_app_name('8.25.0'), 'Unknown App (8.25.0)')
        self.assertEqual(pa.friendly_app_name('com.acme.CoolTool.ios'), 'CoolTool')

    def test_discover_devices_infers_ios_and_remote_mac(self):
        devs = pa.discover_biome_devices(self.root)
        self.assertEqual(len(devs), 2)
        self.assertEqual(devs[0]['device_uuid'], self.IPHONE_UUID)
        self.assertEqual(devs[0]['device_name'], 'iPhone')
        self.assertEqual(devs[0]['kind'], 'ios')
        self.assertEqual(devs[1]['device_uuid'], self.REMOTE_MAC_UUID)
        self.assertEqual(devs[1]['device_name'], 'Mac (834EA3D1)')
        self.assertEqual(devs[1]['kind'], 'macos')

    def test_dashboard_default_mac_only_vs_multi_device_and_overlap(self):
        start, end, now = self.t0, self.t0 + 60 * 60_000, self.t0 + 60 * 60_000
        # Default (no devices param) preserves Mac-only totals while listing iPhone in available_devices.
        mac_only = server_module.read_dashboard(self.root, start, end, now)
        self.assertEqual({r['app']: r['milliseconds'] for r in mac_only['totals']}, {'Ghostty': 20 * 60_000})
        self.assertIsNone(mac_only['cross_device'])
        avail_names = [d['device_name'] for d in mac_only['available_devices']]
        self.assertEqual(avail_names, ['workmac', 'iPhone', 'Mac (834EA3D1)'])

        # Mac + iPhone multi-device query clips cross-boundary X session at t0 and computes exact overlap.
        both = server_module.read_dashboard(
            self.root, start, end, now,
            devices=f'{self.MAC_UUID},{self.IPHONE_UUID}',
            include_system_ui=False,
        )
        totals = {r['app']: r['milliseconds'] for r in both['totals']}
        self.assertEqual(totals, {'Ghostty': 20 * 60_000, 'Messages': 10 * 60_000, 'X': 5 * 60_000})
        cd = both['cross_device']
        self.assertEqual(cd['mac_ms'], 20 * 60_000)
        self.assertEqual(cd['remote_ms'], 15 * 60_000)
        self.assertEqual(cd['concurrent_overlap_ms'], 5 * 60_000)
        self.assertEqual(cd['remote_only_ms'], 10 * 60_000)
        self.assertEqual(cd['union_active_ms'], 30 * 60_000)

        # iPhone-only with system UI included returns Lock Screen too.
        iphone_only = server_module.read_dashboard(
            self.root, start, end, now,
            devices=self.IPHONE_UUID,
            include_system_ui=True,
        )
        iphone_totals = {r['app']: r['milliseconds'] for r in iphone_only['totals']}
        self.assertEqual(iphone_totals, {'Messages': 10 * 60_000, 'X': 5 * 60_000, 'Lock Screen': 10_000})
        self.assertEqual(iphone_only['selected_devices'], [self.IPHONE_UUID])

    def test_logs_unified_intervals_and_overlap_summary(self):
        start, end = self.t0, self.t0 + 60 * 60_000
        rows = logs_module.read_unified_intervals(self.root, start_ms=start, end_ms=end, devices='all', include_system_ui=False)
        apps_by_kind = {(r['device_kind'], r['app']) for r in rows}
        self.assertIn(('macos', 'Ghostty'), apps_by_kind)
        self.assertIn(('ios', 'X'), apps_by_kind)
        self.assertIn(('ios', 'Messages'), apps_by_kind)
        self.assertIn(('macos', 'Google Chrome'), apps_by_kind)
        self.assertNotIn(('ios', 'Lock Screen'), apps_by_kind)
        summary = logs_module.summarize_device_overlap(rows)
        self.assertEqual(summary['mac_ms'], 20 * 60_000)
        self.assertEqual(summary['remote_ms'], 18 * 60_000)
        self.assertEqual(summary['concurrent_overlap_ms'], 5 * 60_000)
        self.assertEqual(summary['union_active_ms'], 33 * 60_000)


if __name__ == '__main__':
    unittest.main()
