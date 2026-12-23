'use strict';
(() => {
 const byId = id => document.getElementById(id);
 const number = value => (value || 0).toLocaleString();
 const fmtClock = new Intl.DateTimeFormat(undefined, {hour:'2-digit',minute:'2-digit'});
 const fmtRangeDateTime = new Intl.DateTimeFormat(undefined, {month:'short',day:'numeric',hour:'numeric',minute:'2-digit'});
 const fmtPrecise = new Intl.DateTimeFormat(undefined, {hour12:false,hour:'2-digit',minute:'2-digit',second:'2-digit',fractionalSecondDigits:3});
 const clock = value => fmtClock.format(value);
 const rangeTime = value => overview&&overview.end-overview.start>86400000?fmtRangeDateTime.format(value):clock(value);
 const preciseTime = value => fmtPrecise.format(value);
 // Physical virtual-key names from the macOS HIToolbox Events.h SDK header.
 const keyLabels = {"0":"A","1":"S","2":"D","3":"F","4":"H","5":"G","6":"Z","7":"X","8":"C","9":"V","11":"B","12":"Q","13":"W","14":"E","15":"R","16":"Y","17":"T","18":"1","19":"2","20":"3","21":"4","22":"6","23":"5","24":"Equal","25":"9","26":"7","27":"Minus","28":"8","29":"0","30":"RightBracket","31":"O","32":"U","33":"LeftBracket","34":"I","35":"P","37":"L","38":"J","39":"Quote","40":"K","41":"Semicolon","42":"Backslash","43":"Comma","44":"Slash","45":"N","46":"M","47":"Period","50":"Grave","65":"Num Decimal","67":"Num Multiply","69":"Num Plus","71":"Num Clear","75":"Num Divide","76":"Num Enter","78":"Num Minus","81":"Num Equals","82":"Num 0","83":"Num 1","84":"Num 2","85":"Num 3","86":"Num 4","87":"Num 5","88":"Num 6","89":"Num 7","91":"Num 8","92":"Num 9","36":"Return","48":"Tab","49":"Space","51":"Delete","53":"Escape","55":"Command","56":"Shift","57":"CapsLock","58":"Option","59":"Control","54":"RightCommand","60":"RightShift","61":"RightOption","62":"RightControl","63":"Function","64":"F17","72":"VolumeUp","73":"VolumeDown","74":"Mute","79":"F18","80":"F19","90":"F20","96":"F5","97":"F6","98":"F7","99":"F3","100":"F8","101":"F9","103":"F11","105":"F13","106":"F16","107":"F14","109":"F10","110":"ContextualMenu","111":"F12","113":"F15","114":"Help","115":"Home","116":"PageUp","117":"ForwardDelete","118":"F4","119":"End","120":"F2","121":"PageDown","122":"F1","123":"Left","124":"Right","125":"Down","126":"Up","10":"Section","93":"Yen","94":"Underscore","95":"Num Comma","102":"Eisu","104":"Kana"};
 const controlKeys=new Set([36,48,49,51,53,54,55,56,57,58,59,60,61,62,63,64,71,72,73,74,76,79,80,90,96,97,98,99,100,101,103,105,106,107,109,110,111,113,114,115,116,117,118,119,120,121,122,123,124,125,126,102,104]);
 const includeKey=code=>!byId('hideControlKeys').checked||!controlKeys.has(code);
 byId('hideControlKeys').checked=sessionStorage.getItem('dyad-hide-control-keys')!=='false';
 const keyName = code => keyLabels[code] || `Key ${code ?? '?'}`;
 const buttonName = value => ({0:'Left',1:'Right',2:'Middle'}[value] || `Button ${value ?? '?'}`);
 const node = (tag, text, cls) => {const n=document.createElement(tag);if(text!==undefined)n.textContent=text;if(cls)n.className=cls;return n;};
 let overview=null, detail=null, cellIndex=new Map(), currentRange=null, selected=null, controller=null, generation=0, mapTransform=null, binOptionsKey=null, displayOptionsKey=null, pendingKey=null, pendingEnd=null, lastLoadedKey=null, lastLoadedAt=0, waitingForTiming=false, waitingForce=false;
 function canvas(id, height) {
  const c=byId(id), width=Math.max(200,c.getBoundingClientRect().width), ratio=window.devicePixelRatio||1;
  const targetW=Math.round(width*ratio), targetH=Math.round(height*ratio);
  if(c.width!==targetW||c.height!==targetH){c.width=targetW;c.height=targetH;c.style.height=height+'px';}
  const ctx=c.getContext('2d');
  if(typeof ctx.setTransform==='function')ctx.setTransform(ratio,0,0,ratio,0,0);else ctx.scale(ratio,ratio);
  ctx.font='11px -apple-system, sans-serif';ctx.clearRect(0,0,width,height);
  return {c,ctx,width,height};
 }
 function drawChart() {
  if(!overview)return;
  const {ctx,width}=canvas('inputChart',290), left=80, right=12, plot=width-left-right, axisEnd=currentRange?.displayEnd||overview.end, span=axisEnd-overview.start;
  const series=[['keys','Keys','#a78bfa'],['clicks','Clicks','#fbbf24'],['moves','Movement','#38bdf8'],['scrolls','Scrolling','#34d399']];
  series.forEach(([field,label,color],row)=>{
   const y=row*65+12, max=Math.max(1,...overview.bins.map(b=>b[field]||0));
   ctx.fillStyle='#b9c6dc';ctx.fillText(label,0,y+17);
   ctx.fillStyle='#8293b0';ctx.fillText(number(max),0,y+34);
   ctx.fillStyle='#131826';ctx.fillRect(left,y,plot,48);
   ctx.strokeStyle='rgba(130,178,255,0.16)';ctx.lineWidth=1;ctx.strokeRect(left+.5,y+.5,plot-1,47);
   ctx.fillStyle=color;
   for(let i=0;i<overview.bins.length;i++){
    const bin=overview.bins[i],val=bin[field]||0;if(!val)continue;
    const x=left+(bin.start-overview.start)/span*plot, w=Math.max(1,Math.min(overview.bucket_ms,overview.end-bin.start)/span*plot-.6), h=val/max*44;
    ctx.fillRect(x,y+48-h,w,h);
   }
  });
  ctx.fillStyle='#94a6c4';for(let i=0;i<5;i++){ctx.textAlign=i===4?'right':i===0?'left':'center';ctx.fillText(rangeTime(overview.start+span*i/4),left+plot*i/4,285);}ctx.textAlign='left';
  const c=byId('inputChart');c._dyadPlot={left,top:12,width:plot,height:243,start:overview.start,end:axisEnd};
  c._dyadRows=overview.bins.map(row=>({row,from:(row.start-overview.start)/span,to:(Math.min(row.start+overview.bucket_ms,overview.end)-overview.start)/span}));
  if(span<=8*86400000)window.DyadCharts.midnights(ctx,overview.start,axisEnd,left,12,plot,243);window.DyadCharts.paint(c,ctx);
  byId('inputChart').setAttribute('aria-label',`${number(overview.totals.keys)} key presses, ${number(overview.totals.clicks)} clicks and ${number(overview.totals.moves)} movement samples. Use the period selector to inspect five minutes.`);
 }
 function drawMap() {
  if(!detail)return;
  const {ctx,width,height}=canvas('mouseMap',340), mode=byId('mapMode').value, size=detail.cell_size;
  const displays=detail.display_layout?.displays||[], scope=byId('mapScope'), choice=scope.value||'auto';
  const optionsKey=JSON.stringify(displays.map(d=>[d.id,d.name,d.main]));
  if(optionsKey!==displayOptionsKey){scope.replaceChildren(new Option('Current main display','auto'),new Option('All recorded positions','all'));for(const d of displays)scope.add(new Option(d.name||`Display ${d.id}`,String(d.id)));scope.value=choice;displayOptionsKey=optionsKey;}
  const display=choice==='all'?null:choice==='auto'?(displays.find(d=>d.main)||displays[0]):displays.find(d=>String(d.id)===choice);
  const allCells=detail.cells, paths=detail.paths;
  const points=allCells.map(c=>[c.x,c.y]);
  ctx.fillStyle='#111520';ctx.fillRect(0,0,width,height);mapTransform=null;
  if(!points.length&&!display){ctx.fillStyle='#94a6c4';ctx.fillText('No pointer activity in this range.',20,35);byId('mapNote').textContent='Move the pointer or select a different day / time period.';return;}
  // Current screen bounds stay stable while switching modes and time periods.
  // All-positions mode uses the same full range for clicks, moves and paths.
  const minX=display?display.x:Math.min(...points.map(p=>p[0])), minY=display?display.y:Math.min(...points.map(p=>p[1]));
  const maxX=display?display.x+display.width:Math.max(...points.map(p=>p[0]))+size;
  const maxY=display?display.y+display.height:Math.max(...points.map(p=>p[1]))+size;
  const scale=Math.min((width-40)/(maxX-minX),(height-60)/(maxY-minY)), ox=(width-(maxX-minX)*scale)/2, oy=25+(height-60-(maxY-minY)*scale)/2;
  mapTransform={scale,ox,oy,minX,minY,width:(maxX-minX)*scale,height:(maxY-minY)*scale};
  const visible=allCells.filter(c=>c.x<maxX&&c.x+size>minX&&c.y<maxY&&c.y+size>minY);
  const cells=visible.filter(c=>mode==='paths'?c.moves:c[mode]);
  ctx.fillStyle='#182032';ctx.fillRect(ox,oy,(maxX-minX)*scale,(maxY-minY)*scale);
  ctx.save();ctx.beginPath();ctx.rect(ox,oy,(maxX-minX)*scale,(maxY-minY)*scale);ctx.clip();
  const dpr=window.devicePixelRatio||1, snap=v=>Math.round(v*dpr)/dpr;
  const cellRect=(x,y)=>{const left=snap(ox+(x-minX)*scale),top=snap(oy+(y-minY)*scale);return [left,top,snap(ox+(x+size-minX)*scale)-left,snap(oy+(y+size-minY)*scale)-top];};

  if(mode==='paths'){
   ctx.lineWidth=1.5;
   for(const p of paths){ctx.strokeStyle=p[5]?'rgba(251,191,36,0.82)':'rgba(52,211,153,0.78)';ctx.beginPath();ctx.moveTo(ox+(p[0]-minX)*scale,oy+(p[1]-minY)*scale);ctx.lineTo(ox+(p[2]-minX)*scale,oy+(p[3]-minY)*scale);ctx.stroke();}
  }else{
   const max=Math.max(1,...cells.map(c=>c[mode])), invLogMax=1/Math.log1p(max);
   for(const c of cells){const strength=.22+.78*Math.log1p(c[mode])*invLogMax;ctx.fillStyle=mode==='clicks'?`rgba(251,191,36,${strength})`:`rgba(52,211,153,${strength})`;ctx.fillRect(...cellRect(c.x,c.y));}
  }
  if(mode!=='paths'){
   ctx.strokeStyle='rgba(136,178,255,0.14)';ctx.lineWidth=1/dpr;ctx.beginPath();
   for(let x=Math.ceil(minX/size)*size;x<maxX;x+=size){const px=snap(ox+(x-minX)*scale)+.5/dpr;ctx.moveTo(px,oy);ctx.lineTo(px,oy+(maxY-minY)*scale);}
   for(let y=Math.ceil(minY/size)*size;y<maxY;y+=size){const py=snap(oy+(y-minY)*scale)+.5/dpr;ctx.moveTo(ox,py);ctx.lineTo(ox+(maxX-minX)*scale,py);}
   ctx.stroke();
  }
  ctx.restore();ctx.strokeStyle='rgba(125,211,252,0.68)';ctx.lineWidth=1;
  for(const d of (display?[display]:displays)){ctx.strokeRect(ox+(d.x-minX)*scale,oy+(d.y-minY)*scale,d.width*scale,d.height*scale);}
  ctx.fillStyle='#c5d3ea';ctx.fillText(display?`${display.name||'Display'} · ${display.width} × ${display.height}`:'All recorded positions · current display outlines',10,15);
  ctx.fillStyle='#8293b0';ctx.fillText(`x ${Math.round(minX)}…${Math.round(maxX)} · y ${Math.round(minY)}…${Math.round(maxY)}`,10,height-8);
  const activity=mode==='paths'?`${number(paths.length)} recent path segments${paths.length?', ending '+clock(paths.at(-1)[4]):''}. Green: movement; amber: drag.`:`${mode==='clicks'?'Click':'Movement'} heatmap; brighter means more activity.`;
  const context=display?'Current display layout, not historical monitor geometry. Earlier off-screen positions are available under All recorded positions.':'Older display layouts can place activity above or beside the current screen.';
  byId('mapNote').textContent=activity+' '+context+(selected===null?'':' Only the selected period is shown.');
 }
 function drawKeys() {
  const host=byId('keyFrequency');
  const keys=detail.keys.filter(entry=>includeKey(entry.code));
  if(!keys.length){host.replaceChildren(node('p','No matching key presses in this range.','chart-note'));return;}
  const max=keys[0].count, rows=[];
  for(const entry of keys.slice(0,16)){
   const row=node('div',undefined,'key-frequency'), label=node('span',keyName(entry.code)), bar=node('div',undefined,'key-bar'), fill=node('i');
   fill.style.width=entry.count/max*100+'%';bar.append(fill);row.append(label,bar,node('span',number(entry.count)));window.DyadUI.bind(row,`Physical code ${entry.code}: ${number(entry.count)} presses`);rows.push(row);
  }
  host.replaceChildren(...rows);
 }
 function modifiers(flags) {return [[1<<20,'⌘'],[1<<19,'⌥'],[1<<18,'⌃'],[1<<17,'⇧'],[1<<16,'Caps'],[1<<23,'Fn']].filter(([mask])=>(flags&mask)!==0).map(([,name])=>name).join(' ')||'—';}
 function drawLog() {
  if(!detail)return;
  const host=byId('inputEvents'), mode=byId('inputKind').value;
  const isKey=r=>r.kind===2||r.kind===16;
  const rows=detail.recent.filter(r=>(!isKey(r)||includeKey(r.code))&&(mode==='all'||(mode==='keys'?isKey(r):!isKey(r))));
  byId('logCount').textContent=`· ${number(rows.length)} shown`;
  const rowNodes=[];
  for(const item of rows){const row=node('tr');row.append(node('td',preciseTime(item.timestamp)),node('td',isKey(item)?keyName(item.code)+(item.kind===16?' key up':''):buttonName(item.button)+(item.kind===11?' mouse down':' mouse up')),node('td',String(isKey(item)?item.code:item.button)),node('td',modifiers(item.flags)+(item.repeat?' · repeat':'')+(item.event_details?.hold_ns!==undefined?` · held ${(item.event_details.hold_ns/1e6).toFixed(1)} ms`:item.event_details?.pairing_status==='unmatched_release'?' · unmatched release':'')));rowNodes.push(row);}
  if(!rowNodes.length){const row=node('tr'),cell=node('td','No matching events in this range.');cell.colSpan=4;row.append(cell);rowNodes.push(row);}
  host.replaceChildren(...rowNodes);
 }
 function renderOverview(data) {
  overview=data;const t=data.totals;
  const minutes=data.bucket_ms/60000,period=minutes<60?`${minutes}-minute`:`${minutes/60}-hour`;
  byId('inputResolution').textContent=`${period} bins · each row has its own scale`;
  byId('inputPeriodLabel').textContent=`Inspect a ${period} period`;
  byId('keyTotal').textContent=number(t.keys);byId('keyExtra').textContent=`${number(t.key_releases||0)} releases · ${number(t.repeats)} repeats · ${number(t.modifiers)} modifier changes`;
  byId('clickTotal').textContent=number(t.clicks);byId('clickExtra').textContent=data.buttons.map(b=>`${buttonName(b.button)} ${number(b.count)}`).join(' · ')||'No clicks in this range';
  byId('moveTotal').textContent=number(t.moves);byId('moveExtra').textContent=`${number(t.drags)} drag samples · ${number(t.observations)} observed motion events · ${number(t.scrolls)} scroll samples`;
  byId('inputUpdated').textContent=data.last?'Last input '+clock(data.last):'No input recorded in this range';
  const select=byId('inputBin'),options=data.bins.filter(bin=>bin.keys+bin.moves+bin.clicks+(bin.scrolls||0)).map(bin=>[`${rangeTime(bin.start)} · ${number(bin.keys)} keys / ${number(bin.clicks)} clicks`,String(bin.start)]),optionsKey=JSON.stringify(options.map(([,value])=>value));
  if(optionsKey!==binOptionsKey){select.replaceChildren(new Option('Full range',''));for(const [label,value]of options)select.add(new Option(label,value));binOptionsKey=optionsKey;}
  else options.forEach(([label],index)=>{if(select.options[index+1].text!==label)select.options[index+1].text=label;});
  select.value=selected===null?'':String(selected);drawChart();
 }
 function renderDetail(data) {
  detail=data;
  cellIndex=new Map();
  for(const c of data.cells)cellIndex.set(`${c.x},${c.y}`,c);
  drawMap();drawKeys();drawLog();window.DyadUI.refresh();
  byId('inputScope').textContent=selected===null?'Full selected range':`${rangeTime(data.start)}–${rangeTime(data.end)} · ${number(data.totals.keys)} keys · ${number(data.totals.clicks)} clicks`;
 }
 async function load(start,end,signal) {
  const auth=sessionStorage.getItem('dyad-viewer-token');
  const exclude=byId('excludeGameMouse').checked!==false?'1':'0';
  const response=await fetch(`/api/input?start=${start}&end=${end}&exclude_game_mouse=${exclude}`,{headers:{Authorization:'Bearer '+auth},cache:'no-store',signal});
  if(!response.ok)throw Error('Input activity could not load ('+response.status+').');return response.json();
 }
 async function refreshInput(force=false) {
  if(!currentRange||byId('inputView').hidden)return;
  const {start,end}=currentRange,exclude=byId('excludeGameMouse').checked!==false;
  const key=`${start}|${selected}|${exclude}|${currentRange.displayEnd??end}`;
  if(pendingKey===key&&Math.abs(end-pendingEnd)<30000)return;
  const refreshAfter=3600000;
  if(!force&&overview&&key===lastLoadedKey&&Date.now()-lastLoadedAt<refreshAfter){
   byId('inputUpdated').textContent=overview.last?'Last input '+clock(overview.last):'No input recorded in this range';
   byId('inputUpdated').classList.remove('is-loading');return;
  }
  controller?.abort();controller=new AbortController();const thisGeneration=++generation;
  pendingKey=key;pendingEnd=end;
  byId('inputUpdated').textContent='Loading input activity…';byId('inputUpdated').classList.add('is-loading');
  try {
   const signal=controller.signal;
   const full=await load(start,end,signal);
   const focused=selected===null?full:await load(selected,Math.min(selected+full.bucket_ms,end),signal);
   if(thisGeneration!==generation)return;
   renderOverview(full);renderDetail(focused);lastLoadedKey=key;lastLoadedAt=Date.now();const errors=[...new Set([...full.errors,...focused.errors])];byId('inputError').textContent=errors.join('; ');byId('inputError').hidden=!errors.length;
  } catch(e){if(e.name!=='AbortError'){byId('inputError').hidden=false;byId('inputError').textContent=e.message;byId('inputUpdated').textContent='Input activity unavailable';}}
  finally{if(thisGeneration===generation){pendingKey=null;byId('inputUpdated').classList.remove('is-loading');}}
 }
 function refreshWithTimingPriority(force=false){
  if(currentRange&&currentRange.end-currentRange.start>4*86400000){
   waitingForTiming=true;waitingForce=waitingForce||force;byId('inputUpdated').textContent='Waiting for timing charts…';byId('inputUpdated').classList.add('is-loading');
  }else refreshInput(force);
 }
 document.addEventListener('dyad-timing-settled',()=>{if(waitingForTiming){waitingForTiming=false;const force=waitingForce;waitingForce=false;refreshInput(force);}});
 document.addEventListener('dyad-range',e=>{if(!currentRange||e.detail.start!==currentRange.start||e.detail.displayEnd!==currentRange.displayEnd||selected!==null&&selected>=e.detail.end)selected=null;currentRange=e.detail;refreshWithTimingPriority(e.detail.force===true);});
 document.addEventListener('dyad-input-settings',()=>refreshWithTimingPriority(true));
 document.addEventListener('dyad-tab',e=>{if(e.detail.view==='input'){if(!currentRange&&typeof range==='function'){const [start,end,displayEnd]=range();currentRange={start,end,displayEnd};}refreshWithTimingPriority();drawChart();drawMap();}else{waitingForTiming=false;controller?.abort();}});
 byId('jumpInput').onclick=()=>document.querySelector('[data-view="input"]').click();
 byId('inputBin').onchange=()=>{selected=byId('inputBin').value===''?null:Number(byId('inputBin').value);refreshInput();};
 byId('clearInput').onclick=()=>{selected=null;refreshInput();};
 byId('mapScope').onchange=drawMap;
 byId('hideControlKeys').onchange=()=>{sessionStorage.setItem('dyad-hide-control-keys',String(byId('hideControlKeys').checked));if(detail){drawKeys();drawLog();}};
 byId('mapMode').onchange=drawMap;byId('inputKind').onchange=drawLog;
 window.DyadCharts.attach(byId('inputChart'),drawChart,item=>{const b=item.row;return `${rangeTime(b.start)}: ${number(b.keys)} keys, ${number(b.clicks)} clicks, ${number(b.moves)} movement samples, ${number(b.scrolls)} scroll samples`;});
 window.DyadUI.bind(byId('mouseMap'),e=>{if(!mapTransform||!detail)return '';const r=byId('mouseMap').getBoundingClientRect(),m=mapTransform,px=e.clientX-r.left,py=e.clientY-r.top;if(px<m.ox||px>m.ox+m.width||py<m.oy||py>m.oy+m.height)return '';const x=(px-m.ox)/m.scale+m.minX,y=(py-m.oy)/m.scale+m.minY,size=detail.cell_size;const cell=cellIndex.get(`${Math.floor(x/size)*size},${Math.floor(y/size)*size}`);return `x ${Math.round(x)}, y ${Math.round(y)}\n${number(cell?.clicks)} clicks · ${number(cell?.moves)} movement samples\nCounts within a ${size} × ${size} display cell`;});
 let resizeTimer;window.addEventListener('resize',()=>{clearTimeout(resizeTimer);resizeTimer=setTimeout(()=>{drawChart();drawMap();},120);});
})();
