import importlib.util
import json
import sqlite3
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch
import urllib.request
import urllib.error

spec = importlib.util.spec_from_file_location('dyad_viewer', Path(__file__).with_name('server.py'))
server_module = importlib.util.module_from_spec(spec); spec.loader.exec_module(server_module)
segments_from_events = server_module.segments_from_events
coalesce_app_segments = server_module.coalesce_app_segments
usage_breakdown = server_module.usage_breakdown


def event(seq, ms, kind=5, context=None, detail=None, session='a'):
    return dict(seq=seq, epoch_ms=ms, kind=kind, context=context, detail=detail, session=session)


SCHEMA = """CREATE TABLE sessions(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE);
    CREATE TABLE contexts(id INTEGER PRIMARY KEY, digest BLOB, json TEXT NOT NULL);
    CREATE TABLE events(id INTEGER PRIMARY KEY, session_id INTEGER NOT NULL, seq INTEGER NOT NULL, epoch_ms INTEGER NOT NULL,
        continuous_ns INTEGER NOT NULL DEFAULT 0, kind INTEGER NOT NULL, pid INTEGER, context_id INTEGER, detail TEXT,
        key_code INTEGER, flags INTEGER, is_repeat INTEGER, source_ns INTEGER, UNIQUE(session_id, seq));
    CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY, x REAL NOT NULL, y REAL NOT NULL, event_type INTEGER NOT NULL,
        button INTEGER, click_count INTEGER, observations INTEGER NOT NULL);"""


def device_db(path, session, app, start, minutes, device=None, keys=()):
    """One app active for `minutes` with minute heartbeats, plus key events at given times."""
    import sqlite3
    path.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(path)
    db.executescript(SCHEMA)
    if device:
        db.execute('CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)')
        db.executemany('INSERT INTO meta VALUES (?,?)', [('device_uuid', device[0]), ('device_name', device[1])])
    db.execute('INSERT INTO sessions(uuid) VALUES (?)', (session,))
    db.execute('INSERT INTO contexts(id,json) VALUES (1,?)', (json.dumps(dict(app=app, state='active')),))
    rows = [(1, 1, start, 1, 1, None)] + [(1, 1 + m, start + m * 60_000, 5, None, 'active') for m in range(1, minutes + 1)]
    db.executemany('INSERT INTO events(session_id,seq,epoch_ms,kind,context_id,detail) VALUES (?,?,?,?,?,?)', rows)
    db.executemany('INSERT INTO events(session_id,seq,epoch_ms,kind,key_code,is_repeat,source_ns) VALUES (1,?,?,2,0,0,?)',
                   [(10_000 + i, t, t * 1_000_000) for i, t in enumerate(keys)])
    db.commit(); db.close()


class DeviceLayoutTests(unittest.TestCase):
    ARTEMIS = ('220EA510-57B3-51C8-9A72-2E0C1CC0B213', 'artemis')
    WORK_MAC = ('0F1E2D3C-0000-0000-0000-000000000000', 'work-mac')

    def setUp(self):
        server_module._device_cache.clear(); server_module._first_native_cache.clear()
        self.temp = tempfile.TemporaryDirectory(); self.root = Path(self.temp.name)
        self.t0 = 1_791_000_000_000  # 2026-10-03 UTC
        device_db(self.root / 'devices/artemis-220EA510/2026-10.sqlite', 'native-a', 'Editor', self.t0, 10, self.ARTEMIS,
                  keys=[self.t0 + 60_000])
        device_db(self.root / 'devices/work-mac-0F1E2D3C/2026-10.sqlite', 'native-v', 'Mail', self.t0, 5, self.WORK_MAC,
                  keys=[self.t0 + 60_000, self.t0 + 120_000])
        # The legacy logger ran in parallel: its rows from t0 onwards duplicate the recorder.
        device_db(self.root / 'legacy-import/2026-10.sqlite', 'legacy', 'LegacyEditor', self.t0 - 20 * 60_000, 30,
                  keys=[self.t0 - 60_000, self.t0 + 180_000])
        (self.root / 'legacy-import/device.json').write_text(json.dumps(dict(device_uuid=self.ARTEMIS[0], device_name='artemis')))

    def tearDown(self):
        self.temp.cleanup()

    def totals(self, result):
        return {row['app']: row['milliseconds'] for row in result['totals']}

    def test_reads_every_device_and_legacy_import_only_before_native_data(self):
        result = server_module.read_dashboard(self.root, self.t0 - 30 * 60_000, self.t0 + 30 * 60_000, self.t0 + 40 * 60_000)
        self.assertEqual(self.totals(result), {'Editor': 600_000, 'Mail': 300_000, 'LegacyEditor': 1_200_000})
        self.assertEqual(result['errors'], [])
        self.assertEqual(result['devices'], [dict(device_uuid=self.ARTEMIS[0], device_name='artemis'),
                                             dict(device_uuid=self.WORK_MAC[0], device_name='work-mac')])
        files = [str(path.relative_to(self.root)) for path, _ in server_module.database_files(self.root, self.t0, self.t0 + 1)]
        self.assertEqual(sorted(files), ['devices/artemis-220EA510/2026-10.sqlite', 'devices/work-mac-0F1E2D3C/2026-10.sqlite',
                                         'legacy-import/2026-10.sqlite'])

    def test_device_filter_by_name_or_uuid(self):
        start, end, now = self.t0 - 30 * 60_000, self.t0 + 30 * 60_000, self.t0 + 40 * 60_000
        self.assertEqual(self.totals(server_module.read_dashboard(self.root, start, end, now, 'work-mac')), {'Mail': 300_000})
        self.assertEqual(self.totals(server_module.read_dashboard(self.root, start, end, now, '220ea510')),
                         {'Editor': 600_000, 'LegacyEditor': 1_200_000})
        self.assertEqual(server_module.read_input_activity(self.root, start, end)['totals']['keys'], 4,
                         'both devices plus the legacy key before the cutoff, not the duplicate after it')
        self.assertEqual(server_module.read_input_activity(self.root, start, end, device='work-mac')['totals']['keys'], 2)
        metrics = server_module.read_timing_metrics(self.root, start, end, device='artemis')
        self.assertEqual(metrics['errors'], [])

    def test_event_driven_listening_survives_busy_metadata_and_carries_prior_state(self):
        path = self.root / 'devices/artemis-220EA510/2026-10.sqlite'
        db = sqlite3.connect(path)
        db.execute('CREATE INDEX events_listening_time ON events(epoch_ms) WHERE kind=15')
        signals = [dict(audio=dict(name='Headphones', noise_control=dict(mode='anc'))),
                   dict(audio_activity=dict(process_status='ok', processes=[dict(running_input=True)])),
                   dict(spotify=dict(state='playing', track='Song'))]
        for index, signal in enumerate(signals):
            db.execute('INSERT INTO events(session_id,seq,epoch_ms,kind,detail) VALUES (1,?,?,15,?)',
                       (20_000 + index, self.t0, json.dumps(signal)))
        for index in range(300):
            db.execute('INSERT INTO events(session_id,seq,epoch_ms,kind,detail) VALUES (1,?,?,6,?)',
                       (30_000 + index, self.t0 + 20 * 60_000 + index * 1000, '{}'))
        db.execute('INSERT INTO events(session_id,seq,epoch_ms,kind,detail) VALUES (1,40000,?,15,?)',
                   (self.t0 + 31 * 60_000, json.dumps(dict(audio=dict(name='Future device')))))
        db.commit(); db.close()
        result = server_module.read_dashboard(self.root, self.t0 + 20 * 60_000, self.t0 + 30 * 60_000, device='artemis')
        self.assertEqual(result['errors'], [])
        self.assertEqual(len(result['metadata']), 180)
        self.assertEqual(len(result['listening']), 3)
        self.assertTrue(next(item['data']['audio_activity']['processes'][0]['running_input'] for item in result['listening'] if 'audio_activity' in item['data']))
        self.assertEqual(next(item['data']['audio']['name'] for item in result['listening'] if 'audio' in item['data']), 'Headphones')
        self.assertTrue(all(item['epoch_ms'] == self.t0 for item in result['listening']))

    def test_pre_device_flat_layout_is_still_read(self):
        device_db(self.root / '2026-09.sqlite', 'flat', 'OldApp', self.t0 - 3 * 86_400_000, 5)
        result = server_module.read_dashboard(self.root, self.t0 - 3 * 86_400_000 - 60_000, self.t0 - 3 * 86_400_000 + 600_000, self.t0)
        self.assertEqual(self.totals(result), {'OldApp': 300_000})


class TimelineTests(unittest.TestCase):
    def test_repeated_usage_preserves_totals_and_app_specific_keyword_filtering(self):
        segments = [dict(start=0, end=10, context=dict(app='Browser', document='https://www.example.com/page', title='Memory Browser')),
                    dict(start=10, end=30, context=dict(app='Editor', document='https://www.example.com/page', title='Memory Browser')),
                    dict(start=30, end=60, context=dict(app='Browser', document='http://[', title='Memory Browser')),
                    dict(start=60, end=100, context=dict(app='Browser', document='https://www.example.com/page', title='Memory Browser'))]
        result = usage_breakdown(segments)
        self.assertEqual(result['websites'], [dict(name='example.com', milliseconds=70)])
        self.assertEqual({row['name']: row['milliseconds'] for row in result['keywords']}, {'memory': 100, 'browser': 20})

    def test_usage_cache_does_not_leak_home_or_summaries_between_requests(self):
        segments = [dict(start=0, end=100, context=dict(app='Editor', document='file:///first/project%20notes.md', title='Memory notes'))] * 3
        with patch.object(server_module.Path, 'home', return_value=Path('/first')):
            first = usage_breakdown(segments)
        with patch.object(server_module.Path, 'home', return_value=Path('/second')):
            second = usage_breakdown(segments[:1])
        self.assertEqual(first['paths'], [dict(name='~/project notes.md', milliseconds=300)])
        self.assertEqual(second['paths'], [dict(name='/first/project notes.md', milliseconds=100)])
        self.assertEqual(usage_breakdown([]), dict(websites=[], paths=[], keywords=[]))

    def test_usage_breakdown_uses_observed_documents_and_title_words(self):
        segments=[dict(start=0,end=1000,context=dict(app='Browser',document='https://www.example.com/page',title='Reading about memory')),
                  dict(start=1000,end=1500,context=dict(app='Browser',document='https://example.com/other',title='Memory notes')),
                  dict(start=1500,end=2000,context=dict(app='Editor',document='file:///tmp/project%20notes.md',title='Project notes'))]
        result=usage_breakdown(segments)
        self.assertEqual(result['websites'][0],dict(name='example.com',milliseconds=1500))
        self.assertEqual(result['paths'][0],dict(name='/tmp/project notes.md',milliseconds=500))
        self.assertEqual(result['keywords'][0],dict(name='memory',milliseconds=1500))

    def test_app_coalescing_preserves_gaps_and_recent_window_details(self):
        a = dict(app='Browser', title='First', state='active')
        b = dict(app='Browser', title='Second', state='active')
        rows = [dict(start=0, end=100, context=a, session='one', provisional=False, inferred_from_input=False),
                dict(start=100, end=200, context=b, session='one', provisional=False, inferred_from_input=False),
                dict(start=210, end=300, context=b, session='one', provisional=False, inferred_from_input=False)]
        grouped = coalesce_app_segments(rows)
        self.assertEqual([(row['start'], row['end']) for row in grouped], [(0, 200), (210, 300)])
        self.assertEqual(grouped[0]['observations'], 2)
        self.assertEqual(grouped[0]['context']['title'], 'Second')

    def test_idle_stops_usage_and_same_app_resumes_after_input(self):
        active = dict(app='Editor', state='active')
        idle = dict(app='Editor', state='idle')
        events = [event(1, 0, 1, active)]
        events += [event(i + 1, i * 60000) for i in range(1, 10)]
        events += [event(11, 600000, 1, idle), event(12, 660000),
                   event(13, 720000, 1, active), event(14, 780000)]
        segments = segments_from_events(events, 0, 800000, 800000)
        self.assertEqual([(s['start'], s['end']) for s in segments],
                         [(0, 600000), (720000, 780000), (780000, 800000)])
        self.assertEqual(sum(s['end'] - s['start'] for s in segments), 680000)
        self.assertTrue(all(s['context']['state'] == 'active' for s in segments))

    def test_idle_has_no_live_tail_or_usage_when_range_starts_idle(self):
        idle = dict(app='Browser', state='idle')
        events = [event(1, 0, 1, idle), event(2, 60000), event(3, 120000)]
        self.assertEqual(segments_from_events(events, 30000, 150000, 150000), [])

    def test_recorded_input_restores_false_idle_but_not_sleep(self):
        idle = dict(app='Browser', title='OpenFront', state='idle')
        events = [event(1, 0, 1, idle)]
        events += [event(i + 1, i * 60000) for i in range(1, 10)]
        events += [event(11, 600000, 4, detail='sleep'), event(12, 900000)]
        segments = segments_from_events(events, 0, 900000, 900000, [100000, 280000, 700000])
        self.assertEqual(segments[0]['start'], 100000)
        self.assertEqual(segments[-1]['end'], 600000)
        self.assertTrue(all(s['inferred_from_input'] for s in segments))

    def test_other_inactive_states_do_not_count_even_with_an_app(self):
        for state in ('paused', 'sleeping', 'locked', 'secure_input'):
            with self.subTest(state=state):
                events = [event(1, 0, 1, dict(app='Editor', state=state)), event(2, 60000)]
                self.assertEqual(segments_from_events(events, 0, 70000, 70000), [])

    def test_heartbeat_extends_unchanged_window_without_fabricating_gap(self):
        context = dict(app='Editor', state='active')
        events = [event(1, 1000, 1, context), event(2, 61000), event(3, 121000), event(4, 500000)]
        segments = segments_from_events(events, 0, 600000, 700000)
        self.assertEqual([(s['start'], s['end']) for s in segments], [(1000, 121000)])

    def test_stop_and_restart_do_not_bridge_sessions(self):
        context = dict(app='Editor', state='active')
        events = [event(1, 1000, 1, context), event(2, 5000, 4, detail='stop'), event(1, 20000, 1, context, session='b')]
        segments = segments_from_events(events, 0, 30000, 25000)
        self.assertEqual([(s['start'], s['end']) for s in segments], [(1000, 5000), (20000, 25000)])
        self.assertTrue(segments[-1]['provisional'])

    def test_clock_reversal_and_loss_do_not_create_negative_or_long_intervals(self):
        context = dict(app='Browser', state='active')
        events = [event(1, 20000, 1, context), event(2, 10000), event(3, 15000, 4, detail='ingress_dropped:5'), event(4, 25000)]
        result = segments_from_events(events, 0, 30000, 30000)
        self.assertTrue(all(s['end'] > s['start'] for s in result))
        self.assertEqual(result[-1]['end'], 15000)

    def test_http_requires_token_and_blocks_foreign_host_and_origin(self):
        with tempfile.TemporaryDirectory() as temp:
            server = server_module.Server(('127.0.0.1', 0), Path(temp), 'secret')
            thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
            base = f'http://127.0.0.1:{server.server_address[1]}'
            try:
                with self.assertRaises(urllib.error.HTTPError) as error:
                    urllib.request.urlopen(base+'/api/timeline')
                self.assertEqual(error.exception.code, 401)
                request=urllib.request.Request(base+'/api/timeline', headers={'Authorization':'Bearer secret'})
                with urllib.request.urlopen(request) as response:
                    self.assertEqual(json.load(response)['segments'], [])
                for header in [{'Host':'evil.example'}, {'Origin':'https://evil.example'}]:
                    request=urllib.request.Request(base+'/api/timeline', headers={'Authorization':'Bearer secret', **header})
                    with self.assertRaises(urllib.error.HTTPError) as error:
                        urllib.request.urlopen(request)
                    self.assertEqual(error.exception.code, 403)
                for endpoint in ('/api/input',):
                    with self.assertRaises(urllib.error.HTTPError) as denied:
                        urllib.request.urlopen(base+endpoint)
                    self.assertEqual(denied.exception.code,401)
                    request=urllib.request.Request(base+endpoint,headers={'Authorization':'Bearer secret'})
                    with urllib.request.urlopen(request) as response:
                        self.assertEqual(json.load(response)['totals']['clicks'],0)
                    request=urllib.request.Request(base+endpoint+'?start=0&end=2592000000',headers={'Authorization':'Bearer secret'})
                    with urllib.request.urlopen(request) as response:
                        self.assertEqual(json.load(response)['bucket_ms'],10800000)
                    request=urllib.request.Request(base+endpoint+'?start=0&end=8035200001',headers={'Authorization':'Bearer secret'})
                    with self.assertRaises(urllib.error.HTTPError) as invalid:
                        urllib.request.urlopen(request)
                    self.assertEqual(invalid.exception.code,400)
                with urllib.request.urlopen(base+'/') as response:
                    self.assertIn(b'Dyad', response.read())
                with urllib.request.urlopen(base+'/shell.css') as response:
                    self.assertIn(b'.app-shell', response.read())
                with self.assertRaises(urllib.error.HTTPError) as denied:
                    urllib.request.urlopen(base+'/api/metrics?start=0&end=86400000')
                self.assertEqual(denied.exception.code, 401)
                request=urllib.request.Request(base+'/api/metrics?start=0&end=86400000',headers={'Authorization':'Bearer secret'})
                with urllib.request.urlopen(request) as response:
                    self.assertEqual(len(json.load(response)['series']['mouse_speed']),288)
                request=urllib.request.Request(base+'/api/metrics?start=0&end=604800000',headers={'Authorization':'Bearer secret'})
                with urllib.request.urlopen(request) as response:
                    metrics=json.load(response)
                    self.assertEqual(metrics['bucket_ms'],3600000)
                    self.assertEqual(len(metrics['series']['mouse_speed']),168)
            finally:
                server.shutdown();server.server_close()



class InputActivityTests(unittest.TestCase):
    def test_multi_day_timing_overlays_local_clock_and_averages_days_equally(self):
        import datetime as dt
        import sqlite3
        first=int(dt.datetime(2026,9,22,7).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            db=sqlite3.connect(Path(temp)/'2026-09.sqlite')
            db.executescript('''CREATE TABLE events(id INTEGER PRIMARY KEY,session_id INTEGER,epoch_ms INTEGER,source_ns INTEGER,kind INTEGER,is_repeat INTEGER);
                CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY,x REAL,y REAL,button INTEGER,click_count INTEGER);''')
            for ident,day,offset,x in [(1,0,0,0),(2,0,100,10),(3,1,0,0),(4,1,100,30)]:
                stamp=first+day*86400000+3600000+offset
                db.execute('INSERT INTO events VALUES (?,1,?,?,10,0)',(ident,stamp,stamp*1000000))
                db.execute('INSERT INTO mouse_events VALUES (?,?,0,0,NULL)',(ident,x))
            db.commit();db.close()
            result=server_module.read_timing_metrics(Path(temp),first,first+2*86400000,
                                                      overlay_days=True,day_start_minutes=420)
            self.assertEqual(result['bucket_ms'],900000)
            self.assertEqual(len(result['series']['mouse_speed']),96)
            hour=result['series']['mouse_speed'][4]
            self.assertEqual((hour['start'],hour['count'],hour['days']),(3600000,2,2))
            self.assertAlmostEqual(hour['mean'],200)
            self.assertAlmostEqual(hour['sd'],141.421356,places=4)
            self.assertEqual([day['series'][4]['mean'] for day in result['daily_series']['mouse_speed']],[100,300])
            cache=server_module.TimingDayCache(Path(temp))
            first_load=cache.read(Path(temp),first,first+2*86400000+180000,True,420)
            cached_load=server_module.TimingDayCache(Path(temp)).read(
                Path(temp),first,first+2*86400000+180000,True,420)
            self.assertEqual(first_load['series'],cached_load['series'])
            self.assertEqual(first_load['daily_series'],cached_load['daily_series'])
            self.assertTrue((Path(temp)/'runtime'/'timing-day-cache-v5.json').exists())

    def test_partial_day_cache_miss_scans_only_missing_days(self):
        import datetime as dt
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);cache=server_module.TimingDayCache(root)
            first=cache.bounds(dt.date(2026,9,1),420)[0]
            two_days=cache.bounds(dt.date(2026,9,2),420)[1]+180000
            three_days=cache.bounds(dt.date(2026,9,3),420)[1]+180000
            cache.read(root,first,two_days,True,420)
            with patch.object(server_module,'read_timing_metrics',wraps=server_module.read_timing_metrics) as scan:
                extended=cache.read(root,first,three_days,True,420)
            self.assertTrue(scan.call_args_list)
            self.assertTrue(all(call.args[1]>=cache.bounds(dt.date(2026,9,3),420)[0]-2000 for call in scan.call_args_list))
            fresh=server_module.read_timing_metrics(root,first,three_days,True,True,420)
            self.assertEqual(extended,fresh)

    def test_game_mouse_filter_recomputes_totals_maps_and_speed_without_hiding_keys(self):
        import datetime as dt
        import sqlite3
        start=int(dt.datetime(2026,9,22,7,tzinfo=dt.timezone.utc).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            db=sqlite3.connect(Path(temp)/'2026-09.sqlite')
            db.executescript('''CREATE TABLE contexts(id INTEGER PRIMARY KEY,json TEXT);
                CREATE TABLE events(id INTEGER PRIMARY KEY,session_id INTEGER,seq INTEGER,epoch_ms INTEGER,
                    source_ns INTEGER,kind INTEGER,context_id INTEGER,detail TEXT,key_code INTEGER,flags INTEGER,is_repeat INTEGER);
                CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY,x REAL,y REAL,button INTEGER,event_type INTEGER,click_count INTEGER,observations INTEGER);''')
            contexts=[dict(app='Google Chrome',bundleID='com.google.Chrome',title='Jstris - Google Chrome'),
                      dict(app='Google Chrome',bundleID='com.google.Chrome',title='Watching OpenFront.io on YouTube',document='https://openfront.io/'),
                      dict(app='Big Walk',bundleID='com.panic.bigwalk',title=None),
                      dict(app='Google Chrome',bundleID='com.google.Chrome',title='OpenFront (ALPHA) - Google Chrome'),
                      dict(app='Google Chrome',bundleID='com.google.Chrome',title='Notes - Google Chrome',document='https://jstris.jezevec10.com/')]
            for ident,context in enumerate(contexts,1):
                db.execute('INSERT INTO contexts VALUES (?,?)',(ident,json.dumps(context)))
            kinds={1:(1,1),2:(10,None),3:(11,None),4:(2,None),5:(1,2),6:(10,None),7:(11,None),
                   8:(1,3),9:(10,None),10:(11,None),11:(1,4),12:(10,None),13:(11,None),
                   14:(1,5),15:(10,None),16:(11,None),17:(10,None)}
            for seq,(kind,context) in kinds.items():
                db.execute('INSERT INTO events VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                           (seq,1,seq,start+seq*50,seq*50_000_000,kind,context,None,0,0,0))
                if kind in (10,11):
                    db.execute('INSERT INTO mouse_events VALUES (?,?,?,?,?,?,?)',
                               (seq,float(seq*10),0,0,5 if kind==10 else 1,1,1))
            db.commit();db.close()
            directory=Path(temp)
            filtered=server_module.read_input_activity(directory,start,start+2000)
            raw=server_module.read_input_activity(directory,start,start+2000,False)
            self.assertEqual((filtered['totals']['clicks'],filtered['totals']['moves'],filtered['totals']['keys']),(2,3,1))
            self.assertEqual((raw['totals']['clicks'],raw['totals']['moves'],raw['totals']['keys']),(5,6,1))
            self.assertEqual(sum(cell['clicks'] for cell in filtered['cells']),2)
            self.assertEqual(sum(cell['moves'] for cell in filtered['cells']),3)
            self.assertEqual(sum(row['kind']==11 for row in filtered['recent']),2)
            filtered_metrics=server_module.read_timing_metrics(directory,start,start+2000)
            raw_metrics=server_module.read_timing_metrics(directory,start,start+2000,False)
            self.assertEqual(filtered_metrics['series']['mouse_speed'][0]['count'],1)
            self.assertGreater(raw_metrics['series']['mouse_speed'][0]['count'],1)

    def make_db(self, directory, name='2026-09', mouse=True):
        import sqlite3
        db=sqlite3.connect(Path(directory)/(name+'.sqlite'))
        db.executescript('''CREATE TABLE events(id INTEGER PRIMARY KEY,session_id INTEGER,epoch_ms INTEGER,kind INTEGER,key_code INTEGER,flags INTEGER,is_repeat INTEGER);
            CREATE INDEX events_time ON events(epoch_ms);''')
        if mouse:
            db.execute('CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY,x REAL,y REAL,button INTEGER,event_type INTEGER,observations INTEGER)')
        return db

    def test_counts_half_open_range_negative_coordinates_and_drag_coalescing(self):
        import datetime as dt
        start=int(dt.datetime(2026,9,11,tzinfo=dt.timezone.utc).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            db=self.make_db(temp)
            for ident,stamp,kind,code,repeat in [(1,start-1,2,0,0),(2,start,2,0,0),(3,start+1,2,0,1),(4,start+2,3,56,0),(5,start+3,11,None,0),(6,start+4,12,None,0),(7,start+5,10,None,0),(8,start+50,10,None,0),(9,start+300000,2,1,0)]:
                db.execute('INSERT INTO events VALUES (?,1,?,?,?,?,?)',(ident,stamp,kind,code,0,repeat))
            for ident,x,y,button,event_type,observations in [(5,-1.5,2,0,1,1),(6,-1.5,2,0,2,1),(7,-20,5,None,5,4),(8,-30,6,0,6,3)]:
                db.execute('INSERT INTO mouse_events VALUES (?,?,?,?,?,?)',(ident,x,y,button,event_type,observations))
            db.commit();db.close()
            data=server_module.read_input_activity(Path(temp),start,start+300000)
            self.assertEqual(data['totals'],dict(keys=2,key_releases=0,repeats=1,modifiers=1,clicks=1,releases=1,moves=2,drags=1,observations=7,scrolls=0))
            self.assertEqual(data['keys'],[dict(code=0,count=2)])
            self.assertEqual(data['cells'],[dict(x=-64,y=0,clicks=1,moves=2)])
            self.assertEqual(len(data['paths']),1)
            self.assertTrue(data['paths'][0][-1])
            self.assertEqual(data['bins'][0]['clicks'],1)
            self.assertEqual(len(data['recent']),4)

    def test_key_releases_keep_native_timing_and_do_not_count_as_presses(self):
        import datetime as dt
        start=int(dt.datetime(2026,9,11,tzinfo=dt.timezone.utc).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            db=self.make_db(temp,mouse=False)
            db.execute('ALTER TABLE events ADD COLUMN source_ns INTEGER')
            db.execute('ALTER TABLE events ADD COLUMN detail TEXT')
            db.execute('INSERT INTO events VALUES (1,1,?,2,0,0,0,100,NULL)',(start,))
            db.execute('INSERT INTO events VALUES (2,1,?,16,0,0,0,350,?)',
                       (start+1,json.dumps(dict(hold_ns=250,pairing_status='paired',keyboard_type=40))))
            db.commit();db.close()
            data=server_module.read_input_activity(Path(temp),start,start+300000)
            self.assertEqual(data['totals']['keys'],1)
            self.assertEqual(data['totals']['key_releases'],1)
            self.assertEqual(data['bins'][0]['keys'],1)
            self.assertEqual(data['keys'],[dict(code=0,count=1)])
            self.assertEqual([r['kind'] for r in data['recent']],[16,2])
            self.assertEqual(data['recent'][0]['source_ns'],350)
            self.assertEqual(data['recent'][0]['event_details']['hold_ns'],250)

    def test_old_database_and_month_boundary_totals_are_not_truncated(self):
        import datetime as dt
        boundary=int(dt.datetime(2026,10,1,tzinfo=dt.timezone.utc).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            for name,base in [('2026-09',boundary-1000),('2026-10',boundary)]:
                db=self.make_db(temp,name,mouse=False)
                db.executemany('INSERT INTO events VALUES (?,1,?,2,0,0,0)',[(i+1,base+i) for i in range(200)])
                db.commit();db.close()
            data=server_module.read_input_activity(Path(temp),boundary-1000,boundary+1000)
            self.assertEqual(data['totals']['keys'],400)
            self.assertEqual(sum(b['keys'] for b in data['bins']),400)
            self.assertEqual(len(data['recent']),150)
            self.assertEqual(data['recent'][0]['timestamp'],boundary+199)
            self.assertEqual(data['errors'],[])
            self.assertEqual(data['cells'],[])

    def test_paths_do_not_connect_sessions_or_long_gaps(self):
        import datetime as dt
        start=int(dt.datetime(2026,9,11,tzinfo=dt.timezone.utc).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            db=self.make_db(temp)
            for i,session,offset in [(1,1,0),(2,1,50),(3,1,1000),(4,2,1050)]:
                db.execute('INSERT INTO events VALUES (?,?,?,10,NULL,0,0)',(i,session,start+offset))
                db.execute('INSERT INTO mouse_events VALUES (?,?,0,NULL,5,1)',(i,i*10))
            db.commit();db.close()
            data=server_module.read_input_activity(Path(temp),start,start+2000)
            self.assertEqual(len(data['paths']),1)
            self.assertEqual(data['totals']['moves'],4)

    def test_daily_profiles_preserve_repeated_dst_hour(self):
        import datetime as dt
        import time
        from zoneinfo import ZoneInfo
        zone=ZoneInfo('America/Los_Angeles')
        with patch.dict('os.environ', {'TZ':'America/Los_Angeles'}):
            time.tzset()
            try:
                with tempfile.TemporaryDirectory() as temp:
                    root=Path(temp);db=sqlite3.connect(root/'2026-11.sqlite');db.executescript(SCHEMA)
                    db.execute("INSERT INTO sessions VALUES(1,'dst')")
                    for fold in (0,1):
                        stamp=int(dt.datetime(2026,11,1,1,tzinfo=zone,fold=fold).timestamp()*1000)
                        for i in (0,1):
                            ident=fold*2+i+1; epoch=stamp+i*50
                            db.execute('INSERT INTO events(id,session_id,seq,epoch_ms,kind,source_ns) VALUES(?,1,?,?,10,?)',(ident,ident,epoch,epoch*1000000))
                            db.execute('INSERT INTO mouse_events VALUES(?,?,0,5,0,1,1)',(ident,i*10))
                    db.commit();db.close()
                    first,end=server_module.TimingDayCache.bounds(dt.date(2026,10,31),420)
                    self.assertEqual(end-first,25*3600000)
                    result=server_module.read_timing_metrics(root,first,end,overlay_days=True)
                    rows=result['daily_series']['mouse_speed'][0]['series']
                    self.assertEqual(len(rows),100)
                    populated=[row for row in rows if row['count']]
                    self.assertEqual(len(populated),2)
                    self.assertEqual(populated[1]['start']-populated[0]['start'],3600000)
            finally:
                # patch.dict restores the environment after this block; use the
                # test cleanup to restore libc's timezone on failures as well.
                self.addCleanup(time.tzset)
        time.tzset()

    def test_movement_pace_bouts_holds_and_scroll_are_separate(self):
        import datetime as dt
        start=int(dt.datetime(2026,10,12,7).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp); db=sqlite3.connect(root/'2026-10.sqlite')
            db.executescript(SCHEMA + 'ALTER TABLE mouse_events ADD COLUMN scroll_dx INTEGER; ALTER TABLE mouse_events ADD COLUMN scroll_dy INTEGER;')
            db.execute("INSERT INTO sessions VALUES(1,'synthetic')")
            samples=[(0,10,0,5,None,None),(50,10,10,5,None,None),(100,10,30,5,None,None),
                     (150,10,30,22,20,None),(200,10,30,22,30,None),(250,10,30,22,40,None),
                     (300,2,None,None,None,None),(400,2,None,None,None,None),
                     (450,16,None,None,None,'{"hold_ns":125000000}'),
                     (500,11,30,1,None,None),(700,11,30,1,None,None),
                     (725,12,30,2,None,'{"hold_ns":25000000}'),
                     (1000,10,50,5,None,None),(1050,10,60,5,None,None)]
            for ident,(offset,kind,x,event_type,scroll,detail) in enumerate(samples,1):
                db.execute('INSERT INTO events(id,session_id,seq,epoch_ms,kind,source_ns,detail,is_repeat) VALUES(?,1,?,?,?,?,?,0)',(ident,ident,start+offset,kind,offset*1000000,detail))
                if x is not None: db.execute('INSERT INTO mouse_events VALUES(?,?,0,?,0,?,1,0,?)',(ident,x,event_type,2 if offset==700 else 1,scroll))
            db.commit();db.close()
            result=server_module.read_timing_metrics(root,start,start+600000)
            self.assertEqual(result['errors'],[])
            first=lambda name:result['series'][name][0]
            self.assertEqual(first('mouse_speed')['count'],3)
            self.assertAlmostEqual(first('mouse_speed')['duration_ms'],150)
            self.assertEqual(first('mouse_speed')['distance'],40)
            self.assertAlmostEqual(first('mouse_pace')['mean'],375)
            self.assertEqual(first('movement_duration')['count'],2)
            self.assertAlmostEqual(first('movement_duration')['mean'],75)
            self.assertEqual(first('movement_distance')['mean'],20)
            self.assertEqual(first('key_hold')['mean'],125)
            self.assertEqual(first('click_hold')['mean'],25)
            self.assertEqual(first('click_interval')['mean'],200)
            self.assertEqual(first('scroll_speed')['mean'],700)
            self.assertEqual(first('scroll_interval')['mean'],50)
            overview=server_module.read_input_activity(root,start,start+600000)
            self.assertEqual(overview['errors'],[])
            self.assertEqual(overview['totals']['moves'],5)
            self.assertEqual(overview['totals']['scrolls'],3)
            self.assertEqual(overview['bins'][0]['scrolls'],3)
            self.assertEqual(sum(cell['moves'] for cell in overview['cells']),5)

    def test_short_window_observations_retain_millisecond_durations(self):
        a=dict(app='Editor',title='A',state='active')
        b=dict(app='Editor',title='B',state='active')
        rows=[event(1,1000,1,a),event(2,1125,1,b),event(3,1450,4,detail='stop')]
        segments=segments_from_events(rows,1000,1500,1500)
        self.assertEqual([row['end']-row['start'] for row in segments],[125,325])

    def test_five_minute_timing_metrics_and_error_bars(self):
        import sqlite3
        import datetime as dt
        start=int(dt.datetime(2026,9,22,7,tzinfo=dt.timezone.utc).timestamp()*1000)
        with tempfile.TemporaryDirectory() as temp:
            db=sqlite3.connect(Path(temp)/'2026-09.sqlite')
            db.executescript('''CREATE TABLE events(id INTEGER PRIMARY KEY,session_id INTEGER,epoch_ms INTEGER,source_ns INTEGER,kind INTEGER,is_repeat INTEGER);
                CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY,x REAL,y REAL,button INTEGER,click_count INTEGER);''')
            rows=[(1,0,10,0,0,0,None),(2,50,10,50_000_000,0,100,None),
                  (3,100,10,100_000_000,0,150,None),(4,200,11,200_000_000,0,10,1),
                  (5,400,11,400_000_000,0,12,2),(6,500,2,500_000_000,0,None,None),
                  (7,700,2,700_000_000,0,None,None),(8,800,2,800_000_000,1,None,None)]
            for ident,offset,kind,source,repeat,x,clicks in rows:
                db.execute('INSERT INTO events VALUES (?,1,?,?,?,?)',(ident,start+offset,source,kind,repeat))
                if x is not None:db.execute('INSERT INTO mouse_events VALUES (?,?,0,0,?)',(ident,x,clicks))
            db.commit();db.close()
            result=server_module.read_timing_metrics(Path(temp),start,start+600000)
            speed=result['series']['mouse_speed'][0]
            self.assertEqual(speed['count'],2)
            self.assertAlmostEqual(speed['mean'],1500)
            self.assertGreater(speed['sd'],0)
            click=result['series']['double_click_interval'][0]
            self.assertEqual((click['count'],click['mean'],click['sd']),(1,200,None))
            self.assertEqual(result['series']['key_interval'][0]['count'],0)  # Isolated presses have no typing evidence.
            self.assertEqual(result['series']['key_interval'][1]['count'],0)
            three_days=server_module.read_timing_metrics(Path(temp),start,start+3*86400000)
            self.assertEqual(three_days['bucket_ms'],900000)
            self.assertEqual(three_days['series']['mouse_speed'][0]['count'],2)

    def test_idle_window_and_bisect_input_coverage(self):
        idle = dict(app='Browser', title='Idle', state='idle')
        active = dict(app='Editor', title='Work', state='active')
        rows = [
            event(1, 0, 1, active),
            event(2, 60_000, 1, idle),
            event(3, 120_000, 5),
            event(4, 180_000, 1, active),
            event(5, 240_000, 4, detail='stop'),
        ]
        self.assertEqual(server_module._idle_window(rows, 0, 300_000, 300_000), (60_000, 180_000))
        self.assertIsNone(server_module._idle_window([event(1, 0, 1, active), event(2, 60_000, 4, detail='stop')], 0, 300_000, 300_000))
        # Multiple disjoint input coverage windows resolved via binary search.
        segments = segments_from_events(rows, 0, 300_000, 300_000, input_times=[-900_000, 90_000, 2_000_000])
        inferred = [s for s in segments if s['inferred_from_input']]
        self.assertEqual([(s['start'], s['end']) for s in inferred], [(90_000, 180_000)])

if __name__ == '__main__':
    unittest.main()
