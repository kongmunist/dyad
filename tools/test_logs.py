import contextlib
import gzip
import io
import json
from pathlib import Path
import sqlite3
import struct
import tempfile
import unittest
from unittest import mock
import logs
from logs import backup, discover, export, stats, decode_imu


def make_db(path, device=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    with contextlib.closing(sqlite3.connect(path)) as db:
        db.executescript("""CREATE TABLE sessions(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE);
            CREATE TABLE events(id INTEGER PRIMARY KEY, session_id INTEGER, seq INTEGER, epoch_ms INTEGER, kind INTEGER);
            INSERT INTO sessions(uuid) VALUES ('s'); INSERT INTO events(session_id,seq,epoch_ms,kind) VALUES (1,1,1000,4);""")
        if device:
            db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)')
            db.executemany('INSERT INTO meta VALUES (?,?)', [('device_uuid', device[0]), ('device_name', device[1])])
        db.commit()


class LogsTests(unittest.TestCase):
    def test_cli_accepts_imu_kind_14(self):
        with mock.patch('sys.argv', ['logs.py', 'export', 'example.sqlite', '--kind', '14']), mock.patch.object(logs, 'export') as run:
            logs.main()
        run.assert_called_once_with(Path('example.sqlite'), 14)

    def test_cli_accepts_listening_kind_15(self):
        with mock.patch('sys.argv', ['logs.py', 'export', 'example.sqlite', '--kind', '15']), mock.patch.object(logs, 'export') as run:
            logs.main()
        run.assert_called_once_with(Path('example.sqlite'), 15)

    def test_imu_decoder_preserves_signed_axes_units_and_callback_offsets(self):
        data = struct.pack('<IBiii', 40000, 3, -65536, 32768, 0) + struct.pack('<IBiii', 80001, 9, 131072, -32768, 0)
        samples = decode_imu(data, 1, 2)
        self.assertEqual(samples[0], dict(offset_us=40000, sensor='accelerometer', unit='g', x=-1, y=.5, z=0))
        self.assertEqual(samples[1], dict(offset_us=80001, sensor='gyroscope', unit='deg/s', x=2, y=-.5, z=0))
        for blob, encoding, count in [(data[:-1], 1, 2), (data, 2, 2), (data, 1, 1), (struct.pack('<IBiii',0,1,0,0,0),1,1)]:
            with self.assertRaises(ValueError): decode_imu(blob, encoding, count)

    def test_imu_export_decodes_binary_chunks_and_keeps_old_records(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'imu.sqlite'
            with sqlite3.connect(path) as db:
                db.executescript('''CREATE TABLE sessions(id,uuid); CREATE TABLE contexts(id,json);
                    CREATE TABLE events(id,session_id,seq,epoch_ms,continuous_ns,kind,pid,context_id,detail,key_code,flags,is_repeat,source_ns);
                    CREATE TABLE imu_chunks(event_id,encoding,sample_count,samples);
                    INSERT INTO sessions VALUES(1,'imu-session');
                    INSERT INTO events VALUES(1,1,1,1000,1000000000,14,NULL,NULL,NULL,NULL,NULL,NULL,NULL);
                    INSERT INTO events VALUES(2,1,2,2000,2000000000,4,NULL,NULL,'pause',NULL,NULL,NULL,NULL);''')
                db.execute('INSERT INTO imu_chunks VALUES(1,1,1,?)', (struct.pack('<IBiii',1234,3,0,0,-65536),))
            output = io.StringIO()
            with contextlib.redirect_stdout(output): export(path)
            rows = [json.loads(line) for line in output.getvalue().splitlines()]
            self.assertEqual(rows[0]['imu'][0]['z'], -1)
            self.assertEqual(rows[0]['imu'][0]['offset_us'], 1234)
            self.assertNotIn('imu', rows[1])
            self.assertEqual(rows[1]['detail'], 'pause')

    def test_discovery_reads_every_device_folder_legacy_import_and_filters_by_device(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            artemis = ('220EA510-57B3-51C8-9A72-2E0C1CC0B213', 'artemis')
            make_db(root / 'devices/artemis-220EA510/2026-10.sqlite', artemis)
            make_db(root / 'devices/work-mac-0F1E2D3C/2026-10.sqlite', ('0F1E2D3C-0000-0000-0000-000000000000', 'work-mac'))
            make_db(root / 'legacy-import/2023-01.sqlite')
            (root / 'legacy-import/device.json').write_text(json.dumps(dict(device_uuid=artemis[0], device_name='artemis')))
            make_db(root / '2026-08.sqlite')  # pre-device flat layout stays readable
            found = {str(item['path'].relative_to(root)): (item['source'], item['device_name']) for item in discover(root)}
            self.assertEqual(found, {'devices/artemis-220EA510/2026-10.sqlite': ('native', 'artemis'),
                                     'devices/work-mac-0F1E2D3C/2026-10.sqlite': ('native', 'work-mac'),
                                     'legacy-import/2023-01.sqlite': ('legacy', 'artemis'),
                                     '2026-08.sqlite': ('native', None)})
            for device in ('artemis', '220ea510'):
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    stats(root, device)
                rows = [json.loads(line) for line in output.getvalue().splitlines()]
                self.assertEqual(sorted(row['file'] for row in rows),
                                 ['devices/artemis-220EA510/2026-10.sqlite', 'legacy-import/2023-01.sqlite'])
                self.assertEqual({row['device_uuid'] for row in rows}, {artemis[0]})
            legacy = discover(root / 'legacy-import')
            self.assertEqual([(item['source'], item['device_name']) for item in legacy], [('legacy', 'artemis')])

    def test_backup_includes_live_wal_and_refuses_overwrite(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / '2026-09.sqlite'
            with sqlite3.connect(path) as writer:
                writer.execute('PRAGMA journal_mode=WAL')
                writer.execute('PRAGMA wal_autocheckpoint=0')
                writer.execute('CREATE TABLE example(value TEXT)')
                writer.execute('INSERT INTO example VALUES (?)', ('comma, newline\n雪',))
                writer.commit()
                self.assertTrue(Path(str(path) + '-wal').exists())
                with contextlib.redirect_stdout(io.StringIO()):
                    archived = backup(path, root / 'archives')
                restored = root / 'restored.sqlite'
                with gzip.open(archived, 'rb') as source:
                    restored.write_bytes(source.read())
                with sqlite3.connect(restored) as db:
                    self.assertEqual(db.execute('SELECT value FROM example').fetchone()[0], 'comma, newline\n雪')
                    self.assertEqual(db.execute('PRAGMA quick_check').fetchone()[0], 'ok')
                with self.assertRaises(FileExistsError):
                    backup(path, root / 'archives')
                self.assertTrue(path.exists())

    def test_export_preserves_metadata_and_large_timestamps(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / '2026-09.sqlite'
            with sqlite3.connect(path) as db:
                db.executescript('''
                CREATE TABLE sessions(id, uuid);
                CREATE TABLE contexts(id, json);
                CREATE TABLE events(id, session_id, seq, epoch_ms, continuous_ns, kind, pid,
                   context_id, detail, key_code, flags, is_repeat, source_ns);
                INSERT INTO sessions VALUES (1,'session');
                ''')
                db.execute('INSERT INTO contexts VALUES (?,?)', (1, json.dumps({'title': 'comma,\n雪'})))
                db.execute('INSERT INTO events VALUES (1,1,1,1788220800123,123456789012345,1,42,1,NULL,NULL,NULL,NULL,NULL)')
                db.commit()
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                export(path)
            record = json.loads(output.getvalue())
            self.assertEqual(record['context']['title'], 'comma,\n雪')
            self.assertEqual(record['epoch_ms'], 1788220800123)

    def test_mouse_export_includes_coordinates_buttons_and_native_time(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'mouse.sqlite'
            with sqlite3.connect(path) as db:
                db.executescript("""
                CREATE TABLE sessions(id,uuid);
                CREATE TABLE contexts(id,json);
                CREATE TABLE events(id,session_id,seq,epoch_ms,continuous_ns,kind,pid,context_id,detail,key_code,flags,is_repeat,source_ns);
                CREATE TABLE mouse_events(event_id,x,y,event_type,button,click_count,observations);
                INSERT INTO sessions VALUES(1,'mouse-session');
                INSERT INTO events VALUES(1,1,1,1788220800123,123456789012345,11,42,NULL,NULL,NULL,0,NULL,123456789012300);
                INSERT INTO mouse_events VALUES(1,-120.25,340.5,3,1,2,1);
                """)
            output=io.StringIO()
            with contextlib.redirect_stdout(output): export(path,11)
            row=json.loads(output.getvalue())
            self.assertEqual((row['mouse_x'],row['mouse_y']),(-120.25,340.5))
            self.assertEqual(row['mouse_button'],1)
            self.assertEqual(row['mouse_click_count'],2)
            self.assertEqual(row['source_ns'],123456789012300)


if __name__ == '__main__':
    unittest.main()
