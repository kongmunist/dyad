import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

from archive_codec import codec,exact,pack,unpack,shuffle,imu_planes,MAX_RAW,MAX_ROWS_V1,MAX_ROWS_V2
from archive_storage import KINDS,FORMAT_V1,FORMAT_V2,BLOCK_COLUMNS,decode_block,connect_readonly,initialize_archive,candidate_rows,archive_rows,SELECTS,first_epoch
from archive_worker import run
import server

OWNER='test-device'
START=1791504000000
SCHEMA='''PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;
CREATE TABLE sessions(id INTEGER PRIMARY KEY,uuid TEXT UNIQUE,device_uuid TEXT,device_name TEXT);
CREATE TABLE contexts(id INTEGER PRIMARY KEY,digest BLOB,json TEXT);
CREATE TABLE meta(key TEXT PRIMARY KEY,value TEXT NOT NULL);
CREATE TABLE events(id INTEGER PRIMARY KEY,session_id INTEGER REFERENCES sessions(id),seq INTEGER,
 epoch_ms INTEGER,continuous_ns INTEGER,kind INTEGER,pid INTEGER,context_id INTEGER REFERENCES contexts(id),
 detail TEXT,key_code INTEGER,flags INTEGER,is_repeat INTEGER,source_ns INTEGER,UNIQUE(session_id,seq));
CREATE INDEX events_time ON events(epoch_ms);
CREATE INDEX events_listening_time ON events(epoch_ms) WHERE kind=15;
CREATE TABLE mouse_events(event_id INTEGER PRIMARY KEY REFERENCES events(id),x REAL,y REAL,event_type INTEGER,
 button INTEGER,click_count INTEGER,observations INTEGER,scroll_dx INTEGER,scroll_dy INTEGER,scroll_phase INTEGER,momentum_phase INTEGER);
CREATE TABLE imu_chunks(event_id INTEGER PRIMARY KEY REFERENCES events(id),encoding INTEGER,sample_count INTEGER,samples BLOB);
INSERT INTO sessions VALUES(1,'a','test-device','test-mac');
INSERT INTO meta VALUES('device_uuid','test-device');
INSERT INTO meta VALUES('device_name','test-mac');
INSERT INTO contexts VALUES(1,NULL,'{"app":"Chrome","bundleID":"com.google.Chrome","title":"Jstris - browser","state":"active"}');
INSERT INTO contexts VALUES(2,NULL,'{"app":"Editor","bundleID":"test.editor","state":"active"}');
PRAGMA user_version=5;'''


def fixture(path,n=60):
    db=sqlite3.connect(path);db.executescript(SCHEMA)
    rows=[]
    cycle=(6,10,11,12,13,14,2,3,16,15,8)
    for i in range(n):
        kind=cycle[i%len(cycle)];ms=START+i*80
        if kind in (6,13):
            detail=json.dumps({'url':'https://example.test/'+str(i),'title':'雪\n"','query_started_ms':ms,'query_completed_ms':ms+3})
        elif kind==15:
            detail=json.dumps({'audio':{'uid':'speakers','name':'Speakers'},'spotify':{'state':'playing','track':'Track '+str(i)}})
        elif kind==8:
            detail=json.dumps({'ssid':'TestNet','ping_avg_ms':12.5})
        elif kind==16:
            detail=json.dumps({'hold_ns':85_000_000,'pairing_status':'paired','down_source_ns':(ms-85)*1_000_000})
        else:
            detail=None
        rows.append((i+1,1,i+1,ms,100000+i,kind,None,None,detail,3 if kind in (2,16) else None,0,0,ms*1000000))
    db.executemany('INSERT INTO events VALUES ('+','.join('?'*13)+')',rows)
    for r in rows:
        i,_,_,ms,_,kind,*_=r
        if kind in (10,11,12):
            db.execute('INSERT INTO mouse_events VALUES (?,?,?,?,?,?,?,?,?,?,?)',(i,-i*.25,340.5,6 if kind==10 else 1,1,2,3,None,-48,3,0))
        if kind==14:
            data=struct.pack('<IBiii',100000,9,-2**31,2**31-1,-1)+struct.pack('<IBiii',0,3,1,2,-3)
            db.execute('INSERT INTO imu_chunks VALUES (?,1,2,?)',(i,data))
    # Uncompressed context/lifecycle, an older URL state, and an ID anchor.
    db.execute('INSERT INTO events VALUES (?,?,?, ?,?,1,?,1,NULL,NULL,NULL,NULL,NULL)',(n+1,1,n+1,START-1000,0,5))
    db.execute('INSERT INTO events VALUES (?,?,?, ?,?,1,?,2,NULL,NULL,NULL,NULL,NULL)',(n+2,1,n+2,START+1500,0,5))
    db.execute('INSERT INTO events VALUES (?,?,?, ?,?,4,NULL,NULL,?,NULL,NULL,NULL,NULL)',(n+3,1,n+3,START+n*100,0,'stop'))
    db.commit();return db


def archive_all(db):
    initialize_archive(db,OWNER)
    max_id=db.execute('SELECT MAX(id) FROM events').fetchone()[0]
    for group in SELECTS:
        while True:
            rows=candidate_rows(db,group,START+100000,max_id)
            if not rows:break
            archive_rows(db,group,rows)


class ArchiveTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix='dyad-archive-test-')
        self.addCleanup(self.temp.cleanup);self.root=Path(self.temp.name)
        self.path=self.root/'2026-10.sqlite';self.db=fixture(self.path)
        self.addCleanup(self.db.close)

    def test_native_shuffle_preserves_byte_planes_sensors_and_signed_limits(self):
        for width in (8,16,17):
            for n in (0,1,17,257):
                raw=bytes(i%256 for i in range(n*width))
                self.assertEqual(shuffle(shuffle(raw,width),width,True),raw)
        for usages in ([3],[9],[9,3,9,9,3],[3]*17,[9]*19,[]):
            raw=b''.join(struct.pack('<IBiii',100-i,s,-2**31,2**31-1,-i) for i,s in enumerate(usages))
            self.assertEqual(imu_planes(imu_planes(raw),True),raw)
        with self.assertRaises(ValueError):imu_planes(struct.pack('<IBiii',0,2,0,0,0))

    def test_codec_every_group_roundtrips_and_rejects_corruption(self):
        for group,select in SELECTS.items():
            rows=[tuple(r) for r in self.db.execute(select+f' WHERE e.kind IN ({",".join(str(k) for k in KINDS[group])}) ORDER BY e.id')]
            raw=pack(rows,group);compressed=codec().compress(raw)
            self.assertTrue(exact(rows,unpack(codec().decompress(compressed,len(raw)),group)))
            for bad in (raw[:-1],raw+b'x',b'bad'):
                with self.assertRaises((ValueError,struct.error)):unpack(bad,group)
            with self.assertRaises(ValueError):codec().decompress(compressed[:-1],len(raw))
        with self.assertRaises(ValueError):codec().decompress(b'',MAX_RAW+1)
        rows=[(1,1,1,START,2,6,None,None,'雪\n',None,2**63-1,0,None)]
        self.assertTrue(exact(rows,unpack(pack(rows,'metadata'),'metadata')))

    def test_atomic_failure_and_hard_process_exit_leave_all_raw_rows(self):
        initialize_archive(self.db,OWNER)
        rows=candidate_rows(self.db,'mouse',START+100000,1000)
        before=self.db.execute('SELECT COUNT(*) FROM events').fetchone()[0]
        def fail():raise RuntimeError('interrupted before commit')
        with self.assertRaises(RuntimeError):archive_rows(self.db,'mouse',rows,before_commit=fail)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM events').fetchone()[0],before)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM archive_blocks').fetchone()[0],0)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM archive_watermarks').fetchone()[0],0)
        script='''import sqlite3,os,sys
from archive_storage import candidate_rows,archive_rows
db=sqlite3.connect(sys.argv[1]);db.execute('pragma foreign_keys=ON')
rows=candidate_rows(db,'mouse',1791504100000,1000)
archive_rows(db,'mouse',rows,before_commit=lambda:os._exit(7))
'''
        child=subprocess.run([sys.executable,'-c',script,str(self.path)],env=dict(os.environ,PYTHONPATH=str(Path(__file__).parent)))
        self.assertEqual(child.returncode,7)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM events').fetchone()[0],before)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM archive_blocks').fetchone()[0],0)
        self.assertEqual(self.db.execute('PRAGMA quick_check').fetchone()[0],'ok')

    def test_mixed_history_snapshot_full_export_and_id_anchor(self):
        tables=('events','mouse_events','imu_chunks')
        original={t:list(self.db.execute(f'SELECT * FROM {t} ORDER BY 1')) for t in tables}
        initialize_archive(self.db,OWNER)
        with contextlib.closing(connect_readonly(self.path)) as old:
            archive_all(self.db)
            self.assertEqual(list(old.execute('SELECT * FROM events ORDER BY id')),original['events'])
        with contextlib.closing(connect_readonly(self.path)) as reader:
            for t in tables:self.assertTrue(exact(original[t],list(reader.execute(f'SELECT * FROM {t} ORDER BY 1'))),t)
        max_id=original['events'][-1][0]
        self.db.execute("INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind) VALUES(1,9999,?,0,2)",(START,));self.db.commit()
        self.assertEqual(self.db.execute('SELECT MAX(id) FROM events').fetchone()[0],max_id+1)
        self.assertEqual(self.db.execute('PRAGMA foreign_key_check').fetchall(),[])
        # Export preserves its JSON contract and exact IMU sample interpretation.
        sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'tools'))
        import logs
        output=io.StringIO()
        with contextlib.redirect_stdout(output):logs.export(self.path,14)
        self.assertEqual(len(output.getvalue().splitlines()),sum(r[5]==14 for r in original['events']))
        self.assertEqual(json.loads(output.getvalue().splitlines()[0])['imu'][0]['x'],-32768)

    def test_all_viewer_responses_identical_including_game_exclusion_and_url_tail(self):
        ranges=[(START-1000,START+6000),(START+2200,START+6000)]
        def read():
            server._device_cache.clear();server._first_native_cache.clear()
            out=[]
            for start,end in ranges:
                out.extend([server.read_dashboard(self.root,start,end,now=end),
                    server.read_input_activity(self.root,start,end,True),server.read_input_activity(self.root,start,end,False),
                    server.read_timing_metrics(self.root,start,end,True),server.read_timing_metrics(self.root,start,end,False)])
            return out
        before=read();archive_all(self.db);after=read()
        self.assertTrue(all(not r.get('errors') for r in after),after)
        self.assertEqual(before,after)

    def test_metadata_tail_handles_clock_reversals_and_more_than_one_block(self):
        # Force several tiny blocks with overlapping backwards wall-clock ranges.
        initialize_archive(self.db,OWNER)
        for offset in range(140):
            ms=START-100000+offset*10 if offset%2 else START-200000+offset*10
            self.db.execute('INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind,detail) VALUES(1,?,?,0,6,?)',
                (1000+offset,ms,json.dumps({'url':'https://tail.test/'+str(offset)})))
        self.db.execute('INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind) VALUES(1,9999,?,0,4)',(START,));self.db.commit()
        expected=list(self.db.execute('''SELECT epoch_ms,detail FROM events WHERE kind=6 AND epoch_ms<=?
          AND json_valid(detail) AND json_extract(detail,'$.url') IS NOT NULL ORDER BY epoch_ms DESC LIMIT 100''',(START-50000,)))
        rows=candidate_rows(self.db,'metadata',START,10000)
        for i in range(0,len(rows),13):archive_rows(self.db,'metadata',rows[i:i+13])
        with contextlib.closing(connect_readonly(self.path,START,START-50000,kinds=(6,),metadata_tail=True)) as reader:
            actual=list(reader.execute('''SELECT epoch_ms,detail FROM events WHERE kind=6 AND epoch_ms<=?
              AND json_valid(detail) AND json_extract(detail,'$.url') IS NOT NULL ORDER BY epoch_ms DESC LIMIT 100''',(START-50000,)))
        self.assertEqual(expected,actual)

    def test_worker_rerun_keeps_recent_rows_and_foreign_devices_untouched(self):
        self.db.execute('INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind,detail) VALUES(1,9999,?,0,6,?)',
            (int(time.time()*1000),'{"url":"https://recent.test"}'));self.db.commit()
        first=run(self.root,OWNER)
        self.assertTrue(first['success'],first)
        count=self.db.execute('SELECT COUNT(*) FROM archive_blocks').fetchone()[0]
        second=run(self.root,OWNER)
        self.assertTrue(second['success'],second)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM archive_blocks').fetchone()[0],count)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM events WHERE seq=9999').fetchone()[0],1)
        foreign=self.root/'2026-09.sqlite';db=fixture(foreign);db.close()
        wrong=run(self.root,'other-device')
        self.assertFalse(wrong['success'])
        with contextlib.closing(sqlite3.connect(foreign)) as db:
            self.assertEqual(db.execute('PRAGMA user_version').fetchone()[0],5)
            self.assertFalse(db.execute("SELECT 1 FROM sqlite_master WHERE name='archive_blocks'").fetchone())

    def test_corrupt_block_is_reported_instead_of_hiding_history(self):
        archive_all(self.db)
        self.db.execute("UPDATE archive_blocks SET sha256=zeroblob(32) WHERE group_name='mouse'");self.db.commit()
        with self.assertRaises(sqlite3.DatabaseError):connect_readonly(self.path)
        response=server.read_input_activity(self.root,START-1000,START+6000)
        self.assertTrue(response['errors'])

    def test_unexpected_child_added_during_compression_is_not_deleted(self):
        initialize_archive(self.db,OWNER)
        rows=candidate_rows(self.db,'metadata',START+100000,1000)
        original=codec().compress
        def insert_child(data):
            self.db.execute('INSERT INTO imu_chunks VALUES (?,1,0,?)',(rows[0][0],b''));self.db.commit()
            return original(data)
        with patch.object(codec(),'compress',side_effect=insert_child):
            with self.assertRaisesRegex(ValueError,'child layout'):archive_rows(self.db,'metadata',rows)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM imu_chunks WHERE event_id=?',(rows[0][0],)).fetchone()[0],1)
        self.assertEqual(self.db.execute('SELECT COUNT(*) FROM events WHERE id=?',(rows[0][0],)).fetchone()[0],1)

    def test_worker_checkpoints_and_resumes_across_interrupted_passes(self):
        original_rows=list(self.db.execute('SELECT * FROM events ORDER BY id'))
        # Simulate wall clock expiring right after 2 blocks are archived in pass 1.
        fake_now=[0.0]
        real_archive_rows=archive_rows
        archived_in_pass1=[0]
        def slow_archive(db,group,rows,*args,**kwargs):
            res=real_archive_rows(db,group,rows,*args,**kwargs)
            archived_in_pass1[0]+=1
            if archived_in_pass1[0]>=2:
                fake_now[0]=200.0  # exceed max_seconds=120 mid-pass
            return res

        with patch('archive_worker.time.monotonic',side_effect=lambda:fake_now[0]), \
             patch('archive_worker.archive_rows',side_effect=slow_archive):
            pass1=run(self.root,OWNER,max_seconds=120)

        self.assertTrue(pass1['success'],pass1)
        self.assertTrue(pass1['incomplete'],pass1)
        self.assertIn('checkpoint',pass1['files'][0])
        # Verify checkpoint is stored in archive_maintenance
        maint=dict(self.db.execute('SELECT key,value FROM archive_maintenance').fetchall())
        self.assertIn('checkpoint_group',maint)
        self.assertIn('checkpoint_after',maint)

        # Pass 2 resumes directly from checkpointed group, finishes all remaining groups, clears checkpoint, and compacts!
        pass2=run(self.root,OWNER,max_seconds=120)
        self.assertTrue(pass2['success'],pass2)
        self.assertFalse(pass2['incomplete'],pass2)
        self.assertIn('resumed_from',pass2['files'][0])
        self.assertEqual(pass2['files'][0]['resumed_from']['group'],maint['checkpoint_group'])
        self.assertTrue(pass2['files'][0].get('compacted'))
        maint_after=dict(self.db.execute('SELECT key,value FROM archive_maintenance').fetchall())
        self.assertNotIn('checkpoint_group',maint_after)
        self.assertNotIn('checkpoint_after',maint_after)

        # Verify 100% lossless reconstruction across the split passes
        with contextlib.closing(connect_readonly(self.path)) as reader:
            self.assertTrue(exact(original_rows,list(reader.execute('SELECT * FROM events ORDER BY id'))))

    def test_worker_compaction_dirty_flag_and_incremental_vacuum_and_wal_report(self):
        # Verify incremental_vacuum reclaims freed pages on an auto_vacuum=INCREMENTAL DB
        # and that compaction_dirty triggers VACUUM even if a resume pass archives 0 new rows.
        self.db.close()
        inc_path=self.path.parent/'2026-08.sqlite'
        inc=sqlite3.connect(inc_path)
        inc.execute('PRAGMA auto_vacuum=INCREMENTAL')
        inc.execute('PRAGMA journal_mode=WAL')
        inc.execute('PRAGMA user_version=5')
        inc.executescript('''
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE sessions(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE, device_uuid TEXT, device_name TEXT);
            CREATE TABLE contexts(id INTEGER PRIMARY KEY, digest BLOB NOT NULL UNIQUE, json TEXT NOT NULL);
            CREATE TABLE events(
                id INTEGER PRIMARY KEY, session_id INTEGER NOT NULL, seq INTEGER NOT NULL,
                epoch_ms INTEGER NOT NULL, continuous_ns INTEGER NOT NULL, kind INTEGER NOT NULL,
                pid INTEGER, context_id INTEGER, detail TEXT, key_code INTEGER, flags INTEGER,
                is_repeat INTEGER, source_ns INTEGER, UNIQUE(session_id, seq)
            );
            CREATE TABLE mouse_events(
                event_id INTEGER PRIMARY KEY, x REAL NOT NULL, y REAL NOT NULL, event_type INTEGER NOT NULL,
                button INTEGER, click_count INTEGER, observations INTEGER NOT NULL,
                scroll_dx INTEGER, scroll_dy INTEGER, scroll_phase INTEGER, momentum_phase INTEGER
            );
            CREATE TABLE imu_chunks(event_id INTEGER PRIMARY KEY, encoding INTEGER NOT NULL, sample_count INTEGER NOT NULL, samples BLOB NOT NULL);
        ''')
        inc.execute("INSERT INTO meta VALUES ('device_uuid', ?)", (OWNER,))
        inc.execute("INSERT INTO sessions(id,uuid,device_uuid,device_name) VALUES (1,'s-inc',?,'mac')", (OWNER,))
        base_ms=int((time.time()-7200)*1000)
        # Insert enough bulky metadata rows to create >1024 freelist pages when archived
        blob='{"payload":"' + ('x'*3500) + '"}'
        inc.executemany(
            'INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind,detail) VALUES (1,?,?,?,6,?)',
            [(i+1, base_ms+i*10, i*1000, blob) for i in range(1500)]
        )
        # Anchor row
        inc.execute('INSERT INTO events(session_id,seq,epoch_ms,continuous_ns,kind,detail) VALUES (1,9999,?,999999,5,"active")',(base_ms+20000,))
        inc.commit()
        inc.close()

        # First: verify archive_rows sets compaction_dirty atomically inside its own transaction!
        inc=sqlite3.connect(inc_path)
        initialize_archive(inc,OWNER)
        cand=candidate_rows(inc,'metadata',int((time.time()-3600)*1000),9999,0)
        self.assertGreater(len(cand),0)
        archive_rows(inc,'metadata',cand)
        dirty_atomic=inc.execute("SELECT value FROM archive_maintenance WHERE key='compaction_dirty'").fetchone()
        self.assertEqual(dirty_atomic,('1',))
        # Seed prior 'compacted' timestamp to prove compaction_dirty triggers VACUUM on closed month
        inc.execute("INSERT OR REPLACE INTO archive_maintenance(key,value) VALUES ('compacted','1')")
        inc.commit()
        inc.close()

        # Run worker: must reclaim incremental freelist pages (>0) AND compact closed month & clear compaction_dirty!
        res=run(self.path.parent,OWNER,max_seconds=30)
        self.assertTrue(res['success'],res)
        file_rec=next(f for f in res['files'] if f['month']=='2026-08')
        self.assertIn('wal_checkpoint',file_rec)
        self.assertGreater(file_rec.get('incremental_vacuum_freed_pages',0),0)
        self.assertTrue(file_rec.get('compacted'))
        inc=sqlite3.connect(inc_path)
        dirty_after=inc.execute("SELECT value FROM archive_maintenance WHERE key='compaction_dirty'").fetchone()
        inc.close()
        self.assertIsNone(dirty_after)

    def test_v2_codec_edge_cases_escapes_and_4096_rows(self):
        # 1. Keys: structured tags 1/2/3 + raw escapes (whitespace, unpaired, extra keys, float, non-JSON, NULL source_ns/flags, extreme i64)
        key_rows=[
            (1,1,1,START,1000,2,10,None,'{"event_type":10,"keyboard_type":46,"source_pid":0,"source_state_id":1}',46,256,0,500000),
            (2,1,2,START+10,2000,16,10,None,'{"down_source_ns":400000,"event_type":11,"hold_ns":100000,"keyboard_type":46,"pairing_status":"paired","source_pid":0,"source_state_id":1}',46,256,0,500000),
            (3,1,3,START+20,3000,3,10,None,'{"event_type":12,"flags_after":512,"flags_before":256,"keyboard_type":46,"source_pid":0,"source_state_id":1}',55,512,0,600000),
            # Escapes: extra space, unpaired, mismatched down_source_ns, bool value, arbitrary unicode text, NULL source_ns
            (4,1,4,START+30,4000,16,10,None,'{"event_type": 10, "keyboard_type": 46, "source_pid": 0, "source_state_id": 1}',46,256,0,700000),
            (5,1,5,START+40,5000,16,10,None,'{"down_source_ns":1,"event_type":11,"hold_ns":100,"keyboard_type":46,"pairing_status":"unpaired","source_pid":0,"source_state_id":1}',46,256,0,700000),
            (6,1,6,START+50,6000,16,10,None,'{"down_source_ns":123,"event_type":11,"hold_ns":100,"keyboard_type":46,"pairing_status":"paired","source_pid":0,"source_state_id":1}',46,256,0,700000),
            (7,1,7,START+60,7000,2,10,None,'{"event_type":true,"keyboard_type":46,"source_pid":0,"source_state_id":1}',46,256,0,None),
            (8,1,8,START+70,-(1<<63),2,10,None,'not json 雪\n',46,(1<<63)-1,0,(1<<63)-1),
            (9,1,9,START+80,(1<<63)-1,2,10,None,None,None,None,None,-(1<<63)),
        ]
        raw_k=pack(key_rows,'keys',version=2)
        self.assertTrue(raw_k.startswith(b'ATB2'))
        self.assertTrue(exact(key_rows,unpack(raw_k,'keys',expected_version=2)))

        # 2. Mouse: exact Q8 + escapes (-0.0, off-grid float, huge float, inf, nan) + tags 4/5 + escape detail
        mouse_rows=[
            (1,1,1,START,1000,10,10,None,None,None,0,None,500000,1511.98046875,-265.50390625,5,None,None,1,None,None,None,None),
            (2,1,2,START+5,2000,11,10,None,'{"pressure":1,"source_pid":0,"source_state_id":1}',None,0,None,505000,-0.0,0.0,1,0,1,1,None,None,None,None),
            (3,1,3,START+10,3000,11,10,None,'{"down_source_ns":405000,"hold_ns":105000,"pairing_status":"paired","pressure":0,"source_pid":0,"source_state_id":1}',None,0,None,510000,123.456789,1e20,2,0,1,1,None,None,None,None),
            (4,1,4,START+15,4000,11,10,None,'{"pressure":0.5,"source_pid":0,"source_state_id":1}',None,0,None,515000,float('inf'),float('-inf'),1,0,1,1,None,None,None,None),
            (5,1,5,START+20,5000,12,10,None,None,None,0,None,520000,float('nan'),-1.0/256.0,22,None,None,1,0,-12,3,0),
        ]
        raw_m=pack(mouse_rows,'mouse',version=2)
        self.assertTrue(exact(mouse_rows,unpack(raw_m,'mouse',expected_version=2)))

        # 3. IMU: both gyro>>5 eligible (all low 5 bits zero, including INT32_MIN) AND non-eligible (low bit set -> unshifted)
        imu_shifted_blob=struct.pack('<IBiii',1000,9,-(1<<31),(1<<31)-32,-64)+struct.pack('<IBiii',1000,3,1,-2,3)
        imu_shifted=[(1,1,1,START,1000,14,None,None,None,None,None,None,None,1,2,imu_shifted_blob)]
        raw_i1=pack(imu_shifted,'imu',version=2)
        self.assertTrue(exact(imu_shifted,unpack(raw_i1,'imu',expected_version=2)))

        imu_unshifted_blob=struct.pack('<IBiii',1000,9,1,-3,31)+struct.pack('<IBiii',1000,3,-1,2,-3)
        imu_unshifted=[(1,1,1,START,1000,14,None,None,None,None,None,None,None,1,2,imu_unshifted_blob)]
        raw_i2=pack(imu_unshifted,'imu',version=2)
        self.assertTrue(exact(imu_unshifted,unpack(raw_i2,'imu',expected_version=2)))

        # 4. 4096-row block succeeds in v2, rejected in v1 (>1024)
        big_keys=[(i+1,1,i+1,START+i*5,1000000+i*5000000,2,10,None,'{"event_type":10,"keyboard_type":46,"source_pid":0,"source_state_id":1}',46,256,0,500000+i*5000000) for i in range(MAX_ROWS_V2)]
        raw_big=pack(big_keys,'keys',version=2)
        self.assertTrue(exact(big_keys,unpack(raw_big,'keys',expected_version=2)))
        with self.assertRaises(ValueError):pack(big_keys,'keys',version=1)

    def test_mixed_v1_and_v2_blocks_in_same_database_and_codec_tag_mismatch_rejected(self):
        initialize_archive(self.db,OWNER)
        # Archive mouse with v1 manually, keys with v2 via archive_rows
        mouse_rows=candidate_rows(self.db,'mouse',START+100000,1000)
        raw_v1=pack(mouse_rows,'mouse',version=1)
        payload_v1=codec().compress(raw_v1)
        digest_v1=hashlib.sha256(raw_v1).digest()
        block_v1=('mouse',mouse_rows[0][0],mouse_rows[-1][0],min(r[3] for r in mouse_rows),max(r[3] for r in mouse_rows),len(mouse_rows),len(raw_v1),FORMAT_V1,digest_v1,payload_v1)
        self.db.execute(f'INSERT INTO archive_blocks({BLOCK_COLUMNS}) VALUES ('+','.join('?'*10)+')',block_v1)
        self.db.executemany('DELETE FROM mouse_events WHERE event_id=?',((r[0],) for r in mouse_rows))
        self.db.executemany('DELETE FROM events WHERE id=?',((r[0],) for r in mouse_rows))
        self.db.commit()

        key_rows=candidate_rows(self.db,'keys',START+100000,1000)
        archive_rows(self.db,'keys',key_rows)

        codecs=dict(self.db.execute('SELECT group_name,codec FROM archive_blocks').fetchall())
        self.assertEqual(codecs['mouse'],FORMAT_V1)
        self.assertEqual(codecs['keys'],FORMAT_V2)

        # Transparent read views decode BOTH v1 and v2 seamlessly!
        with contextlib.closing(connect_readonly(self.path)) as reader:
            got_m=[tuple(r) for r in reader.execute(SELECTS['mouse'].replace('main.','')+' ORDER BY e.id')]
            got_k=[tuple(r) for r in reader.execute(SELECTS['keys'].replace('main.','')+' WHERE e.kind IN (2,3,16) ORDER BY e.id')]
        self.assertTrue(exact(mouse_rows,got_m))
        self.assertTrue(exact(key_rows,got_k))

        # Codec tag vs payload magic mismatch must be rejected!
        mismatched=list(block_v1);mismatched[7]=FORMAT_V2
        with self.assertRaises(ValueError):decode_block(tuple(mismatched))

    def test_astra_audit_hardening_windowed_imu_nested_json_and_payload_bounds(self):
        # 1. Deeply nested JSON in keys detail falls back cleanly to raw escape (no RecursionError).
        nested='{'*2000+'}'*2000
        rows=[(1,1,1,START,1000,2,10,None,nested,46,256,0,500000)]
        raw=pack(rows,'keys',version=2)
        self.assertTrue(exact(rows,unpack(raw,'keys',expected_version=2)))

        # 2. Windowed read with kinds=(14,) preserves BOTH archived AND raw IMU chunks!
        from archive_storage import install_read_views
        initialize_archive(self.db,OWNER)
        imu_rows=candidate_rows(self.db,'imu',START+100000,1000)
        self.assertGreater(len(imu_rows),1)
        archive_rows(self.db,'imu',imu_rows[:1])
        with contextlib.closing(sqlite3.connect(self.path.resolve().as_uri()+'?mode=ro',uri=True)) as reader:
            install_read_views(reader,START-1000,START+100000,kinds=(14,),windowed=True)
            vis_ev=reader.execute('SELECT COUNT(*) FROM events WHERE kind=14').fetchone()[0]
            vis_ch=reader.execute('SELECT COUNT(*) FROM imu_chunks').fetchone()[0]
        self.assertEqual(vis_ev,len(imu_rows))
        self.assertEqual(vis_ch,len(imu_rows))

        # 3. Non-BLOB / oversized payload metadata rejected before decompression!
        self.db.execute("UPDATE archive_blocks SET payload='not-a-blob' WHERE group_name='imu'")
        self.db.commit()
        with self.assertRaises(sqlite3.DatabaseError):connect_readonly(self.path)


if __name__=='__main__':unittest.main()
