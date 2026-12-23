'use strict';
const $ = id => document.getElementById(id);
const key = 'dyad-viewer-token';
if (location.hash.length > 1) { sessionStorage.setItem(key, location.hash.slice(1)); history.replaceState(null, '', location.pathname+(location.search||'')); }
const token = sessionStorage.getItem(key);
const palette = ['#0d9488','#2563eb','#7c3aed','#db2777','#d97706','#0284c7','#059669','#e11d48','#4f46e5','#ea580c','#0891b2','#9333ea'];
const colorCache = new Map();
const fmtTime = new Intl.DateTimeFormat(undefined, {hour:'2-digit',minute:'2-digit',second:'2-digit'});
const fmtWindowTime = new Intl.DateTimeFormat(undefined, {hour:'2-digit',minute:'2-digit',second:'2-digit',fractionalSecondDigits:3});
const fmtAxisTime = new Intl.DateTimeFormat(undefined, {hour:'numeric',minute:'2-digit'});
const fmtAxisDateTime = new Intl.DateTimeFormat(undefined, {month:'numeric',day:'numeric',hour:'numeric'});
let snapshot = null, busy = false, selection = null, displayEnd = null, zoom = 1;
let customRange=null;
let selectedRange='day', track=null, sectionTrack=null, focusTrack=null, nowLine=null, lastPaintScroll=null, lastPaintedSlice='', paintQueued=false, lastLoadedAt=0, lastRangeKey='', renderedEnd=null, pendingRefresh=false;
let lastTotalsKey='', lastSummaryKey='', lastLegendKey='', lastRecentKey='', lastAxisKey='', lastTimelineKey='';
let cachedSections=[], sectionEditorEl=null;
let colorByFocus=localStorage.getItem('dyad-timeline-color-focus')==='1';
let focusBucketMap=new Map();
let availableDevices=[], selectedDevices=null, deviceMenuEl=null, lastLanesKey='';
let includeSystemUI=localStorage.getItem('dyad-timeline-system-ui')!=='0';
try{
 const savedDevs=JSON.parse(localStorage.getItem('dyad-timeline-devices')||'null');
 if(Array.isArray(savedDevs)&&savedDevs.length&&savedDevs.every(v=>typeof v==='string'&&v.trim()))selectedDevices=savedDevs;
}catch(_err){}

function focusColorForScore(score){
 if(score>=85)return '#10b981';
 if(score>=70)return '#22c55e';
 if(score>=52)return '#eab308';
 if(score>=38)return '#f97316';
 return '#f43f5e';
}
function focusBucketForSegment(seg){
 if(!focusBucketMap.size)return null;
 const mid=Math.floor((seg.start+seg.end)/2);
 return focusBucketMap.get(Math.floor(mid/300000))||focusBucketMap.get(Math.floor(seg.start/300000))||null;
}

const SECTION_STYLES={
 Engineering:{accent:'#38bdf8',bg:'rgba(14,165,233,0.16)',hover:'rgba(14,165,233,0.26)'},
 Writing:{accent:'#a78bfa',bg:'rgba(139,92,246,0.16)',hover:'rgba(139,92,246,0.26)'},
 Research:{accent:'#34d399',bg:'rgba(16,185,129,0.16)',hover:'rgba(16,185,129,0.26)'},
 Comms:{accent:'#fbbf24',bg:'rgba(245,158,11,0.16)',hover:'rgba(245,158,11,0.26)'},
 Drift:{accent:'#fb7185',bg:'rgba(244,63,94,0.17)',hover:'rgba(244,63,94,0.27)'},
 Ops:{accent:'#94a3b8',bg:'rgba(148,163,184,0.15)',hover:'rgba(148,163,184,0.24)'},
};
const SECTION_PRESETS=['Deep Work','Engineering','Writing','Comms','Research','Meeting','Admin','Break'];

function classifySection(seg){
 const app=String(seg.context?.app||'').toLowerCase();
 const host=String(seg.context?.url||'').toLowerCase();
 const title=String(seg.context?.title||'').toLowerCase();
 if(/youtube|twitter|x\.com|reddit|instagram|tiktok|netflix|twitch|jstris|tetr\.io|openfront|chess\.com|123movies/.test(host)||/^x$|youtube|instagram|tiktok|steam|vlc|spotify|iphone mirroring/.test(app))return 'Drift';
 if(/ghostty|cursor|code|pycharm|xcode|kicad|pcbnew|plasticity|terminal|iterm|claude|chatgpt|sublime/.test(app)||/github\.com|onshape\.com|localhost|127\.0\.0\.1|runpod|cloudflare/.test(host))return 'Engineering';
 if(/obsidian|keynote|figma|notes|pages|granola/.test(app)||/docs\.google|overleaf|studio\.youtube/.test(host))return 'Writing';
 if(/messages|beeper|superhuman|wechat|slack|discord|signal|whatsapp|telegram|mail|zoom|meet|phone call|phone|google voice|facetime/.test(app)||/mail\.google|meet\.google|slack\.com|discord\.com/.test(host))return 'Comms';
 if(/wikipedia|arxiv|perplexity|substack|scholar\.google|google\.com\/search/.test(host)||/preview|books|kindle|pleco/.test(app))return 'Research';
 if(/calendar|finder|mercury|stripe|pirateship|gusto|photos|settings|wallet|clock|camera|maps|uber|lyft|waymo|lock screen|control center|home screen|screenshot/.test(app)||/mercury\.com|stripe\.com|pirateship|gusto|calendar\.google/.test(host))return 'Ops';
 if(/chrome|safari|mullvad|arc|opera|brave|duckduckgo/.test(app)){
  if(/youtube|twitter|reddit|instagram/.test(title))return 'Drift';
  return 'Research';
 }
 return 'Ops';
}

function buildSections(segments, customLabels){
 const raw=[];
 for(const seg of segments||[]){
  if(!seg.context?.app)continue;
  const cat=classifySection(seg);
  const last=raw[raw.length-1];
  if(last&&last.category===cat&&seg.start-last.end<=180000){
   last.end=Math.max(last.end,seg.end);
   last.apps.set(seg.context.app,(last.apps.get(seg.context.app)||0)+(seg.end-seg.start));
  }else{
   const apps=new Map();apps.set(seg.context.app,seg.end-seg.start);
   raw.push({start:seg.start,end:seg.end,category:cat,apps});
  }
 }
 // Bridge brief (<2m) single-app detours sandwiched between identical categories.
 const merged=[];
 for(let i=0;i<raw.length;i++){
  const cur=raw[i],prev=merged[merged.length-1],next=raw[i+1];
  if(prev&&next&&prev.category===next.category&&(cur.end-cur.start)<120000&&cur.start-prev.end<=120000&&next.start-cur.end<=120000){
   prev.end=next.end;
   for(const [a,ms]of cur.apps)prev.apps.set(a,(prev.apps.get(a)||0)+ms);
   for(const [a,ms]of next.apps)prev.apps.set(a,(prev.apps.get(a)||0)+ms);
   i++;
  }else if(prev&&prev.category===cur.category&&cur.start-prev.end<=180000){
   prev.end=Math.max(prev.end,cur.end);
   for(const [a,ms]of cur.apps)prev.apps.set(a,(prev.apps.get(a)||0)+ms);
  }else{
   merged.push(cur);
  }
 }
 const labels=Array.isArray(customLabels)?customLabels:[];
 return merged.filter(sec=>sec.end>sec.start).map(sec=>{
  let topApp='',topMs=-1;
  for(const [a,ms]of sec.apps){if(ms>topMs){topMs=ms;topApp=a;}}
  const autoLabel=topApp?`${sec.category} · ${topApp}`:sec.category;
  const match=labels.find(l=>Math.abs(l.start-sec.start)<=60000&&Math.abs(l.end-sec.end)<=60000)
   ||labels.find(l=>{const ov=Math.min(l.end,sec.end)-Math.max(l.start,sec.start);return ov>0&&ov/(sec.end-sec.start)>=0.6;});
  return {start:sec.start,end:sec.end,category:sec.category,topApp,autoLabel,customLabel:match?.label||'',label:match?.label||autoLabel};
 });
}

function closeSectionEditor(){
 if(sectionEditorEl){sectionEditorEl.remove();sectionEditorEl=null;}
}

async function saveSectionLabel(sec, value){
 const clean=String(value||'').trim();
 if(!snapshot)return;
 const existing=(snapshot.section_labels||[]).filter(l=>!(Math.abs(l.start-sec.start)<=60000&&Math.abs(l.end-sec.end)<=60000));
 if(clean)existing.push({start:sec.start,end:sec.end,label:clean});
 snapshot.section_labels=existing;
 cachedSections=buildSections(snapshot.segments,snapshot.section_labels);
 lastPaintedSlice='';paintVisibleTimeline(true);
 if(token){
  try{
   const res=await fetch('/api/labels',{method:'POST',headers:{Authorization:'Bearer '+token,'Content-Type':'application/json'},body:JSON.stringify({start:sec.start,end:sec.end,label:clean})});
   if(res.ok){const data=await res.json();if(Array.isArray(data.labels))snapshot.section_labels=data.labels;}
  }catch(_err){}
 }
}

function openSectionEditor(sec, anchorEl){
 closeSectionEditor();
 const pop=element('div',undefined,'section-editor');
 const head=element('div',undefined,'section-editor-head');
 head.append(element('span','Label section'),element('span',`${fmtAxisTime.format(sec.start)}–${fmtAxisTime.format(sec.end)} (${duration(sec.end-sec.start)})`));
 const input=document.createElement('input');
 input.type='text';input.placeholder=sec.autoLabel;input.value=sec.customLabel||'';input.maxLength=120;
 const presets=element('div',undefined,'section-editor-presets');
 for(const name of SECTION_PRESETS){
  const chip=element('button',name);chip.type='button';
  chip.onclick=()=>{input.value=name;input.focus();};
  presets.append(chip);
 }
 const actions=element('div',undefined,'section-editor-actions');
 const cancelBtn=element('button','Cancel');cancelBtn.type='button';cancelBtn.onclick=closeSectionEditor;
 const clearBtn=element('button','Reset');clearBtn.type='button';clearBtn.onclick=()=>{closeSectionEditor();saveSectionLabel(sec,'');};
 const saveBtn=element('button','Save','primary');saveBtn.type='button';saveBtn.onclick=()=>{const v=input.value;closeSectionEditor();saveSectionLabel(sec,v);};
 actions.append(clearBtn,cancelBtn,saveBtn);
 input.onkeydown=e=>{if(e.key==='Enter'){e.preventDefault();saveBtn.click();}else if(e.key==='Escape'){e.preventDefault();closeSectionEditor();}};
 pop.append(head,input,presets,actions);
 document.body.append(pop);
 sectionEditorEl=pop;
 const rect=anchorEl.getBoundingClientRect();
 const left=Math.max(10,Math.min(rect.left-276,window.innerWidth-280));
 const top=Math.max(10,Math.min(rect.top,window.innerHeight-pop.offsetHeight-12));
 pop.style.left=left+'px';pop.style.top=top+'px';
 input.focus();input.select();
}
document.addEventListener('pointerdown',e=>{
 if(sectionEditorEl&&!sectionEditorEl.contains(e.target)&&!e.target.closest?.('.section-block'))closeSectionEditor();
 if(deviceMenuEl&&!deviceMenuEl.contains(e.target)&&!e.target.closest?.('#deviceButton'))closeDeviceMenu();
});
function formatShortCount(n){return n>=1000?(n/1000).toFixed(1).replace(/\.0$/,'')+'k':String(n);}
function activeDeviceEntries(){
 if(!availableDevices.length)return [];
 const ids=selectedDevices&&selectedDevices.length?new Set(selectedDevices):null;
 const matched=ids?availableDevices.filter(d=>ids.has(d.device_uuid)):availableDevices.filter(d=>d.default_selected!==false);
 return matched.length?matched:[availableDevices[0]];
}
function activeTimelineLanes(){
 const devs=activeDeviceEntries();
 if(devs.length>=2)return devs.map(d=>({id:d.device_uuid,name:d.device_name,kind:d.kind||'macos'}));
 if(devs.length===1)return [{id:devs[0].device_uuid,name:devs[0].device_name,kind:devs[0].kind||'macos'}];
 // Fallback when available_devices isn't provided (e.g. unit tests / legacy payload).
 const seen=new Map();
 for(const seg of snapshot?.segments||[]){
  if(!seg.device_id||seen.has(seg.device_id))continue;
  seen.set(seg.device_id,{id:seg.device_id,name:seg.device_name||seg.device_id,kind:seg.device_kind||'macos'});
 }
 return [...seen.values()];
}
function saveDeviceSelection(ids){
 selectedDevices=ids&&ids.length?[...ids]:null;
 if(selectedDevices)localStorage.setItem('dyad-timeline-devices',JSON.stringify(selectedDevices));
 else localStorage.removeItem('dyad-timeline-devices');
 renderDeviceButton();
 refresh(true);
}
function closeDeviceMenu(){
 if(deviceMenuEl){deviceMenuEl.remove();deviceMenuEl=null;}
 $('deviceButton')?.setAttribute('aria-expanded','false');
}
function renderDeviceButton(){
 const picker=$('devicePicker'),btn=$('deviceButton');
 if(!picker||!btn)return;
 if(availableDevices.length<=1){picker.hidden=true;closeDeviceMenu();return;}
 picker.hidden=false;
 const active=activeDeviceEntries();
 const hasRemote=active.some(d=>d.source==='biome'||d.kind==='ios');
 btn.classList?.toggle?.('has-remote',hasRemote);
 const labelText=active.length===1?active[0].device_name:active.length===2?`${active[0].device_name} + ${active[1].device_name}`:`${active.length} devices`;
 const dot=element('span',undefined,'device-dot'+(active.length===1&&active[0].kind==='ios'?' is-ios':hasRemote?' is-ios':''));
 const caret=element('span','▾','device-button-caret');
 btn.replaceChildren(dot,document.createTextNode(labelText),caret);
 btn.title='Choose which device(s) to show on the timeline';
}
function openDeviceMenu(){
 const btn=$('deviceButton');
 if(!btn||availableDevices.length<=1)return;
 if(deviceMenuEl){closeDeviceMenu();return;}
 const activeSet=new Set(activeDeviceEntries().map(d=>d.device_uuid));
 const menu=element('div',undefined,'device-menu');
 menu.id='deviceMenu';
 menu.setAttribute('role','dialog');
 menu.setAttribute('aria-label','Select devices');
 const head=element('div',undefined,'device-menu-head');
 head.append(element('span','Devices','device-menu-title'));
 const presets=element('div',undefined,'device-menu-presets');
 const defaultMacs=availableDevices.filter(d=>d.default_selected!==false).map(d=>d.device_uuid);
 const iosDevs=availableDevices.filter(d=>d.kind==='ios').map(d=>d.device_uuid);
 const addPreset=(label,ids)=>{
  if(!ids.length)return;
  const b=element('button',label);b.type='button';
  b.onclick=()=>{closeDeviceMenu();saveDeviceSelection(ids);};
  presets.append(b);
 };
 if(defaultMacs.length)addPreset('Mac',defaultMacs);
 if(defaultMacs.length&&iosDevs.length)addPreset('Mac + iPhone',[...defaultMacs,...iosDevs]);
 if(availableDevices.length>1)addPreset('All',availableDevices.map(d=>d.device_uuid));
 head.append(presets);
 const list=element('div',undefined,'device-menu-list');
 for(const dev of availableDevices){
  const isChecked=activeSet.has(dev.device_uuid);
  const isIOS=dev.kind==='ios';
  const row=element('label',undefined,'device-option'+(isChecked?' is-checked':'')+(isIOS?' is-ios':''));
  const cb=document.createElement('input');
  cb.type='checkbox';cb.checked=isChecked;
  cb.onchange=()=>{
   const next=new Set(activeDeviceEntries().map(d=>d.device_uuid));
   if(cb.checked)next.add(dev.device_uuid);
   else if(next.size>1)next.delete(dev.device_uuid);
   else{cb.checked=true;return;}
   const ordered=availableDevices.filter(d=>next.has(d.device_uuid)).map(d=>d.device_uuid);
   closeDeviceMenu();
   saveDeviceSelection(ordered);
  };
  const info=element('span',undefined,'device-option-info');
  info.append(element('span',dev.device_name,'device-option-name'));
  const metaText=dev.source==='biome'
   ? `${formatShortCount(dev.event_count||0)} events${dev.last_ms?' · last '+fmtAxisTime.format(dev.last_ms):''}`
   : 'Live recorder';
  info.append(element('span',metaText,'device-option-meta'));
  const badge=element('span',isIOS?'iOS':dev.source==='biome'?'Synced':'Mac','device-badge'+(isIOS?' is-ios':''));
  row.append(cb,info,badge);
  list.append(row);
 }
 menu.append(head,list);
 if(availableDevices.some(d=>d.source==='biome')){
  const foot=element('div',undefined,'device-menu-footer');
  const toggle=element('label',undefined,'device-menu-toggle');
  const sysCb=document.createElement('input');
  sysCb.type='checkbox';sysCb.checked=includeSystemUI;
  sysCb.onchange=()=>{
   includeSystemUI=sysCb.checked;
   localStorage.setItem('dyad-timeline-system-ui',includeSystemUI?'1':'0');
   closeDeviceMenu();
   refresh(true);
  };
  toggle.append(sysCb,document.createTextNode('Include Lock Screen & Control Center'));
  foot.append(toggle);
  menu.append(foot);
 }
 if(document.body){
  document.body.append(menu);
  const rect=btn.getBoundingClientRect();
  const left=Math.max(12,Math.min(rect.left,window.innerWidth-menu.offsetWidth-12));
  const top=Math.max(12,rect.bottom+6);
  menu.style.left=left+'px';menu.style.top=top+'px';
 }
 deviceMenuEl=menu;
 btn.setAttribute('aria-expanded','true');
}
$('deviceButton')?.addEventListener?.('click',()=>openDeviceMenu());
function deviceBadgeFor(segment, showBadge){
 if(!showBadge||!segment.device_name)return null;
 const isIOS=segment.device_kind==='ios';
 return element('span',segment.device_name,'device-badge is-inline'+(isIOS?' is-ios':''));
}
const localDate = value => {const date=new Date(value);return `${date.getFullYear()}-${String(date.getMonth()+1).padStart(2,'0')}-${String(date.getDate()).padStart(2,'0')}`;};
const savedStart=window.DyadSettings?.dayStart || localStorage.getItem('dyad-day-start');
if(/^([01]\d|2[0-3]):[0-5]\d$/.test(savedStart||''))$('dayStart').value=savedStart;
if(typeof window.DyadSettings?.excludeGameMouse==='boolean')$('excludeGameMouse').checked=window.DyadSettings.excludeGameMouse;
function selectedToday(){const date=new Date(), [hour,minute]=$('dayStart').value.split(':').map(Number);const start=new Date(date);start.setHours(hour,minute,0,0);if(date<start)date.setDate(date.getDate()-1);return localDate(date);}
$('date').value = selectedToday();
function time(value) {return fmtTime.format(value);}
function duration(ms) {if(ms<1000)return `${Math.max(0,Math.round(ms))} ms`;if(ms<60000)return `${(ms/1000).toFixed(3)} s`;const s=Math.max(0,Math.round(ms/1000));return s>=3600?`${Math.floor(s/3600)}h ${Math.floor(s%3600/60)}m`:s>=60?`${Math.floor(s/60)}m ${s%60}s`:`${s}s`;}
function color(app) {
 let hit=colorCache.get(app);
 if(hit)return hit;
 let n=0;for(let i=0;i<app.length;i++)n=(n*31+app.charCodeAt(i))>>>0;
 hit=palette[n%palette.length];
 if(colorCache.size>512)colorCache.clear();
 colorCache.set(app,hit);
 return hit;
}
function setRange(value){customRange=null;$('resetRange').hidden=true;if(selectedRange!==value){zoom=1;$('zoomLevel').textContent='1×';}selectedRange=value;for(const button of $('range').querySelectorAll('button'))button.setAttribute('aria-pressed',String(button.dataset.range===value));}
function range() {
 const now=Date.now();
 if(customRange)return [customRange.start,Math.min(customRange.end,now),customRange.end];
 if(selectedRange==='hour'||selectedRange==='six')return [now-(selectedRange==='hour'?1:6)*3600000,now,now];
 const end=new Date($('date').value+'T00:00:00'),[hour,minute]=$('dayStart').value.split(':').map(Number);
 end.setDate(end.getDate()+1);end.setHours(hour,minute,0,0);
 const start=new Date(end),days={day:1,three:3,week:7,month:30}[selectedRange];if(selectedRange==='quarter')start.setMonth(start.getMonth()-3);else start.setDate(start.getDate()-days);
 return [start.getTime(),Math.min(end.getTime(),now),end.getTime()];
}
function timelineHeight(){const span=displayEnd-snapshot.start,perMinute=span<=93600000?1:span<=4*86400000?0.55:span<=8*86400000?0.3:0.12;return Math.max(480,span/60000*perMinute)*zoom;}
function element(tag, text, className) {const node=document.createElement(tag);if(text!==undefined)node.textContent=text;if(className)node.className=className;return node;}
function appIcon(app) {
 const source=snapshot?.icons?.[app];
 const icon=element(source?'img':'span',source?undefined:(app||'?').slice(0,1),'app-icon'+(source?'':' app-icon-fallback'));
 if(source){icon.src=source;icon.alt='';}else icon.setAttribute('aria-hidden','true');
 return icon;
}
function appLabel(app){const label=element('span',undefined,'app-label');label.append(appIcon(app),document.createTextNode(app));return label;}
function windowTime(ms){return fmtWindowTime.format(ms);}
function windowDuration(ms){return duration(ms)+(ms>=60000?` (${Math.round(ms).toLocaleString()} ms)`:'');}
function segmentTip(segment){
 const fb=segment.source==='biome'?null:focusBucketForSegment(segment);
 const fKey=fb?`${fb.score}:${fb.verdict}`:'';
 const devTag=segment.device_name&&(segment.source==='biome'||activeTimelineLanes().length>1)?` · ${segment.device_name}`:'';
 if(segment._tip&&segment._tipEnd===segment.end&&segment._tipFocus===fKey&&segment._tipDev===devTag)return segment._tip;
 const focusLine=fb?`\nFocus: ${fb.score}/100 (${fb.verdict}) · ${fb.osc_per_min.toFixed(1)} sw/m`:'';
 const tip=`${segment.context.app}${devTag}\n${segment.observations>1?'Latest window: ':''}${segment.context.title||'Window title unavailable'}\n${windowTime(segment.start)}–${windowTime(segment.end)} · ${windowDuration(segment.end-segment.start)}${segment.observations>1?` · ${segment.observations} observations`:''}${segment.provisional?' · live estimate':''}${segment.inferred_from_input?' · activity confirmed by input':''}${focusLine}`;
 segment._tip=tip;segment._tipEnd=segment.end;segment._tipFocus=fKey;segment._tipDev=devTag;
 return tip;
}
function syncSelectionHighlight(){
 const selectedStart=selection?String(selection.start):null;
 const selectedDevice=selection?(selection.device_id||''):'';
 const matches=node=>Boolean(selectedStart&&node.dataset?.segmentStart===selectedStart&&(!selectedDevice||!node.dataset?.segmentDevice||node.dataset.segmentDevice===selectedDevice));
 if(track){for(const node of track.children)node.classList?.toggle?.('is-selected',matches(node));}
 const recent=$('recent');
 if(recent){for(const row of recent.children)row.classList?.toggle?.('is-selected',matches(row));}
 document.querySelector?.('.detail-card')?.classList?.toggle?.('has-selection',Boolean(selection));
}
function showDetails(segment) {
 selection=segment; const ctx=segment.context;
 const titleNodes=[appLabel(ctx.app||ctx.state)];
 const badge=deviceBadgeFor(segment,segment.source==='biome'||activeTimelineLanes().length>1);
 if(badge)titleNodes.push(badge);
 $('detailTitle').replaceChildren(...titleNodes);
 const details=$('details');
 let values;
 if(segment.source==='biome'){
  values={
   Device:`${segment.device_name||'Remote device'}${segment.device_kind==='ios'?' (iOS)':segment.device_kind==='macos'?' (macOS)':''}`,
   From:windowTime(segment.start),
   To:windowTime(segment.end),
   Duration:windowDuration(segment.end-segment.start),
   Evidence:'Synced via Apple Biome (App.InFocus)',
   Launch:ctx.launchReason||'Direct / app switch',
   Bundle:ctx.bundleID||'—',
   Version:ctx.shortVersion||'—',
  };
 }else{
  const metadata=(snapshot.url_changes||snapshot.metadata).find(item=>item.data.url&&item.data.pid===ctx.pid&&(!item.session||item.session===segment.session)&&!item.data.stale&&item.epoch_ms<=segment.end&&(ctx.windowToken==null||item.data.window_token===ctx.windowToken));
  values={
   ...(segment.device_name&&activeTimelineLanes().length>1?{Device:`${segment.device_name} (Mac)`}:{}),
   Window:ctx.title||'No title exposed',
   From:windowTime(segment.start),
   To:windowTime(segment.end)+(segment.provisional?' · live estimate':''),
   Duration:windowDuration(segment.end-segment.start),
   Evidence:segment.inferred_from_input?'Reconstructed from recorded keyboard/mouse activity':'Foreground window observation',
   URL:metadata?.data.url||ctx.document||'No URL for this observation',
   Bundle:ctx.bundleID||'—',
   PID:ctx.pid||'—',
   State:ctx.state,
   Accessibility:ctx.accessibility,
  };
 }
 const items=[];
 for(const [label,value]of Object.entries(values)){items.push(element('dt',label),element('dd',String(value)));}
 details.replaceChildren(...items);
 syncSelectionHighlight();
 document.querySelector('.detail-card')?.scrollIntoView?.({block:'nearest'});
}
function updateNowLine(){
 if(!nowLine||!snapshot)return;
 const now=Date.now(),span=displayEnd-snapshot.start;
 const showNow=!$('timelineScroll').hidden&&span>0&&now>=snapshot.start&&now<=displayEnd;
 nowLine.hidden=!showNow;
 if(showNow)nowLine.style.top=((now-snapshot.start)/span*100)+'%';
}
function drawAxis(){
 const span=displayEnd-snapshot.start,height=timelineHeight(),axis=$('axis');resizeTimeline();
 const steps=[300000,600000,900000,1800000,3600000,7200000,10800000,21600000,43200000,86400000];
 const step=steps.find(value=>height*value/span>=52)||86400000;
 const firstTick=Math.ceil(snapshot.start/step)*step;
 const fmt=span>86400000?fmtAxisDateTime:fmtAxisTime;
 const ticks=[];
 for(let tick=firstTick;tick<=displayEnd;tick+=step){
  const label=element('span',fmt.format(tick));
  label.style.top=((tick-snapshot.start)/span*100)+'%';
  ticks.push(label);
 }
 axis.replaceChildren(...ticks);
 if(track?.style?.setProperty){
  track.style.setProperty('--tick-px',(height*step/span).toFixed(2)+'px');
  track.style.setProperty('--tick-offset',((firstTick-snapshot.start)/span*height).toFixed(2)+'px');
 }
 if(sectionTrack?.style?.setProperty){
  sectionTrack.style.setProperty('--tick-px',(height*step/span).toFixed(2)+'px');
  sectionTrack.style.setProperty('--tick-offset',((firstTick-snapshot.start)/span*height).toFixed(2)+'px');
 }
 updateNowLine();
}
function resizeTimeline(){const height=timelineHeight()+'px';$('axis').style.height=height;$('timeline').style.height=height;}
function paintVisibleTimeline(force=false){
 if(!snapshot||!track||$('timelineScroll').hidden)return;
 const scroller=$('timelineScroll'),scroll=scroller.scrollTop,viewport=scroller.clientHeight;
 if(!force&&lastPaintScroll!==null&&Math.abs(scroll-lastPaintScroll)<viewport/2)return;
 lastPaintScroll=scroll;
 const span=displayEnd-snapshot.start,height=timelineHeight(),from=snapshot.start+Math.max(0,scroll-viewport)/height*span,to=snapshot.start+(scroll+2*viewport)/height*span;
 const lanes=activeTimelineLanes(),multiLane=lanes.length>1;
 const laneIndexById=new Map(lanes.map((l,i)=>[l.id,i]));
 track.classList?.toggle?.('multi-lane',multiLane);
 const segments=snapshot.segments;
 let low=0,endIdx=segments.length;
 if(!multiLane){
  let high=segments.length;
  while(low<high){const middle=(low+high)>>1;if(segments[middle].end<from)low=middle+1;else high=middle;}
  endIdx=low;
  while(endIdx<segments.length&&segments[endIdx].start<=to)endIdx++;
 }else{
  endIdx=0;
  while(endIdx<segments.length&&segments[endIdx].start<=to)endIdx++;
 }
 const lastSeg=endIdx>low?segments[endIdx-1]:null;
 const selectedStart=selection?String(selection.start):'';
 const selectedDevice=selection?(selection.device_id||''):'';
 const lanesSig=lanes.map(l=>l.id).join(',');
 const sliceKey=`${snapshot.start}|${displayEnd}|${height}|${low}|${endIdx}|${segments.length}|${lastSeg?lastSeg.end+':'+lastSeg.provisional+':'+lastSeg.inferred_from_input:''}|${selectedStart}:${selectedDevice}|${colorByFocus}|${focusBucketMap.size}|${lanesSig}`;
 if(!force&&sliceKey===lastPaintedSlice)return;
 lastPaintedSlice=sliceKey;
 const visible=[];
 const pxPerMs=height/span;
 const laneCount=Math.max(1,lanes.length);
 const lanePct=100/laneCount;
 const laneGapPct=multiLane?1.6:0;
 for(let index=low;index<endIdx;index++){
  const segment=segments[index],app=segment.context.app;if(!app)continue;
  if(multiLane&&segment.end<from)continue;
  const segStart=segment.start,segLen=segment.end-segStart;
  const isSel=Boolean(selectedStart&&String(segStart)===selectedStart&&(!selectedDevice||!segment.device_id||segment.device_id===selectedDevice));
  const isIOS=segment.device_kind==='ios';
  const block=element('button',undefined,'block'+(segment.provisional?' provisional':'')+(segment.inferred_from_input?' inferred':'')+(isIOS?' device-ios':'')+(isSel?' is-selected':''));
  block.dataset.segmentStart=String(segStart);
  if(segment.device_id)block.dataset.segmentDevice=segment.device_id;
  block.style.top=((segStart-snapshot.start)/span*100)+'%';
  block.style.height=(segLen/span*100)+'%';
  if(multiLane){
   const laneIdx=laneIndexById.has(segment.device_id)?laneIndexById.get(segment.device_id):0;
   block.style.left=(laneIdx*lanePct)+'%';
   block.style.width=(lanePct-(laneIdx<laneCount-1?laneGapPct:0))+'%';
  }
  const fb=colorByFocus&&segment.source!=='biome'?focusBucketForSegment(segment):null;
  const appColor=fb?focusColorForScore(fb.score):color(app);
  block.style.background=appColor;
  if(block.style.setProperty)block.style.setProperty('--block-glow',appColor);
  block.setAttribute('aria-label',segment.context.title?`${app}: ${segment.context.title}`:app);
  block.onclick=()=>showDetails(segment);
  const blockHeight=segLen*pxPerMs;
  if(blockHeight>=24){const label=element('span',app,'block-label');if(blockHeight>=47&&!multiLane&&segment.context.title)label.append(element('small',segment.context.title));block.append(appIcon(app),label);}
  window.DyadUI.bind(block,()=>segmentTip(segment),()=>snapshot?.icons?.[app],'left');
  visible.push(block);
 }
 track.replaceChildren(...visible);
 if(sectionTrack){
  const secNodes=[];
  for(const sec of cachedSections){
   if(sec.end<from||sec.start>to)continue;
   const st=SECTION_STYLES[sec.category]||SECTION_STYLES.Ops;
   const secLen=sec.end-sec.start,secPx=secLen*pxPerMs;
   const card=element('button',undefined,'section-block'+(sec.customLabel?' is-custom':''));
   card.type='button';
   card.style.top=((sec.start-snapshot.start)/span*100)+'%';
   card.style.height=Math.max(secLen/span*100,0.01)+'%';
   if(card.style.setProperty){
    card.style.setProperty('--section-accent',sec.customLabel?'#22d3ee':st.accent);
    card.style.setProperty('--section-bg',st.bg);
    card.style.setProperty('--section-bg-hover',st.hover);
   }
   card.setAttribute('aria-label',`${sec.label} (${duration(secLen)}) — click to label`);
   if(secPx>=18){
    card.append(element('span',sec.label,'section-block-title'));
    if(secPx>=34)card.append(element('span',`${duration(secLen)} · ${fmtAxisTime.format(sec.start)}`,'section-block-meta'));
   }
   card.onclick=()=>openSectionEditor(sec,card);
   window.DyadUI.bind(card,()=>`${sec.label}\n${fmtAxisTime.format(sec.start)}–${fmtAxisTime.format(sec.end)} (${duration(secLen)})\nClick to edit section label`,undefined,'left');
   secNodes.push(card);
  }
  sectionTrack.replaceChildren(...secNodes);
 }
 if(focusTrack){
  const fNodes=[];
  for(const fb of snapshot.focus_buckets||[]){
   if(fb.end<from||fb.start>to)continue;
   const slice=element('div',undefined,'focus-slice');
   slice.style.top=((fb.start-snapshot.start)/span*100)+'%';
   slice.style.height=Math.max((fb.end-fb.start)/span*100,0.08)+'%';
   slice.style.background=focusColorForScore(fb.score);
   window.DyadUI.bind(slice,()=>`${fmtAxisTime.format(fb.start)}–${fmtAxisTime.format(fb.end)} · Focus ${fb.score}/100 (${fb.verdict})\n${fb.dominant_context||'Active'} · Create ${Math.round(fb.creation_frac*100)}% · Comms ${Math.round(fb.comms_frac*100)}% · Distract ${Math.round(fb.distraction_frac*100)}% · ${fb.osc_per_min.toFixed(1)} sw/m`,undefined,'left');
   fNodes.push(slice);
  }
  focusTrack.replaceChildren(...fNodes);
 }
}
function render(data) {
 const focused=document.activeElement;
 const focusedSegment=focused?.dataset?.segmentStart;
 const focusedKind=focused?.classList?.contains('block')?'block':focused?.closest?.('#recent')?'recent':null;
 const changed=!snapshot||Math.abs(snapshot.start-data.start)>60000||Math.abs((renderedEnd??0)-displayEnd)>60000;
 snapshot=data;renderedEnd=displayEnd;
 if(Array.isArray(data.available_devices)){
  availableDevices=data.available_devices;
  if(selectedDevices&&selectedDevices.length){
   const known=new Set(availableDevices.map(d=>d.device_uuid));
   const valid=selectedDevices.filter(id=>known.has(id));
   if(!valid.length)selectedDevices=null;
  }
  renderDeviceButton();
 }
 const lanes=activeTimelineLanes(),multiLane=lanes.length>1;
 const hasRemoteSelected=lanes.some(l=>l.kind==='ios')||activeDeviceEntries().some(d=>d.source==='biome');
 const fresh=data.last_seen&&Date.now()-data.last_seen<90000;
 $('status').textContent=fresh?'Recording · live':'Recorder inactive or no data';$('status').classList.toggle('live',Boolean(fresh));
 const recordedMs=data.cross_device?data.cross_device.union_active_ms:data.totals.reduce((sum,row)=>sum+row.milliseconds,0);
 $('recorded').textContent=duration(recordedMs);
 if(data.cross_device&&data.cross_device.remote_ms>0){
  const cd=data.cross_device;
  const parts=[];
  if(cd.mac_ms>0)parts.push('Mac '+duration(cd.mac_ms));
  parts.push('Phone '+duration(cd.remote_ms)+(cd.concurrent_overlap_ms>0?` (${duration(cd.concurrent_overlap_ms)} concurrent)`:''));
  if(data.last_seen)parts.push('Last '+time(data.last_seen));
  $('coverage').textContent=parts.join(' · ');
 }else{
  $('coverage').textContent=data.last_seen?'Last observation '+time(data.last_seen):'No observations yet';
 }
 $('appCount').textContent=data.totals.length;
 $('topApp').textContent=data.totals[0]?'Most used: '+data.totals[0].app:'No observations yet';
 const iconCount=data.icons?Object.keys(data.icons).length:0;
 const totalsKey=iconCount+'|'+multiLane+'|'+data.totals.map(item=>item.app+':'+item.milliseconds+':'+(item.devices||[]).join('/')).join(',');
 if(totalsKey!==lastTotalsKey){
  lastTotalsKey=totalsKey;
  const appTotals=$('appTotals'),rows=[];
  const maxAppTime=data.totals[0]?.milliseconds||1;
  for(const item of data.totals){
   const row=element('div',undefined,'app-total-row'),name=appLabel(item.app);
   if((multiLane||hasRemoteSelected)&&Array.isArray(item.devices)&&item.devices.length){
    for(const devName of item.devices){
     const devObj=availableDevices.find(d=>d.device_name===devName);
     if(multiLane||devObj?.source==='biome'){
      name.append(element('span',devName,'device-badge is-inline'+(devObj?.kind==='ios'?' is-ios':'')));
     }
    }
   }
   const value=element('span',duration(item.milliseconds),'app-total-duration'),bar=element('i',undefined,'app-total-bar');
   bar.style.width=item.milliseconds/maxAppTime*100+'%';bar.style.background=color(item.app);
   row.append(name,value,bar);rows.push(row);
  }
  if(!rows.length)rows.push(element('p','No applications recorded in this range.','subtle'));
  appTotals.replaceChildren(...rows);
 }
 const summaryKey=['websites','paths','keywords'].map(f=>(data[f]||[]).slice(0,10).map(i=>i.name+':'+i.milliseconds).join(',')).join('|');
 if(summaryKey!==lastSummaryKey){
  lastSummaryKey=summaryKey;
  for(const [id,field,label]of [['websiteTotals','websites','website addresses'],['pathTotals','paths','file paths'],['keywordTotals','keywords','window title words']]){
   const host=$(id),items=data[field]||[],nodes=[];
   for(const item of items.slice(0,10)){const row=element('div',undefined,'summary-row');row.append(element('span',item.name),element('span',duration(item.milliseconds)));row.title=item.name;nodes.push(row);}
   if(!nodes.length)nodes.push(element('p','No '+label+' observed in this range.','subtle'));
   host.replaceChildren(...nodes);
  }
 }
 const net=data.latest['8'];$('ping').textContent=Number.isFinite(net?.data.ping_avg_ms)?`${net.data.ping_avg_ms.toFixed(1)} ms`:net?'Timeout / unavailable':'—';
 $('network').textContent=net?`${net.data.ssid||'SSID unavailable'} · ${net.data.rssi_dbm??'—'} dBm`:'No sample yet';
 const disk=data.latest['9'];$('disk').textContent=Number.isFinite(disk?.data.free_bytes)?`${(disk.data.free_bytes/1073741824).toFixed(1)} GiB`:'—';$('diskTime').textContent=disk?'Sampled '+time(disk.epoch_ms)+' · every 2 hours':'No sample in this range';
 const singleDay=customRange?customRange.end-customRange.start<=93600000:['hour','six','day'].includes(selectedRange);
 $('timelineScroll').hidden=!singleDay;$('timelineMultiDay').hidden=singleDay;
 $('zoomIn').disabled=!singleDay;$('zoomOut').disabled=!singleDay;
 const lanesEl=$('timelineLanes');
 if(lanesEl){
  const showLanes=singleDay&&multiLane;
  lanesEl.hidden=!showLanes;
  const lanesKey=showLanes?lanes.map(l=>l.id+':'+l.name+':'+l.kind).join('|'):'hidden';
  if(lanesKey!==lastLanesKey){
   lastLanesKey=lanesKey;
   if(showLanes){
    const grid=element('div',undefined,'timeline-lanes-grid');
    const cols=element('div',undefined,'timeline-lanes-cols');
    cols.style.gridTemplateColumns=`repeat(${lanes.length}, minmax(0, 1fr))`;
    for(const lane of lanes){
     const chip=element('span',undefined,'timeline-lane-chip'+(lane.kind==='ios'?' is-ios':''));
     chip.append(element('i',undefined,'device-dot'+(lane.kind==='ios'?' is-ios':'')),document.createTextNode(lane.name));
     chip.title=lane.name;
     cols.append(chip);
    }
    grid.append(cols);
    lanesEl.replaceChildren(grid);
   }else{
    lanesEl.replaceChildren();
   }
  }
 }
 const timeline=$('timeline');
 if(!track||timeline.children[0]!==track){
  track=element('div',undefined,'unified-track');
  sectionTrack=element('div',undefined,'section-track');
  focusTrack=element('div',undefined,'focus-track');
  nowLine=element('div',undefined,'timeline-now');nowLine.id='timelineNow';nowLine.hidden=true;
  timeline.replaceChildren(track,sectionTrack,nowLine,focusTrack);
  lastAxisKey='';lastTimelineKey='';lastPaintedSlice='';
 }
 focusBucketMap=new Map();
 for(const fb of data.focus_buckets||[]){focusBucketMap.set(fb.bucket_index??Math.floor(fb.start/300000),fb);}
 const focusSig=(data.focus_buckets||[]).length+'|'+(data.focus_buckets?.at(-1)?.score??'');
 const labelSig=(data.section_labels||[]).map(l=>`${l.start}:${l.end}:${l.label}`).join('|');
 const apps=[];const seenApps=new Set();
 for(const s of data.segments){const a=s.context.app;if(a&&!seenApps.has(a)){seenApps.add(a);apps.push(a);}}
 const axisKey=singleDay?`${data.start}|${displayEnd}|${zoom}`:'multi';
 if(axisKey!==lastAxisKey){
  lastAxisKey=axisKey;
  if(singleDay)drawAxis();else{$('axis').replaceChildren();if(nowLine)nowLine.hidden=true;}
 }else if(singleDay){updateNowLine();}
 if(changed)$('timelineScroll').scrollTop=0;
 const segs=data.segments,firstS=segs[0],lastS=segs[segs.length-1];
 const lanesSig=lanes.map(l=>l.id).join(',');
 const timelineKey=`${singleDay}|${data.start}|${displayEnd}|${zoom}|${segs.length}|${iconCount}|${labelSig}|${focusSig}|${colorByFocus}|${lanesSig}|${firstS?firstS.start+':'+firstS.end+':'+firstS.context.app:''}|${lastS?lastS.start+':'+lastS.end+':'+lastS.context.app+':'+lastS.provisional+':'+lastS.inferred_from_input:''}`;
 if(timelineKey!==lastTimelineKey){
  lastTimelineKey=timelineKey;
  const macSegs=segs.filter(s=>s.source!=='biome');
  const sectionSource=macSegs.length?macSegs:segs;
  cachedSections=singleDay?buildSections(sectionSource,data.section_labels):[];
  lastPaintScroll=null;lastPaintedSlice='';paintVisibleTimeline(true);
 }
 const legendKey=singleDay?iconCount+'|'+apps.join(','):'multi';
 if(legendKey!==lastLegendKey){
  lastLegendKey=legendKey;
  const legend=$('legend'),legendNodes=[];
  for(const app of singleDay?apps:[]){const item=element('span');const dot=element('i',undefined,'legend-dot');const c=color(app);dot.style.background=c;dot.style.color=c;item.append(dot,appLabel(app));legendNodes.push(item);}
  legend.replaceChildren(...legendNodes);
 }
 $('empty').hidden=!singleDay||apps.length>0;
 const recentSource=(data.recent_segments||data.segments).filter(s=>s.context.app);
 const recentSlice=recentSource.slice(-100).reverse();
 const recentKey=iconCount+'|'+multiLane+'|'+recentSlice.length+'|'+(recentSlice[0]?recentSlice[0].start+':'+recentSlice[0].end+':'+recentSlice[0].context.app+':'+recentSlice[0].context.title+':'+(recentSlice[0].device_id||''):'')+'|'+(recentSlice.at(-1)?.start||'');
 if(recentKey!==lastRecentKey){
  lastRecentKey=recentKey;
  const recent=$('recent'),rows=[],selectedStart=selection?String(selection.start):'';
  for(const segment of recentSlice){
   const row=element('tr',undefined,selectedStart&&String(segment.start)===selectedStart?'is-selected':undefined);
   row.tabIndex=0;row.dataset.segmentStart=String(segment.start);if(segment.device_id)row.dataset.segmentDevice=segment.device_id;
   row.onclick=()=>showDetails(segment);row.onkeydown=e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();showDetails(segment);}};
   window.DyadUI.bind(row,()=>segmentTip(segment),()=>snapshot?.icons?.[segment.context.app]);
   const app=element('td');app.append(appLabel(segment.context.app));
   const badge=deviceBadgeFor(segment,multiLane||segment.source==='biome');
   if(badge)app.append(badge);
   app.append(element('small',segment.context.title||'Window title unavailable'));
   row.append(element('td',windowTime(segment.start)),app,element('td',windowDuration(segment.end-segment.start)+(segment.provisional?'*':'')));
   rows.push(row);
  }
  recent.replaceChildren(...rows);
 }
 if(focusedKind&&focusedSegment){const host=focusedKind==='block'?track:$('recent');[...host.children].find(node=>node.dataset.segmentStart===focusedSegment)?.focus({preventScroll:true});}
 const listening=[...(data.listening||[]),...data.metadata].sort((a,b)=>b.epoch_ms-a.epoch_ms);
 const latest=listening.find(item=>item.data.spotify||item.data.spotify_error);
 const spotify=latest?.data.spotify;
 $('track').textContent=spotify?.track|| (spotify?.state==='not_running'?'Spotify is not running':latest?.data.spotify_error?'Spotify permission needed':'No track playing');
 $('artist').textContent=spotify?.artist?`${spotify.artist}${spotify.album?' · '+spotify.album:''}`:spotify?.state||'Waiting for a playback sample';
 $('progress').max=spotify?.duration_s||1;$('progress').value=spotify?.position_s||0;$('position').textContent=spotify?.duration_s?`${duration((spotify.position_s||0)*1000)} / ${duration(spotify.duration_s*1000)} · ${spotify.state}`:'—';
 const audioSample=listening.find(item=>item.data.audio),audio=audioSample?.data.audio;
 $('audioDevice').textContent=audio?.status==='ok'?`Output: ${audio.name} · ${audio.transport.replaceAll('_',' ')}`:'Output device unavailable';
 const noise=audio?.noise_control,modes={anc:'Noise cancellation',transparency:'Transparency',adaptive:'Adaptive',off:'Off',unknown:'Unknown'};
 const noiseNote=noise?.status==='bluetooth_permission_denied'?' · allow Bluetooth access in System Settings':noise?.status==='bluetooth_permission_pending'?' · waiting for Bluetooth permission':noise?.status==='bluetooth_not_ready'?' · waiting for headphones':noise?.status==='not_supported'?' · unavailable for this output':'';
 $('noiseControl').textContent=`Noise control: ${modes[noise?.mode]||'Unknown'}${noiseNote}${audioSample?' · sampled '+time(audioSample.epoch_ms):''}`;
 const activitySample=listening.find(item=>item.data.audio_activity),activity=activitySample?.data.audio_activity;
 const activityState=field=>{
  const processes=(activity?.processes||[]).filter(process=>activity?.level_meter_pid==null||process.pid!==activity.level_meter_pid);
  if(processes.some(process=>process[field]===true))return 'in use';
  return activity?.process_status==='ok'&&!activity.processes_truncated&&processes.every(process=>process[field]===false)?'idle':'unknown';
 };
 $('audioActivity').textContent=`Audio input: ${activityState('running_input')} · output: ${activityState('running_output')}${activitySample?' · observed '+time(activitySample.epoch_ms):''}`;
 const noiseSample=data.metadata.find(item=>item.data.ambient_noise),level=noiseSample?.data.ambient_noise;
 $('ambientNoise').textContent=level?.status==='ok'?`Ambient noise: ${level.rms_dbfs.toFixed(1)} dBFS · 1-second average · sampled ${time(noiseSample.epoch_ms)}`:level?`Ambient noise: ${level.status.replaceAll('_',' ')} · observed ${time(noiseSample.epoch_ms)}`:'Ambient noise: off or no reading';
 const lidSample=data.metadata.find(item=>item.data.lid_angle),lid=lidSample?.data.lid_angle;
 $('lidAngle').textContent=lid?.status==='ok'?`Lid angle: ${lid.degrees}° · observed ${time(lidSample.epoch_ms)}`:'Lid angle: no reading in recent samples';
 const brightnessSample=data.metadata.find(item=>item.data.screen_brightness),brightness=brightnessSample?.data.screen_brightness;
 $('screenBrightness').textContent=brightness?.status==='ok'?`Screen brightness: ${brightness.percent.toFixed(1)}% · observed ${time(brightnessSample.epoch_ms)}`:'Screen brightness: no reading in recent samples';
 const lightSample=data.metadata.find(item=>item.data.ambient_light),light=lightSample?.data.ambient_light;
 $('ambientLight').textContent=light?.status==='ok'?`Ambient light: ${light.lux} lux · observed ${time(lightSample.epoch_ms)}`:'Ambient light: no reading in recent samples';
 const temperatureSample=data.metadata.find(item=>item.data.temperatures),temperatures=temperatureSample?.data.temperatures;
 const temperatureParts=Object.entries({cpu:'CPU',gpu:'GPU',battery:'battery',ssd_nand:'SSD/NAND'}).map(([key,label])=>{
  const group=temperatures?.groups?.[key];return Number.isFinite(group?.max_c)?`${label} ${group.max_c.toFixed(1)}°C max`:null;
 }).filter(Boolean);
 $('computerTemperatures').textContent=temperatureParts.length?`Temperatures: ${temperatureParts.join(' · ')} · observed ${time(temperatureSample.epoch_ms)}`:'Temperatures: no reading in recent samples';
 const fanSample=data.metadata.find(item=>item.data.fan_speed),fans=fanSample?.data.fan_speed;
 $('fanSpeed').textContent=fans?.fans?`Fans: ${fans.fans.length?fans.fans.map(fan=>`fan ${fan.index+1} ${fan.status==='ok'?Math.round(fan.rpm)+' rpm':'unavailable'}`).join(' · '):'none reported'} · observed ${time(fanSample.epoch_ms)}`:'Fans: no reading in recent samples';
 if(data.comparison){$('comparisonTitle').textContent=data.comparison.verdict||'Review ready';$('comparison').textContent=data.comparison.summary||'Open the local comparison report for details.';}
 $('updated').textContent='Updated '+time(data.now);
 $('error').hidden=!data.errors.length;$('error').textContent=data.errors.join('; ');
 window.DyadUI.refresh();
}
async function refresh(force=false){
 if(document.hidden)return;
 if(busy){if(force)pendingRefresh=true;return;}
 $('date').max=selectedToday();$('next').disabled=$('date').value>=$('date').max;
 const [start,end,fullEnd]=range(),now=Date.now();
 const deviceParam=selectedDevices&&selectedDevices.length?selectedDevices.join(','):'';
 const key=`${selectedRange}|${$('date').value}|${$('dayStart').value}|${customRange?customRange.start+'|'+customRange.end:''}|${deviceParam}|${includeSystemUI?1:0}`;
 const viewingCharts=!$('inputView').hidden||($('focusView')&&!$('focusView').hidden);
 if(!force&&key===lastRangeKey&&(viewingCharts?now-lastLoadedAt<3600000:end<now-90000||now-lastLoadedAt<(fullEnd-start>93600000?60000:5000)))return;
 const requestedAt=Date.now();busy=true;$('rangeLoading').hidden=false;
 try{
  if(!token)throw Error('Open the timeline from the Dyad menu to authenticate.');
  if(end<=start)throw Error('Choose today or a past date.');
  const qs=`start=${start}&end=${end}${deviceParam?'&devices='+encodeURIComponent(deviceParam):''}${includeSystemUI?'':'&include_system_ui=0'}`;
  const response=await fetch(`/api/timeline?${qs}`,{headers:{Authorization:'Bearer '+token},cache:'no-store'});
  if(!response.ok)throw Error(response.status===401?'Session expired. Reopen the timeline from the Dyad menu.':'Could not read timeline ('+response.status+').');
  const data=await response.json();displayEnd=fullEnd;render(data);lastLoadedAt=Date.now();lastRangeKey=key;
  document.dispatchEvent(new CustomEvent('dyad-range', {detail:{start,end,displayEnd:fullEnd,force:force||viewingCharts,requestedAt}}));
 }catch(error){$('error').hidden=false;$('error').textContent=error.message;if(end>start&&token){$('status').textContent='Viewer disconnected';$('status').classList.remove('live');}}finally{busy=false;if(pendingRefresh){pendingRefresh=false;refresh(true);}else $('rangeLoading').hidden=true;}
}
document.addEventListener('dyad-brush',event=>{
 const bounds=range(),detail=event.detail;
 const start=Math.max(bounds[0],detail.start),end=Math.min(bounds[1],detail.end);
 if(end-start<1000)return;
 customRange={start,end};$('resetRange').hidden=false;window.DyadUI.hide();refresh(true);
});
function resetChartRange(){customRange=null;$('resetRange').hidden=true;refresh(true);}
$('resetRange').onclick=resetChartRange;
document.addEventListener('dyad-reset-range',resetChartRange);
$('date').onchange=()=>{customRange=null;$('resetRange').hidden=true;if(selectedRange==='hour'||selectedRange==='six')setRange('day');refresh(true);};
for(const button of $('range').querySelectorAll('button'))button.onclick=()=>{setRange(button.dataset.range);refresh(true);};
for(const [id,offset]of [['previous',-1],['next',1]])$(id).onclick=()=>{customRange=null;$('resetRange').hidden=true;const date=new Date($('date').value+'T12:00:00');date.setDate(date.getDate()+offset);$('date').value=localDate(date);if(selectedRange==='hour'||selectedRange==='six')setRange('day');refresh(true);};
$('live').onclick=()=>{customRange=null;$('resetRange').hidden=true;$('date').value=selectedToday();refresh(true);};
$('dayStart').onchange=()=>{customRange=null;$('resetRange').hidden=true;localStorage.setItem('dyad-day-start',$('dayStart').value);window.webkit?.messageHandlers?.settings?.postMessage({dayStart:$('dayStart').value});refresh(true);};
$('excludeGameMouse').onchange=()=>{window.webkit?.messageHandlers?.settings?.postMessage({excludeGameMouse:$('excludeGameMouse').checked});document.dispatchEvent(new CustomEvent('dyad-input-settings'));};
function setView(view){
 $('viewerSettings').hidden=true;
 const current=!$('activityView').hidden?'activity':($('focusView')&&!$('focusView').hidden?'focus':'input'),main=document.querySelector('main');
 if(current!==view)viewScroll[current]=main.scrollTop;
 for(const name of ['activity','focus','input']){const el=$(name+'View');if(el)el.hidden=name!==view;const btn=document.querySelector(`[data-view="${name}"]`);if(btn)btn.setAttribute('aria-current',name===view?'page':'false');}
 if(current!==view)main.scrollTop=viewScroll[view]||0;
 window.DyadUI.hide();document.dispatchEvent(new CustomEvent('dyad-tab',{detail:{view}}));
}
$('openSettings').onclick=()=>{
 const bridge=window.webkit?.messageHandlers?.settings;
 if(bridge){bridge.postMessage({open:true});return;}
 $('viewerSettings').hidden=false;$('activityView').hidden=true;if($('focusView'))$('focusView').hidden=true;$('inputView').hidden=true;
 document.dispatchEvent(new CustomEvent('dyad-tab',{detail:{view:'settings'}}));
};
$('closeSettings').onclick=()=>setView('activity');
const colorByFocusBtn=$('colorByFocus');
if(colorByFocusBtn){
 colorByFocusBtn.setAttribute('aria-pressed',String(colorByFocus));
 colorByFocusBtn.onclick=()=>{
  colorByFocus=!colorByFocus;
  localStorage.setItem('dyad-timeline-color-focus',colorByFocus?'1':'0');
  colorByFocusBtn.setAttribute('aria-pressed',String(colorByFocus));
  lastPaintedSlice='';lastTimelineKey='';paintVisibleTimeline(true);
 };
}
document.addEventListener('dyad-native-settings',event=>{
 const dayChanged=$('dayStart').value!==event.detail.dayStart,mouseChanged=$('excludeGameMouse').checked!==event.detail.excludeGameMouse;
 if(!dayChanged&&!mouseChanged)return;
 $('dayStart').value=event.detail.dayStart;localStorage.setItem('dyad-day-start',event.detail.dayStart);
 $('excludeGameMouse').checked=event.detail.excludeGameMouse;
 if(dayChanged){customRange=null;$('resetRange').hidden=true;refresh(true);}
 else document.dispatchEvent(new CustomEvent('dyad-input-settings'));
});
const viewScroll={activity:0,focus:0,input:0};
for(const button of document.querySelectorAll('.nav-item'))button.onclick=()=>setView(button.dataset.view);
let pendingZoom=null,pendingAnchorY,zoomFrameQueued=false,zoomSettleTimer=null,zoomInteracting=false,nativeGestureActive=false;
function applyZoom(value,clientY){
 const scroller=$('timelineScroll'),oldHeight=snapshot?timelineHeight():1;
 const clientH=scroller.clientHeight;
 const rect=clientY===undefined?null:scroller.getBoundingClientRect();
 const offset=clientY===undefined?clientH/2:Math.max(0,Math.min(clientH,clientY-rect.top));
 const anchor=(scroller.scrollTop+offset)/oldHeight;
 zoom=Math.max(0.25,Math.min(32,value));$('zoomLevel').textContent=zoom.toFixed(2).replace(/0+$/,'').replace(/\.$/,'')+'×';
 if(!snapshot)return;
 const nextHeight=timelineHeight();
 $('axis').style.height=nextHeight+'px';$('timeline').style.height=nextHeight+'px';
 scroller.scrollTop=anchor*nextHeight-offset;
}
function finishZoom(){
 if(zoomSettleTimer!==null){clearTimeout(zoomSettleTimer);zoomSettleTimer=null;}
 if(pendingZoom!==null){applyZoom(pendingZoom,pendingAnchorY);pendingZoom=null;}
 zoomInteracting=false;
 if(snapshot){drawAxis();lastPaintScroll=null;lastPaintedSlice='';paintVisibleTimeline(true);}
}
function settleZoomSoon(){
 if(zoomSettleTimer!==null)clearTimeout(zoomSettleTimer);
 zoomSettleTimer=setTimeout(finishZoom,120);
}
function requestZoom(value,clientY){
 pendingZoom=Math.max(0.25,Math.min(32,value));pendingAnchorY=clientY;zoomInteracting=true;
 if(!zoomFrameQueued){zoomFrameQueued=true;requestAnimationFrame(()=>{zoomFrameQueued=false;if(pendingZoom!==null){applyZoom(pendingZoom,pendingAnchorY);pendingZoom=null;if(!nativeGestureActive)settleZoomSoon();}});}
}
function setZoom(value,clientY){pendingZoom=null;applyZoom(value,clientY);finishZoom();}
$('zoomIn').onclick=()=>setZoom(zoom*1.25);
$('zoomOut').onclick=()=>setZoom(zoom/1.25);
$('timelineScroll').addEventListener('wheel',event=>{if(!event.ctrlKey)return;event.preventDefault();if(!nativeGestureActive)requestZoom((pendingZoom??zoom)*Math.exp(-event.deltaY*0.003),event.clientY);},{passive:false});
let gestureZoom=1;
$('timelineScroll').addEventListener('gesturestart',event=>{event.preventDefault();nativeGestureActive=true;if(zoomSettleTimer!==null){clearTimeout(zoomSettleTimer);zoomSettleTimer=null;}gestureZoom=pendingZoom??zoom;});
$('timelineScroll').addEventListener('gesturechange',event=>{event.preventDefault();requestZoom(gestureZoom*event.scale,event.clientY);});
$('timelineScroll').addEventListener('gestureend',event=>{event.preventDefault();nativeGestureActive=false;finishZoom();});
$('timelineScroll').addEventListener('scroll',()=>{if(zoomInteracting||paintQueued)return;paintQueued=true;requestAnimationFrame(()=>{paintQueued=false;paintVisibleTimeline();});},{passive:true});
document.addEventListener('visibilitychange',()=>{if(!document.hidden)refresh();});if(/[?&]tab=input(?:&|$)/.test(location.search||''))setView('input');else if(/[?&]tab=focus(?:&|$)/.test(location.search||''))setView('focus');setInterval(()=>refresh(),5000);refresh(true);
