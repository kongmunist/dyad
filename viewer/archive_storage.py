"""Transparent read views and atomic archival replacement for native schema 6."""
import hashlib
import json
from pathlib import Path
import sqlite3
import struct

from archive_codec import codec,exact,pack,unpack,MAX_RAW

VERSION=6
FORMAT_V1='zstd19-byte-v1'
FORMAT_V2='zstd19-byte-v2'
FORMAT=FORMAT_V2
FORMATS={FORMAT_V1:1,FORMAT_V2:2}
BLOCK_ROWS=4096
KINDS={'mouse':(10,11,12),'imu':(14,),'metadata':(6,),'click_targets':(13,),'keys':(2,3,16),'listening':(15,),'network':(8,)}
SCHEMA='''
CREATE TABLE IF NOT EXISTS archive_blocks(
 id INTEGER PRIMARY KEY, group_name TEXT NOT NULL,
 first_id INTEGER NOT NULL,last_id INTEGER NOT NULL,
 first_ms INTEGER NOT NULL,last_ms INTEGER NOT NULL,
 row_count INTEGER NOT NULL,raw_size INTEGER NOT NULL,
 codec TEXT NOT NULL,sha256 BLOB NOT NULL,payload BLOB NOT NULL,
 UNIQUE(group_name,first_id));
CREATE INDEX IF NOT EXISTS archive_blocks_time ON archive_blocks(group_name,first_ms,last_ms);
CREATE TABLE IF NOT EXISTS archive_watermarks(
 session_id INTEGER PRIMARY KEY REFERENCES sessions(id),seq INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS archive_maintenance(key TEXT PRIMARY KEY,value TEXT NOT NULL);
'''
SELECTS={
 'mouse':'''SELECT e.*,m.x,m.y,m.event_type,m.button,m.click_count,m.observations,
 m.scroll_dx,m.scroll_dy,m.scroll_phase,m.momentum_phase FROM main.events e
 JOIN main.mouse_events m ON m.event_id=e.id''',
 'imu':'''SELECT e.*,i.encoding,i.sample_count,i.samples FROM main.events e
 JOIN main.imu_chunks i ON i.event_id=e.id''',
 'metadata':'SELECT e.* FROM main.events e',
 'click_targets':'SELECT e.* FROM main.events e',
 'keys':'SELECT e.* FROM main.events e',
 'listening':'SELECT e.* FROM main.events e',
 'network':'SELECT e.* FROM main.events e'}


def has_archives(db):
    return bool(db.execute("SELECT 1 FROM main.sqlite_master WHERE type='table' AND name='archive_blocks'").fetchone())


def decode_block(block):
    # Independent of row_factory: all block reads use this explicit column order.
    group,first,last,first_ms,last_ms,n,size,fmt,digest,payload=tuple(block)
    expected_version=FORMATS.get(fmt)
    if group not in KINDS or expected_version is None or not 0<size<=MAX_RAW or len(digest)!=32:
        raise ValueError('Unsupported or corrupt archive block')
    raw=codec().decompress(payload,size)
    if hashlib.sha256(raw).digest()!=digest:raise ValueError('Archive checksum mismatch')
    rows=unpack(raw,group,expected_version=expected_version)
    if len(rows)!=n or rows[0][0]!=first or rows[-1][0]!=last or any(a[0]>=b[0] for a,b in zip(rows,rows[1:])):
        raise ValueError('Archive event ID mismatch')
    if min(r[3] for r in rows)!=first_ms or max(r[3] for r in rows)!=last_ms or any(r[5] not in KINDS[group] for r in rows):
        raise ValueError('Archive event range mismatch')
    return rows


BLOCK_COLUMNS='group_name,first_id,last_id,first_ms,last_ms,row_count,raw_size,codec,sha256,payload'
BLOCK_META_COLUMNS='group_name,first_id,last_id,first_ms,last_ms,row_count,raw_size,codec,typeof(payload),length(payload)'


def _validate_block_meta(meta):
    group,first,last,first_ms,last_ms,n,size,fmt,payload_type,payload_len=meta
    expected_version=FORMATS.get(fmt)
    max_rows=1024 if expected_version==1 else BLOCK_ROWS
    if (group not in KINDS or expected_version is None or not isinstance(n,int) or not 0<n<=max_rows
            or not isinstance(size,int) or not 0<size<=MAX_RAW
            or payload_type!='blob' or not isinstance(payload_len,int)
            or not 0<payload_len<=codec().compress_bound(size)):
        raise ValueError('Unsupported or corrupt archive block')


def install_read_views(db,start=None,end=None,kinds=None,metadata_tail=False,metadata_limit=None,windowed=False,
                       include_mouse_events=True,listening_tail=False):
    """Hold one SQLite snapshot; decode matching blocks into indexed TEMP tables.

    Main tables remain read-only. Whole blocks are reconstructed, so predicates
    and joins keep their existing semantics. Optional bounds limit only archived
    rows; main raw rows remain available. `include_mouse_events=False` skips
    materializing mouse child rows in the temporary view, for readers that need
    archived mouse timestamps but do not inspect coordinates or buttons. Metadata
    tail restores the last 100
    non-null URL transitions at/before end, as required by the timeline reader.
    """
    if not db.in_transaction:
        db.execute('PRAGMA temp_store=FILE')
        db.execute('BEGIN')
    if not has_archives(db):return
    allowed_groups=','.join(f"'{g}'" for g in KINDS)
    if db.execute(f"SELECT 1 FROM main.archive_blocks WHERE group_name NOT IN ({allowed_groups}) LIMIT 1").fetchone():
        raise sqlite3.DatabaseError('Unknown archive group')
    if db.execute('PRAGMA user_version').fetchone()[0]!=VERSION:raise sqlite3.DatabaseError('Unsupported compressed-log schema')
    for table in ('events','mouse_events','imu_chunks'):
        db.execute(f'CREATE TEMP TABLE _archive_{table} AS SELECT * FROM main.{table} WHERE 0')
    db.execute('CREATE UNIQUE INDEX _archive_event_id ON _archive_events(id)')
    db.execute('CREATE INDEX _archive_event_time ON _archive_events(epoch_ms)')
    if include_mouse_events:
        db.execute('CREATE UNIQUE INDEX _archive_mouse_id ON _archive_mouse_events(event_id)')
    db.execute('CREATE UNIQUE INDEX _archive_imu_id ON _archive_imu_chunks(event_id)')
    wanted=set(KINDS) if kinds is None else {g for g,ks in KINDS.items() if set(ks)&set(kinds)}
    loaded=set()
    def restore(group,block_id,meta):
        if block_id in loaded:return
        _validate_block_meta(meta)
        blob_row=db.execute('SELECT sha256,payload FROM main.archive_blocks WHERE id=?',(block_id,)).fetchone()
        if blob_row is None:raise ValueError('Missing archive block payload')
        rows=decode_block(tuple(meta)[:8]+tuple(blob_row))
        db.executemany('INSERT INTO _archive_events VALUES ('+','.join('?'*13)+')',(r[:13] for r in rows))
        if group=='mouse' and include_mouse_events:
            db.executemany('INSERT INTO _archive_mouse_events VALUES ('+','.join('?'*11)+')',((r[0],)+r[13:] for r in rows))
        elif group=='imu':
            db.executemany('INSERT INTO _archive_imu_chunks VALUES (?,?,?,?)',((r[0],)+r[13:] for r in rows))
        loaded.add(block_id)
        return rows
    try:
        for group in sorted(wanted):
            if group=='metadata' and metadata_limit is not None:continue
            where=['group_name=?'];params=[group]
            if start is not None:where.append('last_ms>=?');params.append(start)
            if end is not None:where.append('first_ms<=?');params.append(end)
            for block in db.execute(f'SELECT id,{BLOCK_META_COLUMNS} FROM main.archive_blocks WHERE '+ ' AND '.join(where)+' ORDER BY first_id',params):
                restore(group,block[0],block[1:])
        def metadata_recent(limit,urls_only=False,lower=None):
            where='kind=6 AND epoch_ms<=?';params=[end]
            if lower is not None:where+=' AND epoch_ms>=?';params.append(lower)
            if urls_only:where+=" AND json_valid(detail) AND json_extract(detail,'$.url') IS NOT NULL"
            times=[r[0] for r in db.execute('SELECT epoch_ms FROM main.events WHERE '+where+' ORDER BY epoch_ms DESC LIMIT ?',params+[limit])]
            times.extend(r[0] for r in db.execute('SELECT epoch_ms FROM _archive_events WHERE '+where,params))
            for block in db.execute(f'''SELECT id,{BLOCK_META_COLUMNS} FROM main.archive_blocks
              WHERE group_name='metadata' AND first_ms<=? ORDER BY last_ms DESC''',(end,)):
                if lower is not None and block[5]<lower:break
                if len(times)>=limit and block[5]<sorted(times,reverse=True)[limit-1]:break
                rows=restore('metadata',block[0],block[1:])
                for row in rows or ():
                    if row[3]>end or (lower is not None and row[3]<lower):continue
                    if urls_only:
                        try:value=json.loads(row[8])
                        except (ValueError,TypeError):continue
                        if not isinstance(value,dict) or value.get('url') is None:continue
                    times.append(row[3])
        if 'metadata' in wanted and end is not None:
            if metadata_limit is not None:metadata_recent(metadata_limit,lower=start)
            if metadata_tail:metadata_recent(100,urls_only=True)
        if 'listening' in wanted and listening_tail and end is not None:
            needed=('audio','audio_activity','spotify','spotify_error')
            latest={}
            for field in needed:
                row=db.execute("""SELECT epoch_ms FROM main.events WHERE kind=15 AND epoch_ms<=?
                    AND json_valid(detail) AND json_extract(detail,?) IS NOT NULL
                    ORDER BY epoch_ms DESC LIMIT 1""",(end,'$.'+field)).fetchone()
                if row:latest[field]=row[0]
                row=db.execute("""SELECT epoch_ms FROM _archive_events WHERE kind=15 AND epoch_ms<=?
                    AND json_valid(detail) AND json_extract(detail,?) IS NOT NULL
                    ORDER BY epoch_ms DESC LIMIT 1""",(end,'$.'+field)).fetchone()
                if row and row[0]>latest.get(field,-1):latest[field]=row[0]
            for block in db.execute(f'''SELECT id,{BLOCK_META_COLUMNS} FROM main.archive_blocks
              WHERE group_name='listening' AND first_ms<=? ORDER BY last_ms DESC''',(end,)):
                if len(latest)==len(needed) and block[5]<min(latest.values()):break
                rows=restore('listening',block[0],block[1:])
                for row in rows or ():
                    if row[3]>end:continue
                    try:value=json.loads(row[8])
                    except (ValueError,TypeError):continue
                    if not isinstance(value,dict):continue
                    for field in needed:
                        if value.get(field) is not None and row[3]>latest.get(field,-1):latest[field]=row[3]
        if not loaded:return
        if windowed:
            if start is None or end is None:raise ValueError('Windowed reads require bounds')
            # The viewer queries these sparse historical states before the range;
            # other raw events are needed only inside the requested window. Build
            # one indexed TEMP relation, avoiding SQLite materializing a UNION
            # over the entire raw month for each mouse join.
            excluded_raw=[k for k,g in ((13,'click_targets'),(14,'imu')) if g not in wanted]
            raw_filter=f'kind NOT IN ({",".join(str(k) for k in excluded_raw)}) AND ' if excluded_raw else ''
            db.execute(f'''INSERT INTO _archive_events SELECT * FROM main.events
              WHERE {raw_filter}(kind IN (1,4,15) OR epoch_ms BETWEEN ? AND ?)''',(start,end))
            if metadata_tail:
                db.execute('''INSERT INTO _archive_events SELECT * FROM main.events WHERE id IN (
                  SELECT id FROM main.events WHERE kind=6 AND epoch_ms<=? AND json_valid(detail)
                  AND json_extract(detail,'$.url') IS NOT NULL ORDER BY epoch_ms DESC LIMIT 100)
                  AND id NOT IN (SELECT id FROM _archive_events)''',(end,))
            if include_mouse_events:
                db.execute('''INSERT INTO _archive_mouse_events SELECT m.* FROM main.mouse_events m
                  JOIN _archive_events e ON e.id=m.event_id
                  WHERE m.event_id NOT IN (SELECT event_id FROM _archive_mouse_events)''')
            if 'imu' in wanted:
                db.execute('''INSERT INTO _archive_imu_chunks SELECT i.* FROM main.imu_chunks i
                  JOIN _archive_events e ON e.id=i.event_id
                  WHERE i.event_id NOT IN (SELECT event_id FROM _archive_imu_chunks)''')
            for table in ('events','mouse_events','imu_chunks'):
                db.execute(f'CREATE TEMP VIEW {table} AS SELECT * FROM _archive_{table}')
            return
        for table in ('events','mouse_events','imu_chunks'):
            db.execute(f'CREATE TEMP VIEW {table} AS SELECT * FROM main.{table} UNION ALL SELECT * FROM _archive_{table}')
    except (ValueError,OverflowError,TypeError,struct.error) as error:
        raise sqlite3.DatabaseError(str(error)) from error


def connect_readonly(path,start=None,end=None,kinds=None,metadata_tail=False,timeout=1):
    db=sqlite3.connect(Path(path).resolve().as_uri()+'?mode=ro',uri=True,timeout=timeout)
    try:install_read_views(db,start,end,kinds,metadata_tail)
    except BaseException:db.close();raise
    return db


def first_epoch(db):
    raw=db.execute('SELECT MIN(epoch_ms) FROM main.events').fetchone()[0]
    if not has_archives(db):return raw
    archived=db.execute('SELECT MIN(first_ms) FROM main.archive_blocks').fetchone()[0]
    return min(v for v in (raw,archived) if v is not None) if raw is not None or archived is not None else None


def initialize_archive(db,device_uuid):
    version=db.execute('PRAGMA user_version').fetchone()[0]
    if version not in (5,VERSION):raise ValueError('Only native schema 5/6 files can be compressed')
    owner=db.execute("SELECT value FROM meta WHERE key='device_uuid'").fetchone()
    if owner is None or owner[0]!=device_uuid:raise ValueError('Refusing to compress another device’s file')
    db.executescript(SCHEMA)
    db.execute(f'PRAGMA user_version={VERSION}')
    db.commit()


def candidate_rows(db,group,cutoff,max_id,after=0):
    ks=','.join(str(k) for k in KINDS[group])
    # Keep unknown/mixed child layouts raw, rather than dropping unrepresented data.
    extra=" AND i.encoding=1" if group=='imu' else ''
    if group!='imu':extra+=' AND NOT EXISTS(SELECT 1 FROM imu_chunks i WHERE i.event_id=e.id)'
    if group!='mouse':extra+=' AND NOT EXISTS(SELECT 1 FROM mouse_events m WHERE m.event_id=e.id)'
    sql=SELECTS[group]+f' WHERE e.id>? AND e.id<? AND e.kind IN ({ks}) AND e.epoch_ms<?'+extra+f' ORDER BY e.id LIMIT {BLOCK_ROWS}'
    rows=[];size=0
    for row in db.execute(sql,(after,max_id,cutoff)):
        rows.append(tuple(row));size+=sum(len(v.encode('utf-8')) if isinstance(v,str) else len(v) if isinstance(v,bytes) else 8 for v in row)
        if size>=8*1024*1024:break
    return rows


def archive_rows(db,group,rows,before_commit=None):
    """Verify outside the write lock; compare + insert + delete + mark atomically."""
    raw=pack(rows,group);payload=codec().compress(raw)
    digest=hashlib.sha256(raw).digest()
    block=(group,rows[0][0],rows[-1][0],min(r[3] for r in rows),max(r[3] for r in rows),len(rows),len(raw),FORMAT,digest,payload)
    if not exact(rows,decode_block(block)):raise ValueError('Lossless archive verification failed')
    db.execute('CREATE TEMP TABLE IF NOT EXISTS archive_selected(id INTEGER PRIMARY KEY)')
    db.execute('DELETE FROM archive_selected')
    db.executemany('INSERT INTO archive_selected VALUES (?)',((r[0],) for r in rows));db.commit()
    db.execute('BEGIN IMMEDIATE')
    try:
        current=[tuple(r) for r in db.execute(SELECTS[group]+' WHERE e.id IN (SELECT id FROM archive_selected) ORDER BY e.id')]
        if not exact(rows,current):raise ValueError('Source rows changed during compression')
        for child,represented in (('mouse_events','mouse'),('imu_chunks','imu')):
            if group!=represented and db.execute(f'SELECT 1 FROM main.{child} WHERE event_id IN (SELECT id FROM archive_selected) LIMIT 1').fetchone():
                raise ValueError('Source child layout changed during compression')
        # Never remove the largest rowid. This preserves SQLite's monotonic event
        # ID allocation even after every eligible row of a closed month is archived.
        if db.execute('SELECT MAX(id) FROM main.events').fetchone()[0]<=rows[-1][0]:raise ValueError('Archive would remove event ID anchor')
        db.execute('INSERT INTO archive_blocks('+BLOCK_COLUMNS+') VALUES ('+','.join('?'*10)+')',block)
        watermarks={}
        for r in rows:watermarks[r[1]]=max(watermarks.get(r[1],r[2]),r[2])
        db.executemany('''INSERT INTO archive_watermarks(session_id,seq) VALUES (?,?)
          ON CONFLICT(session_id) DO UPDATE SET seq=MAX(seq,excluded.seq)''',watermarks.items())
        for table,key in (('mouse_events','event_id'),('imu_chunks','event_id'),('events','id')):
            db.execute(f'DELETE FROM main.{table} WHERE {key} IN (SELECT id FROM archive_selected)')
        # Mark compaction_dirty atomically inside the same transaction as raw-row deletion so an
        # interrupted pass can never leave a closed month uncompacted on a zero-row resume.
        db.execute("INSERT OR REPLACE INTO archive_maintenance(key,value) VALUES ('compaction_dirty','1')")
        if before_commit:before_commit()
        db.commit()
    except BaseException:
        db.rollback();raise
    return len(payload)
