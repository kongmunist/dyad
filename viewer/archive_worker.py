#!/usr/bin/env python3
"""Incrementally compress this device's committed rows; never delay raw saves."""
import argparse
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import signal
import sqlite3
import tempfile
import time

from archive_codec import codec
from archive_storage import BLOCK_ROWS,FORMAT,KINDS,initialize_archive,candidate_rows,archive_rows

CHECKPOINT_GROUP_KEY='checkpoint_group'
CHECKPOINT_AFTER_KEY='checkpoint_after'
COMPACTION_DIRTY_KEY='compaction_dirty'


def _get_maint(db,key):
    row=db.execute('SELECT value FROM archive_maintenance WHERE key=?',(key,)).fetchone()
    return row[0] if row else None


def _save_checkpoint(db,group,after):
    db.execute('INSERT OR REPLACE INTO archive_maintenance(key,value) VALUES (?,?)',(CHECKPOINT_GROUP_KEY,group))
    db.execute('INSERT OR REPLACE INTO archive_maintenance(key,value) VALUES (?,?)',(CHECKPOINT_AFTER_KEY,str(int(after))))
    db.commit()


def _clear_checkpoint(db):
    db.execute('DELETE FROM archive_maintenance WHERE key IN (?,?)',(CHECKPOINT_GROUP_KEY,CHECKPOINT_AFTER_KEY))
    db.commit()


def run(directory,device_uuid,max_seconds=120,parent_pid=None):
    directory=directory.resolve()
    codec()  # Fail before touching a database if packaging is incomplete.
    report={'format':FORMAT,'block_rows':BLOCK_ROWS,'files':[],'success':True,'incomplete':False}
    started=time.monotonic();cpu=time.process_time()
    cutoff=int((time.time()-3600)*1000)
    current=dt.datetime.now(dt.timezone.utc).strftime('%Y-%m')
    def expired():
        if parent_pid and os.getppid()!=parent_pid:raise RuntimeError('Recorder exited; stopping maintenance')
        return time.monotonic()-started>=max_seconds
    with (directory/'archive.lock').open('a+b') as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return dict(report,skipped='already_running')
        all_groups=list(KINDS)
        for path in sorted(directory.glob('????-??.sqlite')):
            if expired():report['incomplete']=True;break
            if path.is_symlink():raise ValueError('Refusing a symlinked recording file')
            db=sqlite3.connect(path.as_uri()+'?mode=rw',uri=True,timeout=.2)
            item={'month':path.stem,'rows':0,'blocks':0,'payload_bytes':0}
            try:
                db.executescript('PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-2048;')
                initialize_archive(db,device_uuid)
                db.execute('PRAGMA journal_mode=WAL')
                max_id=db.execute('SELECT COALESCE(MAX(id),0) FROM events').fetchone()[0]
                resume_group=_get_maint(db,CHECKPOINT_GROUP_KEY)
                try:resume_after=int(_get_maint(db,CHECKPOINT_AFTER_KEY) or 0)
                except ValueError:resume_after=0
                if resume_group in KINDS:
                    start_idx=all_groups.index(resume_group)
                    ordered_groups=all_groups[start_idx:]+all_groups[:start_idx]
                    item['resumed_from']={'group':resume_group,'after':resume_after}
                else:
                    ordered_groups=all_groups
                    resume_after=0
                item['groups']={}
                month_incomplete=False
                for idx,group in enumerate(ordered_groups):
                    group_cpu=time.process_time();group_rows=0
                    after=resume_after if idx==0 and resume_group==group else 0
                    while True:
                        if expired():
                            _save_checkpoint(db,group,after)
                            item['checkpoint']={'group':group,'after':after}
                            month_incomplete=True
                            break
                        rows=candidate_rows(db,group,cutoff,max_id,after)
                        if not rows:break
                        item['payload_bytes']+=archive_rows(db,group,rows)
                        item['rows']+=len(rows);item['blocks']+=1;after=rows[-1][0]
                        group_rows+=len(rows)
                        _save_checkpoint(db,group,after)
                    item['groups'][group]={'rows':group_rows,'cpu_s':time.process_time()-group_cpu}
                    if month_incomplete:
                        report['incomplete']=True
                        break
                    # Group finished cleanly: advance checkpoint to the next group in this pass.
                    if idx+1<len(ordered_groups):
                        _save_checkpoint(db,ordered_groups[idx+1],0)
                if not month_incomplete:
                    _clear_checkpoint(db)
                # Bounded incremental vacuum on active INCREMENTAL DBs whenever significant freelist pages exist
                # (including zero-row passes after an earlier busy/expired pass).
                auto_vac=db.execute('PRAGMA auto_vacuum').fetchone()[0]
                if auto_vac==2 and not expired():
                    freelist_before=db.execute('PRAGMA freelist_count').fetchone()[0]
                    if freelist_before>1024:
                        try:
                            cur=db.execute('PRAGMA incremental_vacuum(2048)')
                            cur.fetchall()
                            freelist_after=db.execute('PRAGMA freelist_count').fetchone()[0]
                            item['incremental_vacuum_freed_pages']=max(0,freelist_before-freelist_after)
                        except sqlite3.OperationalError as err:
                            msg=str(err).lower()
                            if 'locked' in msg or 'busy' in msg:
                                item['incremental_vacuum_yielded']=True
                            else:
                                raise
                ckpt=db.execute('PRAGMA wal_checkpoint(PASSIVE)').fetchone()
                if ckpt:
                    item['wal_checkpoint']={'busy':ckpt[0],'log':ckpt[1],'checkpointed':ckpt[2]}
                # Reuse freed pages in the active file. Reclaim physical disk for
                # completed closed months whenever never compacted, dirty from prior/current pass, or new rows archived.
                compacted=_get_maint(db,'compacted')
                dirty=_get_maint(db,COMPACTION_DIRTY_KEY)=='1'
                if path.stem<current and not month_incomplete and (not compacted or dirty or item['rows']>0):
                    if expired():
                        report['incomplete']=True
                    else:
                        db.execute('VACUUM')
                        db.execute("INSERT OR REPLACE INTO archive_maintenance VALUES ('compacted',?)",(str(int(time.time())),))
                        db.execute('DELETE FROM archive_maintenance WHERE key=?',(COMPACTION_DIRTY_KEY,))
                        db.commit()
                        ckpt2=db.execute('PRAGMA wal_checkpoint(PASSIVE)').fetchone()
                        if ckpt2:
                            item['wal_checkpoint']={'busy':ckpt2[0],'log':ckpt2[1],'checkpointed':ckpt2[2]}
                        item['compacted']=True
            except (sqlite3.Error,ValueError) as error:
                report['success']=False;item['error']=str(error)
            finally:db.close()
            report['files'].append(item)
            if report['incomplete']:break
        report.update(completed_at=time.time(),wall_s=time.monotonic()-started,cpu_s=time.process_time()-cpu)
        descriptor,name=tempfile.mkstemp(prefix='.archive-status-',dir=directory)
        try:
            with os.fdopen(descriptor,'w') as file:
                json.dump(report,file);file.flush();os.fsync(file.fileno())
            os.replace(name,directory/'archive-status.json')
        finally:
            if os.path.exists(name):os.unlink(name)
    return report


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--directory',type=Path,required=True)
    p.add_argument('--device-uuid',required=True)
    p.add_argument('--parent-pid',type=int)
    p.add_argument('--max-seconds',type=float,default=120)
    args=p.parse_args();os.umask(0o077);os.nice(15)
    if args.max_seconds<=0:p.error('--max-seconds must be positive')
    # SIGTERM raises inside Python so open transactions roll back on shutdown.
    def stop(*_):raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM,stop)
    report=run(args.directory,args.device_uuid,args.max_seconds,args.parent_pid)
    print(json.dumps(report),flush=True)
    if not report['success']:raise SystemExit(1)


if __name__=='__main__':main()
