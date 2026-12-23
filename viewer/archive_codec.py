"""Versioned, exact column blocks (ATB1 + ATB2). Bundled Zstd; no pip or NumPy dependency."""
import ctypes as C
import json
import math
import os
from pathlib import Path
import struct

HEADER=struct.Struct('<4sIHB')
I64=struct.Struct('<q')
U64=struct.Struct('<Q')
F64=struct.Struct('<d')
IMU_REC=struct.Struct('<IBiii')
IMU_XYZ=struct.Struct('<iii')
MAX_RAW=64*1024*1024
MAX_ROWS_V1=1024
MAX_ROWS_V2=4096
MAX_ROWS=MAX_ROWS_V2
MASK64=0xFFFFFFFFFFFFFFFF
SIGN64=1<<63
I64_MIN=-(1<<63)
I64_MAX=(1<<63)-1
COLS={'mouse':23,'imu':16,'metadata':13,'click_targets':13,'keys':13,'listening':13,'network':13}
DELTA_COLS={0,2,3,4,12}
RESIDUAL_SPECS={4:(3,1,1_000_000),12:(4,0,1)}
SCALE_MULTS={0:1,1:1_000_000}
_codec=None


class Codec:
    def __init__(self):
        here=Path(__file__).resolve()
        paths=[here.parents[2]/'Frameworks/libDyadZstd.dylib',
               here.parents[1]/'.build/release/libDyadZstd.dylib',
               here.parents[1]/'.build/debug/libDyadZstd.dylib']
        if os.environ.get('DYAD_ZSTD_LIBRARY'):paths.insert(0,Path(os.environ['DYAD_ZSTD_LIBRARY']))
        path=next((p for p in paths if p.is_file()),None)
        if path is None:raise ValueError('Bundled Zstd library is missing; rebuild/update Dyad')
        self.lib=C.CDLL(str(path))
        signatures={
            'ZSTD_createCCtx':([],C.c_void_p),
            'ZSTD_freeCCtx':([C.c_void_p],C.c_size_t),
            'ZSTD_CCtx_setParameter':([C.c_void_p,C.c_int,C.c_int],C.c_size_t),
            'ZSTD_compressBound':([C.c_size_t],C.c_size_t),
            'ZSTD_compress2':([C.c_void_p,C.c_void_p,C.c_size_t,C.c_void_p,C.c_size_t],C.c_size_t),
            'ZSTD_decompress':([C.c_void_p,C.c_size_t,C.c_void_p,C.c_size_t],C.c_size_t),
            'ZSTD_isError':([C.c_size_t],C.c_uint),
            'ZSTD_getErrorName':([C.c_size_t],C.c_char_p),
            'tracker_shuffle':([C.c_void_p,C.c_void_p,C.c_size_t,C.c_size_t,C.c_int],None),
            'tracker_imu_shuffle':([C.c_void_p,C.c_void_p,C.c_size_t,C.c_int],C.c_int)}
        for name,(args,result) in signatures.items():
            f=getattr(self.lib,name);f.argtypes=args;f.restype=result
        self.ctx=self.lib.ZSTD_createCCtx()
        if not self.ctx:raise MemoryError('Zstd context allocation failed')
        self.check(self.lib.ZSTD_CCtx_setParameter(self.ctx,100,19))
        self.check(self.lib.ZSTD_CCtx_setParameter(self.ctx,201,1))  # frame checksum

    def check(self,n):
        if self.lib.ZSTD_isError(n):raise ValueError(self.lib.ZSTD_getErrorName(n).decode())
        return n

    def compress_bound(self,size):
        if not 0<size<=MAX_RAW:raise ValueError('Invalid archive block size')
        return int(self.lib.ZSTD_compressBound(size))

    def compress(self,data):
        if len(data)>MAX_RAW:raise ValueError('Archive block exceeds size limit')
        out=C.create_string_buffer(self.lib.ZSTD_compressBound(len(data)))
        n=self.check(self.lib.ZSTD_compress2(self.ctx,out,len(out),data,len(data)))
        return out.raw[:n]

    def decompress(self,data,size):
        if not 0<size<=MAX_RAW:raise ValueError('Invalid archive block size')
        out=C.create_string_buffer(size)
        n=self.check(self.lib.ZSTD_decompress(out,size,data,len(data)))
        if n!=size:raise ValueError('Archive block size mismatch')
        return out.raw


def codec():
    global _codec
    if _codec is None:_codec=Codec()
    return _codec


def shuffle(data,width,reverse=False):
    if len(data)%width:raise ValueError('Partial shuffle record')
    out=C.create_string_buffer(len(data))
    codec().lib.tracker_shuffle(out,data,len(data)//width,width,reverse)
    return out.raw


def imu_planes(data,reverse=False):
    if reverse:
        if len(data)<4:raise ValueError('Truncated IMU planes')
        n=struct.unpack_from('<I',data)[0]
        if n*16+4+(n+7)//8!=len(data):raise ValueError('Invalid IMU plane lengths')
        size=n*17
    else:
        if len(data)%17:raise ValueError('Partial IMU sample')
        n=len(data)//17;size=n*16+4+(n+7)//8
    if size>MAX_RAW:raise ValueError('IMU block exceeds size limit')
    out=C.create_string_buffer(size)
    if codec().lib.tracker_imu_shuffle(out,data,n,reverse):raise ValueError('Unknown IMU sensor')
    return out.raw


def uint(out,n):
    if not 0<=n<=MAX_RAW:raise ValueError('Invalid frame length')
    while n>=128:out.append((n&127)|128);n>>=7
    out.append(n)


class Reader:
    def __init__(self,data,strict_varint=False):self.data=data;self.pos=0;self.strict_varint=strict_varint
    def take(self,n):
        if n<0 or self.pos+n>len(self.data):raise ValueError('Truncated archive block')
        out=self.data[self.pos:self.pos+n];self.pos+=n;return out
    def uint(self):
        n=0
        for shift in range(0,35,7):
            b=self.take(1)[0];n|=(b&127)<<shift
            if b<128:
                if self.strict_varint and shift>0 and b==0:raise ValueError('Non-minimal varint')
                if n>MAX_RAW:raise ValueError('Oversized frame length')
                return n
        raise ValueError('Oversized varint')


def _is_i64(v):
    return type(v) is int and I64_MIN<=v<=I64_MAX


def _encode_i64_delta(out,values):
    if not values:return
    out.extend(I64.pack(values[0]))
    if len(values)==1:return
    prev=values[0]
    deltas=[]
    for v in values[1:]:
        d=((v-prev+SIGN64)&MASK64)-SIGN64
        deltas.append(((d<<1)^(d>>63))&MASK64)
        prev=v
    out.extend(shuffle(b''.join(U64.pack(x) for x in deltas),8))


def _decode_i64_delta(r,count):
    if not count:return []
    first=I64.unpack(r.take(8))[0]
    if count==1:return [first]
    raw=shuffle(r.take((count-1)*8),8,True)
    out=[first];prev=first
    for (zz,) in U64.iter_unpack(raw):
        d=(zz>>1)^-(zz&1)
        prev=((prev+d+SIGN64)&MASK64)-SIGN64
        out.append(prev)
    return out


def _encode_f64_q8(out,values):
    count=len(values)
    q_vals=[];escapes=bytearray();esc_bitmap=bytearray((count+7)//8);esc_count=0;prev_q=0
    for i,v in enumerate(values):
        if math.isfinite(v) and abs(v)<(1<<50):
            q=round(v*256.0)
            if F64.pack(q/256.0)==F64.pack(v):
                q_vals.append(q);prev_q=q
                continue
        esc_bitmap[i//8]|=1<<(i%8)
        esc_count+=1
        escapes.extend(F64.pack(v))
        q_vals.append(prev_q)
    uint(out,esc_count)
    if esc_count:
        out.extend(esc_bitmap)
        out.extend(escapes)
    _encode_i64_delta(out,q_vals)


def _decode_f64_q8(r,count):
    esc_count=r.uint()
    if esc_count>count:raise ValueError('Invalid float escape count')
    esc_bitmap=None;esc_iter=None
    if esc_count:
        esc_bitmap=r.take((count+7)//8)
        if count%8 and esc_bitmap[-1]>>(count%8):raise ValueError('Invalid float escape bitmap')
        if sum(bin(b).count('1') for b in esc_bitmap)!=esc_count:raise ValueError('Float escape count mismatch')
        esc_iter=(x[0] for x in F64.iter_unpack(r.take(esc_count*8)))
    q_vals=_decode_i64_delta(r,count)
    if not esc_count:return [q/256.0 for q in q_vals]
    return [next(esc_iter) if esc_bitmap[i//8]&(1<<(i%8)) else q/256.0 for i,q in enumerate(q_vals)]


def _encode_imu_v2(out,present):
    blob=b''.join(present)
    if len(blob)%17:raise ValueError('Partial IMU sample')
    has_gyro=False;gyro_low5=0
    for _,usage,x,y,z in IMU_REC.iter_unpack(blob):
        if usage==9:
            has_gyro=True
            gyro_low5|=(x&0x1F)|(y&0x1F)|(z&0x1F)
            if gyro_low5:break
    flags=1 if (has_gyro and gyro_low5==0) else 0
    if flags:
        shifted=bytearray(blob)
        for off in range(0,len(blob),17):
            if blob[off+4]==9:
                x,y,z=IMU_XYZ.unpack_from(blob,off+5)
                IMU_XYZ.pack_into(shifted,off+5,x>>5,y>>5,z>>5)
        packed=imu_planes(bytes(shifted))
    else:
        packed=imu_planes(blob)
    out.append(flags)
    for v in present:uint(out,len(v))
    uint(out,len(packed))
    out.extend(packed)


def _decode_imu_v2(r,count):
    flags=r.take(1)[0]
    if flags not in (0,1):raise ValueError('Unsupported IMU v2 flags')
    lengths=[r.uint() for _ in range(count)]
    raw=imu_planes(r.take(r.uint()),True)
    if len(raw)!=sum(lengths):raise ValueError('IMU chunk boundary mismatch')
    if flags&1:
        restored=bytearray(raw)
        lim=1<<26
        for off in range(0,len(raw),17):
            if raw[off+4]==9:
                x,y,z=IMU_XYZ.unpack_from(raw,off+5)
                if not (-lim<=x<lim and -lim<=y<lim and -lim<=z<lim):raise ValueError('Corrupt shifted IMU sample')
                IMU_XYZ.pack_into(restored,off+5,x<<5,y<<5,z<<5)
        raw=bytes(restored)
    values=[];pos=0
    for length in lengths:
        if length%17:raise ValueError('Partial IMU chunk')
        values.append(raw[pos:pos+length]);pos+=length
    return values


def _format_detail(tag,et,kt,sp,ss,hn,fb,pr,flag_val,src_ns):
    if tag==1:
        return f'{{"event_type":{et},"keyboard_type":{kt},"source_pid":{sp},"source_state_id":{ss}}}'
    if tag==2:
        return f'{{"down_source_ns":{src_ns-hn},"event_type":{et},"hold_ns":{hn},"keyboard_type":{kt},"pairing_status":"paired","source_pid":{sp},"source_state_id":{ss}}}'
    if tag==3:
        return f'{{"event_type":{et},"flags_after":{flag_val},"flags_before":{fb},"keyboard_type":{kt},"source_pid":{sp},"source_state_id":{ss}}}'
    if tag==4:
        return f'{{"pressure":{pr},"source_pid":{sp},"source_state_id":{ss}}}'
    if tag==5:
        return f'{{"down_source_ns":{src_ns-hn},"hold_ns":{hn},"pairing_status":"paired","pressure":{pr},"source_pid":{sp},"source_state_id":{ss}}}'
    raise ValueError('Unknown detail tag')


def _encode_detail_v2(out,present_items):
    """Encode structured key/mouse JSON details with exact string-match verification and raw UTF-8 escape."""
    tags=bytearray()
    ets=[];kts=[];sps=[];sss=[];hns=[];fbs=[];prs=[];raws=[]
    for s,flag_val,src_ns in present_items:
        tag=0
        if s and s[0]=='{' and s[-1]=='}':
            try:obj=json.loads(s)
            except (ValueError,RecursionError):obj=None
            if type(obj) is dict:
                nkeys=len(obj)
                if nkeys==4 and 'event_type' in obj and 'keyboard_type' in obj and 'source_pid' in obj and 'source_state_id' in obj:
                    et,kt,sp,ss=obj['event_type'],obj['keyboard_type'],obj['source_pid'],obj['source_state_id']
                    if _is_i64(et) and _is_i64(kt) and _is_i64(sp) and _is_i64(ss):
                        if _format_detail(1,et,kt,sp,ss,0,0,0,flag_val,src_ns)==s:
                            tag=1;ets.append(et);kts.append(kt);sps.append(sp);sss.append(ss)
                elif nkeys==7 and type(src_ns) is int and obj.get('pairing_status')=='paired' and 'down_source_ns' in obj and 'hold_ns' in obj and 'event_type' in obj and 'keyboard_type' in obj and 'source_pid' in obj and 'source_state_id' in obj:
                    et,kt,sp,ss,hn=obj['event_type'],obj['keyboard_type'],obj['source_pid'],obj['source_state_id'],obj['hold_ns']
                    if _is_i64(et) and _is_i64(kt) and _is_i64(sp) and _is_i64(ss) and _is_i64(hn):
                        if _format_detail(2,et,kt,sp,ss,hn,0,0,flag_val,src_ns)==s:
                            tag=2;ets.append(et);kts.append(kt);sps.append(sp);sss.append(ss);hns.append(hn)
                elif nkeys==6 and type(flag_val) is int and 'flags_after' in obj and 'flags_before' in obj and 'event_type' in obj and 'keyboard_type' in obj and 'source_pid' in obj and 'source_state_id' in obj:
                    et,kt,sp,ss,fb=obj['event_type'],obj['keyboard_type'],obj['source_pid'],obj['source_state_id'],obj['flags_before']
                    if _is_i64(et) and _is_i64(kt) and _is_i64(sp) and _is_i64(ss) and _is_i64(fb):
                        if _format_detail(3,et,kt,sp,ss,0,fb,0,flag_val,src_ns)==s:
                            tag=3;ets.append(et);kts.append(kt);sps.append(sp);sss.append(ss);fbs.append(fb)
                elif nkeys==3 and 'pressure' in obj and 'source_pid' in obj and 'source_state_id' in obj:
                    pr,sp,ss=obj['pressure'],obj['source_pid'],obj['source_state_id']
                    if _is_i64(pr) and _is_i64(sp) and _is_i64(ss):
                        if _format_detail(4,0,0,sp,ss,0,0,pr,flag_val,src_ns)==s:
                            tag=4;prs.append(pr);sps.append(sp);sss.append(ss)
                elif nkeys==6 and type(src_ns) is int and obj.get('pairing_status')=='paired' and 'down_source_ns' in obj and 'hold_ns' in obj and 'pressure' in obj and 'source_pid' in obj and 'source_state_id' in obj:
                    pr,sp,ss,hn=obj['pressure'],obj['source_pid'],obj['source_state_id'],obj['hold_ns']
                    if _is_i64(pr) and _is_i64(sp) and _is_i64(ss) and _is_i64(hn):
                        if _format_detail(5,0,0,sp,ss,hn,0,pr,flag_val,src_ns)==s:
                            tag=5;prs.append(pr);sps.append(sp);sss.append(ss);hns.append(hn)
        tags.append(tag)
        if tag==0:
            raws.append(s.encode('utf-8'))
    out.extend(tags)
    for arr in (ets,kts,sps,sss,hns,fbs,prs):
        if arr:out.extend(shuffle(b''.join(I64.pack(v) for v in arr),8))
    for b in raws:
        uint(out,len(b));out.extend(b)


def _decode_detail_v2_raw(r,count):
    tags=r.take(count)
    if any(t>5 for t in tags):raise ValueError('Unknown structured detail tag')
    n_et=sum(1 for t in tags if t in (1,2,3))
    n_sp=sum(1 for t in tags if t in (1,2,3,4,5))
    n_hn=sum(1 for t in tags if t in (2,5))
    n_fb=sum(1 for t in tags if t==3)
    n_pr=sum(1 for t in tags if t in (4,5))
    n_raw=sum(1 for t in tags if t==0)
    def take_i64(k):
        if not k:return iter(())
        return (x[0] for x in I64.iter_unpack(shuffle(r.take(k*8),8,True)))
    ets=take_i64(n_et);kts=take_i64(n_et);sps=take_i64(n_sp);sss=take_i64(n_sp)
    hns=take_i64(n_hn);fbs=take_i64(n_fb);prs=take_i64(n_pr)
    raws=iter([r.take(r.uint()).decode('utf-8') for _ in range(n_raw)])
    items=[]
    for t in tags:
        if t==0:items.append((0,next(raws)))
        elif t==1:items.append((1,next(ets),next(kts),next(sps),next(sss)))
        elif t==2:items.append((2,next(ets),next(kts),next(sps),next(sss),next(hns)))
        elif t==3:items.append((3,next(ets),next(kts),next(sps),next(sss),next(fbs)))
        elif t==4:items.append((4,next(prs),next(sps),next(sss)))
        elif t==5:items.append((5,next(prs),next(sps),next(sss),next(hns)))
    return items


def _materialize_detail_v2(bitmap,items,flags_col,source_ns_col,n):
    it=iter(items);out=[]
    for i in range(n):
        if not (bitmap[i//8]&(1<<(i%8))):
            out.append(None);continue
        item=next(it);t=item[0]
        if t==0:out.append(item[1])
        elif t==1:out.append(_format_detail(1,item[1],item[2],item[3],item[4],0,0,0,None,None))
        elif t==2:
            src=source_ns_col[i]
            if type(src) is not int:raise ValueError('Missing source_ns for structured detail')
            out.append(_format_detail(2,item[1],item[2],item[3],item[4],item[5],0,0,None,src))
        elif t==3:
            fl=flags_col[i]
            if type(fl) is not int:raise ValueError('Missing flags for structured detail')
            out.append(_format_detail(3,item[1],item[2],item[3],item[4],0,item[5],0,fl,None))
        elif t==4:out.append(_format_detail(4,0,0,item[2],item[3],0,0,item[1],None,None))
        elif t==5:
            src=source_ns_col[i]
            if type(src) is not int:raise ValueError('Missing source_ns for structured detail')
            out.append(_format_detail(5,0,0,item[2],item[3],item[4],0,item[1],None,src))
    return out


def pack_v1(rows,group):
    n=len(rows);cols=COLS[group]
    if not 0<n<=MAX_ROWS_V1 or any(len(r)!=cols for r in rows):raise ValueError('Invalid archive shape')
    out=bytearray(HEADER.pack(b'ATB1',n,cols,2 if group=='imu' else 0))
    for col in range(cols):
        values=[r[col] for r in rows];present=[v for v in values if v is not None]
        typ=0 if not present else {int:1,float:2,str:3,bytes:4}.get(type(present[0]))
        if typ is None or any(type(v)!=type(present[0]) for v in present):raise ValueError('Mixed column types')
        if group=='imu' and col==15:typ=5
        out.append(typ);bitmap=bytearray((n+7)//8)
        for i,v in enumerate(values):
            if v is not None:bitmap[i//8]|=1<<(i%8)
        out.extend(bitmap)
        if typ in (1,2):
            fmt=I64 if typ==1 else F64
            out.extend(shuffle(b''.join(fmt.pack(v) for v in present),8))
        elif typ==5:
            for v in present:uint(out,len(v))
            data=imu_planes(b''.join(present));uint(out,len(data));out.extend(data)
        else:
            for v in present:
                data=v.encode('utf-8') if typ==3 else v
                uint(out,len(data));out.extend(data)
        if len(out)>MAX_RAW:raise ValueError('Archive block exceeds size limit')
    return bytes(out)


def pack_v2(rows,group):
    n=len(rows);cols=COLS[group]
    if not 0<n<=MAX_ROWS_V2 or any(len(r)!=cols for r in rows):raise ValueError('Invalid archive shape')
    out=bytearray(HEADER.pack(b'ATB2',n,cols,2 if group=='imu' else 0))
    col_values=[[r[c] for r in rows] for c in range(cols)]
    for col in range(cols):
        values=col_values[col];present=[v for v in values if v is not None]
        base_typ=0 if not present else {int:1,float:2,str:3,bytes:4}.get(type(present[0]))
        if base_typ is None or any(type(v)!=type(present[0]) for v in present):raise ValueError('Mixed column types')
        bitmap=bytearray((n+7)//8)
        for i,v in enumerate(values):
            if v is not None:bitmap[i//8]|=1<<(i%8)
        typ=base_typ
        res_spec=None
        if group=='imu' and col==15:
            if base_typ!=4:raise ValueError('Invalid IMU samples column type')
            typ=9
        elif group=='mouse' and col in (13,14) and base_typ==2:
            typ=8
        elif group in ('keys','mouse') and col==8 and base_typ==3:
            typ=10
        elif base_typ==1 and col in RESIDUAL_SPECS:
            ref_col,scale_tag,mult=RESIDUAL_SPECS[col]
            ref_vals=col_values[ref_col]
            if all(type(ref_vals[i]) is int for i,v in enumerate(values) if v is not None):
                typ=7;res_spec=(ref_col,scale_tag,mult)
            else:
                typ=6
        elif base_typ==1 and col in DELTA_COLS:
            typ=6
        out.append(typ);out.extend(bitmap)
        if typ==0:
            pass
        elif typ in (1,2):
            fmt=I64 if typ==1 else F64
            out.extend(shuffle(b''.join(fmt.pack(v) for v in present),8))
        elif typ==6:
            _encode_i64_delta(out,present)
        elif typ==7:
            ref_col,scale_tag,mult=res_spec
            ref_vals=col_values[ref_col]
            out.append(ref_col);out.append(scale_tag)
            residuals=[((values[i]-ref_vals[i]*mult+SIGN64)&MASK64)-SIGN64 for i in range(n) if values[i] is not None]
            _encode_i64_delta(out,residuals)
        elif typ==8:
            _encode_f64_q8(out,present)
        elif typ==9:
            _encode_imu_v2(out,present)
        elif typ==10:
            flags_col=col_values[10];src_col=col_values[12]
            present_items=[(values[i],flags_col[i],src_col[i]) for i in range(n) if values[i] is not None]
            _encode_detail_v2(out,present_items)
        else:
            for v in present:
                data=v.encode('utf-8') if typ==3 else v
                uint(out,len(data));out.extend(data)
        if len(out)>MAX_RAW:raise ValueError('Archive block exceeds size limit')
    return bytes(out)


def pack(rows,group,version=2):
    if version==1:return pack_v1(rows,group)
    if version==2:return pack_v2(rows,group)
    raise ValueError('Unsupported archive codec version')


def unpack(data,group,expected_version=None):
    if len(data)>MAX_RAW:raise ValueError('Archive block exceeds size limit')
    r=Reader(data);magic,n,cols,mode=HEADER.unpack(r.take(HEADER.size))
    if magic==b'ATB1':version=1;max_rows=MAX_ROWS_V1
    elif magic==b'ATB2':version=2;max_rows=MAX_ROWS_V2;r.strict_varint=True
    else:raise ValueError('Unsupported archive block')
    if expected_version is not None and version!=expected_version:
        raise ValueError('Archive block codec version mismatch')
    if not 0<n<=max_rows or cols!=COLS[group] or mode!=(2 if group=='imu' else 0):
        raise ValueError('Unsupported archive block')
    columns=[];deferred_detail=None
    for col in range(cols):
        typ=r.take(1)[0];bitmap=r.take((n+7)//8)
        if n%8 and bitmap[-1]>>(n%8):raise ValueError('Invalid null bitmap')
        count=sum(bin(b).count('1') for b in bitmap)
        if typ==0 and count:raise ValueError('Non-null untyped column')
        if version==1 and typ>5:raise ValueError('Unknown archive column type')
        if typ in (1,2):
            fmt=I64 if typ==1 else F64
            values=[x[0] for x in fmt.iter_unpack(shuffle(r.take(count*8),8,True))]
        elif typ==5:
            if group!='imu' or col!=15:raise ValueError('Unexpected IMU column')
            lengths=[r.uint() for _ in range(count)]
            raw=imu_planes(r.take(r.uint()),True)
            if len(raw)!=sum(lengths):raise ValueError('IMU chunk boundary mismatch')
            values=[];pos=0
            for length in lengths:
                if length%17:raise ValueError('Partial IMU chunk')
                values.append(raw[pos:pos+length]);pos+=length
        elif typ in (0,3,4):
            values=[r.take(r.uint()) for _ in range(count)]
            if typ==3:values=[v.decode('utf-8') for v in values]
        elif typ==6:
            values=_decode_i64_delta(r,count)
        elif typ==7:
            ref_col=r.take(1)[0];scale_tag=r.take(1)[0]
            spec=RESIDUAL_SPECS.get(col)
            if spec is None or spec[0]!=ref_col or spec[1]!=scale_tag:
                raise ValueError('Invalid residual column reference')
            mult=spec[2];ref_vals=columns[ref_col]
            if ref_vals is None:raise ValueError('Invalid residual column reference')
            residuals=_decode_i64_delta(r,count)
            it_res=iter(residuals);values=[]
            for i in range(n):
                if bitmap[i//8]&(1<<(i%8)):
                    rv=ref_vals[i]
                    if type(rv) is not int:raise ValueError('Missing residual reference')
                    values.append(((next(it_res)+rv*mult+SIGN64)&MASK64)-SIGN64)
        elif typ==8:
            if group!='mouse' or col not in (13,14):raise ValueError('Unexpected Q8 float column')
            values=_decode_f64_q8(r,count)
        elif typ==9:
            if group!='imu' or col!=15:raise ValueError('Unexpected IMU v2 column')
            values=_decode_imu_v2(r,count)
        elif typ==10:
            if group not in ('keys','mouse') or col!=8:raise ValueError('Unexpected structured detail column')
            deferred_detail=(bitmap,_decode_detail_v2_raw(r,count))
            columns.append(None)
            continue
        else:
            raise ValueError('Unknown archive column type')
        it=iter(values);columns.append([next(it) if bitmap[i//8]&(1<<(i%8)) else None for i in range(n)])
    if r.pos!=len(data):raise ValueError('Trailing archive bytes')
    if deferred_detail is not None:
        bitmap,items=deferred_detail
        columns[8]=_materialize_detail_v2(bitmap,items,columns[10],columns[12],n)
    return list(zip(*columns))


def exact(a,b):
    return len(a)==len(b) and all(len(x)==len(y) and all(type(v)==type(w) and
        (F64.pack(v)==F64.pack(w) if type(v)==float else v==w) for v,w in zip(x,y)) for x,y in zip(a,b))
