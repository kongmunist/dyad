"""Optional, read-only Energy Model counters; no administrator access or packages needed.

Private IOReport interface; unsupported hardware returns an explicit error. Only channels
with documented-in-the-counter energy units are interpreted, never guessed CLPC indices.
Binding/reference implementation: https://github.com/vladkens/macmon/blob/main/src/sources.rs
"""
import ctypes as C
import time


class EnergyModel:
    def __init__(self):
        self.cf = C.CDLL('/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation')
        self.io = C.CDLL('/usr/lib/libIOReport.dylib')
        def bind(lib, name, result, args):
            f = getattr(lib, name); f.restype = result; f.argtypes = args
        p, n = C.c_void_p, C.c_long
        bind(self.cf,'CFRelease',None,[p])
        bind(self.cf,'CFStringCreateWithCString',p,[p,C.c_char_p,C.c_uint])
        bind(self.cf,'CFStringGetCString',C.c_bool,[p,p,n,C.c_uint])
        bind(self.cf,'CFDictionaryGetValue',p,[p,p])
        bind(self.cf,'CFDictionaryCreateMutableCopy',p,[p,n,p])
        bind(self.cf,'CFDictionarySetValue',None,[p,p,p])
        bind(self.cf,'CFArrayCreateMutable',p,[p,n,p])
        bind(self.cf,'CFArrayAppendValue',None,[p,p])
        bind(self.cf,'CFArrayGetCount',n,[p])
        bind(self.cf,'CFArrayGetValueAtIndex',p,[p,n])
        bind(self.io,'IOReportCopyAllChannels',p,[C.c_uint64,C.c_uint64])
        bind(self.io,'IOReportCreateSubscription',p,[p,p,C.POINTER(p),C.c_uint64,p])
        bind(self.io,'IOReportCreateSamples',p,[p,p,p])
        bind(self.io,'IOReportCreateSamplesDelta',p,[p,p,p])
        for name in ('IOReportChannelGetGroup','IOReportChannelGetChannelName','IOReportChannelGetUnitLabel'):
            bind(self.io,name,p,[p])
        bind(self.io,'IOReportSimpleGetIntegerValue',C.c_int64,[p,C.c_int])
        self.key = self.cf.CFStringCreateWithCString(None,b'IOReportChannels',0x08000100)
        self.subscription = self.channels = self.previous = None
        all_channels = self.io.IOReportCopyAllChannels(0,0)
        if not all_channels: raise RuntimeError('IOReport channel discovery unavailable')
        selected = self.cf.CFArrayCreateMutable(None,0,C.addressof((C.c_byte*40).in_dll(self.cf,'kCFTypeArrayCallBacks')))
        requested = self.cf.CFDictionaryCreateMutableCopy(None,0,all_channels)
        try:
            for item in self.items(all_channels):
                if self.string(self.io.IOReportChannelGetGroup(item)) == 'Energy Model' and self.string(self.io.IOReportChannelGetChannelName(item)) in ('CPU Energy','GPU Energy','ANE','ANE Energy','DRAM','ISP','AVE') and self.string(self.io.IOReportChannelGetUnitLabel(item)).strip() in ('mJ','uJ','nJ'):
                    self.cf.CFArrayAppendValue(selected,item)
            if self.cf.CFArrayGetCount(selected) == 0: raise RuntimeError('No supported Energy Model channels on this Mac')
            self.cf.CFDictionarySetValue(requested,self.key,selected)
            subscribed = p()
            self.subscription = self.io.IOReportCreateSubscription(None,requested,C.byref(subscribed),0,None)
            self.channels = subscribed.value
            if not self.subscription or not self.channels: raise RuntimeError('Energy Model subscription unavailable')
        finally:
            self.cf.CFRelease(requested); self.cf.CFRelease(selected); self.cf.CFRelease(all_channels)
        self.read()

    def string(self,value):
        if not value: return ''
        buffer = C.create_string_buffer(1024)
        return buffer.value.decode() if self.cf.CFStringGetCString(value,buffer,len(buffer),0x08000100) else ''

    def items(self,sample):
        array = self.cf.CFDictionaryGetValue(sample,self.key)
        if not array: return
        for index in range(self.cf.CFArrayGetCount(array)):
            yield self.cf.CFArrayGetValueAtIndex(array,index)

    def read(self):
        current = self.io.IOReportCreateSamples(self.subscription,self.channels,None)
        now = time.monotonic()
        if not current: raise RuntimeError('Energy Model sample unavailable')
        result = {}
        if self.previous:
            delta = self.io.IOReportCreateSamplesDelta(self.previous,current,None)
            try:
                if not delta: raise RuntimeError('Energy Model delta unavailable')
                for item in self.items(delta):
                    name = self.string(self.io.IOReportChannelGetChannelName(item))
                    unit = self.string(self.io.IOReportChannelGetUnitLabel(item)).strip()
                    divisor = {'mJ':1e3,'uJ':1e6,'nJ':1e9}.get(unit)
                    if divisor:
                        result[name] = self.io.IOReportSimpleGetIntegerValue(item,0)/divisor/(now-self.previous_time)
            finally:
                if delta: self.cf.CFRelease(delta)
                self.cf.CFRelease(self.previous)
        self.previous, self.previous_time = current,now
        return result

    def close(self):
        for value in (self.previous,self.channels,self.subscription,self.key):
            if value: self.cf.CFRelease(value)
        self.previous = self.channels = self.subscription = self.key = None


if __name__ == '__main__':
    import json
    model=EnergyModel()
    try:
        time.sleep(2); print(json.dumps(model.read(),sort_keys=True))
    finally: model.close()
