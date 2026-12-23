'use strict';
(() => {
 const byId=id=>document.getElementById(id),dayMs=86_400_000;
 const metrics=[
  {field:'double_click_interval',canvas:'doubleClickChart',count:'doubleClickCount',title:'Double-click gap',number:1,description:'Milliseconds between the two clicks of a double-click.',group:'Click timing',unit:'ms',color:'#fbbf24'},
  {field:'mouse_speed',canvas:'mouseSpeedChart',count:'mouseSpeedCount',title:'Pointer speed',number:2,description:'How fast the pointer travels while it is moving.',group:'Pointer movement',unit:'screen units/s',color:'#38bdf8'},
  {field:'key_interval',canvas:'keyIntervalChart',count:'keyIntervalCount',title:'Typing rhythm (key proxy)',number:3,description:'Text-like key intervals, 40–2000 ms apart. Excludes known games, Face Search, shortcuts and navigation; retains short text. Some action keys can still resemble typing.',group:'Keyboard timing',unit:'ms',color:'#a78bfa'},
  {field:'mouse_pace',title:'Pointer pace',number:4,description:'Time to travel 100 screen units. Lower values mean faster movement.',group:'Pointer movement',unit:'ms / 100 screen units',color:'#38bdf8'},
  {field:'movement_duration',title:'Movement duration',number:5,description:'Length of one continuous movement; a gap over 200 ms starts a new one.',group:'Pointer movement',unit:'ms',color:'#38bdf8'},
  {field:'movement_distance',title:'Movement distance',number:6,description:'Observed distance covered in one continuous movement.',group:'Pointer movement',unit:'screen units',color:'#38bdf8'},
  {field:'key_hold',title:'Key hold',number:7,description:'Time from key down to its matched release.',group:'Keyboard timing',unit:'ms',color:'#a78bfa'},
  {field:'click_interval',title:'Click gap',number:8,description:'Time between clicks of the same button, up to two seconds apart.',group:'Click timing',unit:'ms',color:'#fbbf24'},
  {field:'click_hold',title:'Button hold',number:9,description:'Time from mouse button down to its matched release.',group:'Click timing',unit:'ms',color:'#fbbf24'},
  {field:'scroll_speed',title:'Scroll speed',number:10,description:'Recorded scroll distance per second, including momentum.',group:'Scrolling',unit:'scroll units/s',color:'#34d399'},
  {field:'scroll_interval',title:'Scroll rhythm',number:11,description:'Time between recorded scroll samples, up to two seconds apart.',group:'Scrolling',unit:'ms',color:'#34d399'}
 ];
 let data=null,fullEnd=null,lastKey='',loadedAt=0,controller=null,generation=0,loadingKey=null;
 const responseCache=new Map();
 let clockRange=null;
 byId('timingSmoothing').value=localStorage.getItem('dyad-timing-smoothing')||'gentle';
 byId('timingUncertainty').value=localStorage.getItem('dyad-timing-uncertainty')||'se';
 const fmtClock=new Intl.DateTimeFormat(undefined,{hour:'numeric',minute:'2-digit'});
 const fmtDateTime=new Intl.DateTimeFormat(undefined,{month:'short',day:'numeric',hour:'numeric',minute:'2-digit'});
 const fmtDate=new Intl.DateTimeFormat(undefined,{month:'short',day:'numeric'});
 const fmtCalcTime=new Intl.DateTimeFormat(undefined,{hour:'numeric',minute:'2-digit',second:'2-digit'});
 const fmtNum=new Intl.NumberFormat(undefined,{maximumFractionDigits:2});
 const metricLabel=metric=>`${metric.code} · ${metric.title}`;
 const clockLabel=offset=>{const minutes=((data.day_start_minutes||0)+offset/60000)%1440;return fmtClock.format(new Date(2000,0,1,Math.floor(minutes/60),Math.floor(minutes%60)));};
 const number=value=>fmtNum.format(Number(value));
 const dateTime=value=>fmtDateTime.format(value);
 const bucketLabel=ms=>ms<3_600_000?`${ms/60_000}-minute`:`${ms/3_600_000}-hour`;
 function card(host,metric,id){
  const article=document.createElement('article'),heading=document.createElement('div'),title=document.createElement('h3'),count=document.createElement('span'),canvas=document.createElement('canvas');
  heading.className='chart-heading';title.textContent=metricLabel(metric);count.id=id+'Count';heading.append(title,count);
  canvas.id=id;canvas.height=190;canvas.setAttribute('role','img');const description=document.createElement('p');description.className='metric-description';description.textContent=metric.description;article.append(heading,description,canvas);byId(host).append(article);
  return id;
 }
 const groups=new Map();
 for(const [letter,group] of [['A','Pointer movement'],['B','Keyboard timing'],['C','Click timing'],['D','Scrolling']]){
  const section=document.createElement('section'),title=document.createElement('h3'),graphs=document.createElement('div');
  title.textContent=letter+'. '+group;
  metrics.filter(metric=>metric.group===group).forEach((metric,index)=>metric.code=letter+(index+1));section.className='metric-group';graphs.className='timing-graphs';graphs.id='timingGroup'+groups.size;
  section.append(title,graphs);byId('timingMetricGroups').append(section);groups.set(group,graphs.id);
 }
 metrics.sort((a,b)=>a.code.localeCompare(b.code));
 for(const metric of metrics){
  metric.canvas=card(groups.get(metric.group),metric,metric.canvas||metric.field+'Chart');metric.count=metric.canvas+'Count';
  metric.dailyCanvas=card('dailyTimingGraphs',metric,metric.field+'DailyChart');
 }
 function summary(rows){
  const present=rows.filter(row=>row.count&&Number.isFinite(row.mean)),count=present.reduce((n,r)=>n+r.count,0),weight=present.reduce((n,r)=>n+(r.weight??r.count),0);
  return {count,weight,mean:weight?present.reduce((n,r)=>n+r.mean*(r.weight??r.count),0)/weight:null,
   duration_ms:present.reduce((n,r)=>n+(r.duration_ms||0),0),distance:present.reduce((n,r)=>n+(r.distance||0),0),
   min:present.length?Math.min(...present.map(r=>r.min??r.mean)):null,max:present.length?Math.max(...present.map(r=>r.max??r.mean)):null};
 }
 function dayBounds(day){const start=new Date(day+'T00:00:00');start.setMinutes(data.day_start_minutes||0);const end=new Date(start);end.setDate(end.getDate()+1);return [start.getTime(),end.getTime()];}
 function rowsFor(metric,daily=false){
  if(!data.overlay_days)return data.series[metric.field]||[];
  data._rows??={};const key=metric.field+(daily?'daily':'');if(data._rows[key])return data._rows[key];
  const days=data.daily_series?.[metric.field]||[];
  if(daily){
   const profiles=new Map(days.map(day=>[day.day,day])),rows=[],date=new Date(data.start);date.setMinutes(date.getMinutes()-(data.day_start_minutes||0));
   while(date.getTime()<fullEnd){
    const day=`${date.getFullYear()}-${String(date.getMonth()+1).padStart(2,'0')}-${String(date.getDate()).padStart(2,'0')}`;
    const [start,end]=dayBounds(day);if(start>=fullEnd)break;rows.push({...summary(profiles.get(day)?.series||[]),start,end,day});date.setDate(date.getDate()+1);
   }
   return data._rows[key]=rows;
  }
  const rows=[];
  for(const day of days){
   const [dayStart]=dayBounds(day.day);
   for(const row of day.series){
    const bucketStart=dayStart+row.start,start=Math.max(data.start,bucketStart),end=Math.min(bucketStart+data.bucket_ms,data.end);if(start<end)rows.push({...row,start,end});
   }
  }
  return data._rows[key]=rows.sort((a,b)=>a.start-b.start);
 }
 function clockRows(metric){
  data._clockRows??={};if(data._clockRows[metric.field])return data._clockRows[metric.field];
  const slots=Array.from({length:dayMs/data.bucket_ms},()=>[]);
  for(const day of data.daily_series?.[metric.field]||[]){
   const [dayStart]=dayBounds(day.day),perDay=new Map();
   for(const row of day.series){if(!row.count)continue;
    const date=new Date(dayStart+row.start),minute=(date.getHours()*60+date.getMinutes()-data.day_start_minutes+1440)%1440,index=Math.floor(minute*60000/data.bucket_ms);
    if(!perDay.has(index))perDay.set(index,[]);perDay.get(index).push(row);
   }
   for(const [index,rows]of perDay)slots[index].push(summary(rows));
  }
  return data._clockRows[metric.field]=slots.map((days,index)=>{
   const mean=days.length?days.reduce((sum,r)=>sum+r.mean,0)/days.length:null;
   return {start:index*data.bucket_ms,end:(index+1)*data.bucket_ms,clock:true,days:days.length,
    count:days.reduce((sum,r)=>sum+r.count,0),day_samples_min:days.length?Math.min(...days.map(r=>r.count)):0,day_samples_max:days.length?Math.max(...days.map(r=>r.count)):0,mean,sd:days.length>1?Math.sqrt(days.reduce((sum,r)=>sum+(r.mean-mean)**2,0)/(days.length-1)):null};
  });
 }
 function uncertainty(metric,row){
  const mode=byId('timingUncertainty').value||'se';if(mode==='off'||!Number.isFinite(row.sd))return null;
  if(mode==='sd')return row.sd;
  const n=row.clock?row.days:row.count;
  // Distance-weighted pace lacks the squared weights required for effective N.
  if(metric.field==='mouse_pace'&&!row.clock)return null;
  return n>1?row.sd/Math.sqrt(n):null;
 }
 function smooth(metric,rows,daily,clock,axisStart,axisEnd){
  const mode=byId('timingSmoothing').value||'gentle';if(mode==='off')return [];
  data._smooth??={};
  const cacheKey=`${metric.field}|${daily}|${clock}|${mode}|${axisStart}|${axisEnd}`;
  if(data._smooth[cacheKey])return data._smooth[cacheKey];
  const span=fullEnd-data.start;
  const win=daily?(span<=8*dayMs?(mode==='strong'?5:3):(mode==='strong'?14:7))*dayMs:(mode==='strong'?9:5)*data.bucket_ms;
  const half=win/2,present=rows.filter(row=>row.count),result=new Array(present.length);
  let left=0,right=0;
  for(let i=0;i<present.length;i++){
   const row=present[i],lo=row.start-half,hi=row.start+half;
   while(left<present.length&&present[left].start<lo)left++;
   while(right<present.length&&present[right].start<=hi)right++;
   let total=0,weighted=0;
   for(let j=left;j<right;j++){
    const other=present[j],w=clock?Math.max(1,other.days||0):(other.weight??other.count);
    total+=w;weighted+=other.mean*w;
   }
   result[i]={...row,trend:weighted/total,maxGap:win};
  }
  return data._smooth[cacheKey]=result;
 }
 function tooltip(metric,item){
  const row=item.row,period=row.clock?`${clockLabel(row.start)}–${clockLabel(row.end)} · averaged across ${row.days} ${row.days===1?'day':'days'}`:row.day?`${row.day} (configured day)`:`${dateTime(row.start)}–${dateTime(row.end??row.start+data.bucket_ms)}`;
  if(!row.count)return period+'\nNo qualifying samples';
  return `${period}\n${metricLabel(metric)}: ${number(row.mean)} ${metric.unit}\n${number(row.count)} samples${row.clock?`\nEqual weight per day · ${number(row.day_samples_min)}–${number(row.day_samples_max)} samples/day`:''}${byId('timingUncertainty').value==='se'&&Number.isFinite(uncertainty(metric,row))?` · SE ${number(uncertainty(metric,row))} ${metric.unit}`:''}${Number.isFinite(row.sd)?` · SD ${number(row.sd)} ${metric.unit}`:''}${row.duration_ms?`\nMoving time: ${number(row.duration_ms/1000)} s · distance: ${number(row.distance)} screen units`:''}`;
 }
 function draw(metric,daily=false){
  if(!data||byId('inputView').hidden)return;
  const canvas=byId(daily?metric.dailyCanvas:metric.canvas),width=Math.max(200,canvas.getBoundingClientRect().width),height=190,ratio=window.devicePixelRatio||1;
  const targetW=Math.round(width*ratio),targetH=Math.round(height*ratio);
  if(canvas.width!==targetW||canvas.height!==targetH){canvas.width=targetW;canvas.height=targetH;canvas.style.height=height+'px';}
  const ctx=canvas.getContext('2d');
  if(typeof ctx.setTransform==='function')ctx.setTransform(ratio,0,0,ratio,0,0);else ctx.scale(ratio,ratio);
  ctx.clearRect(0,0,width,height);ctx.font='10px -apple-system, sans-serif';
  const left=64,right=12,top=13,bottom=32,plotW=width-left-right,plotH=height-top-bottom;
  const clock=!daily&&data.overlay_days,axisStart=clock?(clockRange?.start??0):data.start,axisEnd=clock?(clockRange?.end??dayMs):fullEnd;
  const rows=(clock?clockRows(metric):rowsFor(metric,daily)).filter(row=>row.start<axisEnd&&(row.end??row.start+data.bucket_ms)>axisStart),available=rows.filter(row=>row.count),total=available.reduce((sum,row)=>sum+row.count,0);
  byId(daily?metric.dailyCanvas+'Count':metric.count).textContent=number(total)+' samples · '+metric.unit;
  canvas.setAttribute('aria-label',`${metricLabel(metric)}, ${total} samples. ${daily?'Daily average bars':clock?'Average by time of day across selected days':'Time averages with selectable error bars and smoothing'}. Drag to zoom; Escape resets the range.`);
  canvas._dyadPlot={left,top,width:plotW,height:plotH,start:axisStart,end:axisEnd};
  canvas._dyadRows=rows.map(row=>({row,from:(row.start-axisStart)/(axisEnd-axisStart),to:((row.end??row.start+data.bucket_ms)-axisStart)/(axisEnd-axisStart)}));
  ctx.fillStyle='#131826';ctx.fillRect(left,top,plotW,plotH);
  ctx.strokeStyle='rgba(130,178,255,0.16)';ctx.lineWidth=1;ctx.strokeRect(left+.5,top+.5,plotW-1,plotH-1);
  // Scale to measured averages only. Whiskers are clipped, never axis drivers.
  const means=available.map(row=>row.mean),minimum=means.length?Math.min(...means):0,maximum=means.length?Math.max(...means):1;
  const padding=Math.max((maximum-minimum)*.12,Math.abs(maximum)*.03,.01);
  const min=daily?0:Math.max(0,minimum-padding),max=Math.max(min+.01,maximum+padding);
  canvas._dyadYDomain={min,max};
  const x=epoch=>left+(epoch-axisStart)/(axisEnd-axisStart)*plotW,y=value=>top+plotH-(value-min)/(max-min)*plotH;
  for(let i=0;i<=2;i++){const yy=top+plotH*i/2;ctx.strokeStyle='rgba(136,178,255,0.15)';ctx.beginPath();ctx.moveTo(left,yy);ctx.lineTo(left+plotW,yy);ctx.stroke();ctx.fillStyle='#94a6c4';ctx.textAlign='right';ctx.fillText(number(max-(max-min)*i/2),left-6,yy+3);}
  const multiDaySpan=fullEnd-data.start>dayMs;
  for(let i=0;i<=4;i++){
   const tick=axisStart+(axisEnd-axisStart)*i/4;ctx.fillStyle='#94a6c4';ctx.textAlign=i===0?'left':i===4?'right':'center';
   ctx.fillText(clock?clockLabel(tick):multiDaySpan?fmtDate.format(tick):fmtClock.format(tick),x(tick),height-8);
  }
  ctx.save();ctx.beginPath();ctx.rect(left,top,plotW,plotH);ctx.clip();
  if(!available.length){ctx.fillStyle='#8293b0';ctx.textAlign='center';ctx.fillText('No qualifying samples in this range',left+plotW/2,top+plotH/2);}
  if(daily){
   ctx.fillStyle=metric.color;
   for(const row of available){const a=x(row.start),b=x(row.end);ctx.fillRect(a+1,y(row.mean),Math.max(1,b-a-2),top+plotH-y(row.mean));}
  }else{
   ctx.strokeStyle=metric.color;ctx.fillStyle=metric.color;ctx.lineWidth=1.5;ctx.beginPath();let previous=null;
   for(const row of rows){if(!row.count){previous=null;continue;}const xx=x(row.start+Math.min(data.bucket_ms,(row.end??Infinity)-row.start)/2),yy=y(row.mean);if(previous!==null&&row.start-previous<=data.bucket_ms*1.01)ctx.lineTo(xx,yy);else ctx.moveTo(xx,yy);previous=row.start;}
   ctx.stroke();ctx.lineWidth=1;
   for(const row of available){const xx=x(row.start+Math.min(data.bucket_ms,(row.end??Infinity)-row.start)/2),yy=y(row.mean);
    const error=uncertainty(metric,row);
    if(Number.isFinite(error)){const high=y(row.mean+error),low=y(Math.max(0,row.mean-error));ctx.save();ctx.globalAlpha=0.55;ctx.beginPath();ctx.moveTo(xx,high);ctx.lineTo(xx,low);ctx.moveTo(xx-3,high);ctx.lineTo(xx+3,high);ctx.moveTo(xx-3,low);ctx.lineTo(xx+3,low);ctx.stroke();ctx.restore();}
    ctx.beginPath();ctx.arc(xx,yy,3.2,0,Math.PI*2);ctx.fill();
   }
  }
  const trend=smooth(metric,rows,daily,clock,axisStart,axisEnd);
  if(trend.length){ctx.strokeStyle=daily?'#fde68a':metric.color;ctx.lineWidth=2.5;ctx.beginPath();let previous=null;
   for(const row of trend){const center=row.start+((row.end??row.start+data.bucket_ms)-row.start)/2;
    if(previous!==null&&row.start-previous<=row.maxGap)ctx.lineTo(x(center),y(row.trend));else ctx.moveTo(x(center),y(row.trend));previous=row.start;
   }ctx.stroke();
  }
  if(!daily&&!clock&&fullEnd-data.start<=8*dayMs)window.DyadCharts.midnights(ctx,data.start,fullEnd,left,top,plotW,plotH);window.DyadCharts.paint(canvas,ctx);ctx.restore();
 }
 function drawAll(){
  const daily=Boolean(data?.overlay_days);byId('dailyTimingSection').hidden=!daily;byId('jumpDailyAverages').hidden=!daily;
  byId('timingViewHeading').textContent=daily?'Typical day · averaged by time of day':'Throughout the selected range';
  for(const metric of metrics){draw(metric);if(daily)draw(metric,true);}
  if(!data)return;
  const speed=summary(rowsFor(metrics.find(m=>m.field==='mouse_speed'))),runs=summary(rowsFor(metrics.find(m=>m.field==='movement_duration')));
  byId('movementStats').textContent=`Qualified moving time: ${number(speed.duration_ms/1000)} s · distance: ${number(speed.distance)} screen units · ${number(runs.count)} continuous movements${runs.count?` · average duration ${number(runs.mean)} ms · shortest ${number(runs.min)} ms / longest ${number(runs.max)} ms`:''}. Movements join consecutive moving samples at most 200 ms apart; recording and range boundaries split movements. Pointer pace = moving time ÷ distance × 100; lower means faster. Scroll speed uses recorded coalesced deltas, including momentum; it is separate from pointer speed.`;
 }
 for(const metric of metrics){for(const daily of [false,true])window.DyadCharts.attach(byId(daily?metric.dailyCanvas:metric.canvas),()=>draw(metric,daily),item=>tooltip(metric,item),bounds=>{if(!daily&&data?.overlay_days){clockRange=bounds;byId('resetClockRange').hidden=false;drawAll();}else document.dispatchEvent(new CustomEvent('dyad-brush',{detail:bounds}));});}
 for(const [id,key]of [['timingSmoothing','dyad-timing-smoothing'],['timingUncertainty','dyad-timing-uncertainty']])byId(id).onchange=()=>{localStorage.setItem(key,byId(id).value);drawAll();};
 byId('jumpDailyAverages').onclick=()=>byId('dailyTimingSection').scrollIntoView({block:'start',behavior:'smooth'});
 byId('resetClockRange').onclick=()=>{clockRange=null;byId('resetClockRange').hidden=true;drawAll();};
 document.addEventListener('dyad-reset-range',()=>{clockRange=null;byId('resetClockRange').hidden=true;});
 async function refresh(force=false,requestedAt=Infinity){
  if(byId('inputView').hidden)return;
  const [start,end,displayEnd]=range(),selected=document.querySelector('#range [aria-pressed="true"]')?.dataset.range||'day';
  const exclude=byId('excludeGameMouse').checked!==false?'1':'0',overlay=displayEnd-start>=2.5*dayMs,dayStart=byId('dayStart').value||'07:00';
  const [startHour,startMinute]=dayStart.split(':').map(Number),dayStartMinutes=startHour*60+startMinute;
  const brushed=typeof customRange!=='undefined'&&customRange!==null;
  const key=`${selected}|${!brushed&&(selected==='hour'||selected==='six')?'rolling':start+'|'+displayEnd}|${exclude}|${dayStart}`;
  if(end<=start){byId('timingError').hidden=false;byId('timingError').textContent='Choose today or a past date.';return;}
  // A tab-open and its pending range response can describe the same calculation.
  if(loadingKey===key)return;
  if(force&&key===lastKey&&loadedAt>=requestedAt)force=false;
  const refreshAfter=3600000;
  if(!force&&data&&key===lastKey&&(Date.now()-loadedAt<refreshAfter)){drawAll();document.dispatchEvent(new CustomEvent('dyad-timing-settled'));return;}
  controller?.abort();controller=new AbortController();const current=++generation;loadingKey=key;
  const startedAt=Date.now();byId('timingLoading').hidden=false;byId('timingError').hidden=true;document.querySelector('.timing-section').classList.add('is-loading');
  if(key!==lastKey){clockRange=null;byId('resetClockRange').hidden=true;data=null;byId('timingCalculated').hidden=true;byId('dailyTimingSection').hidden=true;for(const metric of metrics){const canvas=byId(metric.canvas);canvas._dyadPlot=null;canvas._dyadRows=[];canvas.getContext('2d').clearRect(0,0,canvas.width,canvas.height);byId(metric.count).textContent='—';}}
  try{
   const token=sessionStorage.getItem('dyad-viewer-token');
   let cached=responseCache.get(key),result;
   if(cached&&!force&&(Date.now()-cached.loadedAt<refreshAfter)){result=cached.data;}
   else{
    const response=await fetch(`/api/metrics?start=${start}&end=${end}&exclude_game_mouse=${exclude}&overlay_days=${overlay?'1':'0'}&day_start_minutes=${dayStartMinutes}`,{headers:{Authorization:'Bearer '+token},cache:'no-store',signal:controller.signal});
    if(!response.ok)throw Error('Timing graphs could not load ('+response.status+').');
    result=await response.json();responseCache.delete(key);const rows=Object.values(result.daily_series||{}).reduce((n,days)=>n+days.reduce((sum,day)=>sum+day.series.length,0),0)+Object.values(result.series||{}).reduce((n,rows)=>n+rows.length,0);
    responseCache.set(key,{data:result,loadedAt:Date.now(),displayEnd,rows});
    while(responseCache.size>1&&(responseCache.size>3||[...responseCache.values()].reduce((n,r)=>n+r.rows,0)>120000))responseCache.delete(responseCache.keys().next().value);
   }
   if(current!==generation)return;
   data=result;fullEnd=result===cached?.data?cached.displayEnd:displayEnd;lastKey=key;loadedAt=result===cached?.data?cached.loadedAt:Date.now();
   const elapsed=Math.max(1,Math.round((loadedAt-startedAt)/1000));
   byId('timingCalculated').textContent=`Calculated at ${fmtCalcTime.format(loadedAt)} (${Math.floor(elapsed/60)}m ${elapsed%60}s)`;byId('timingCalculated').hidden=false;
   byId('timingDay').textContent=`${dateTime(data.start)}–${dateTime(fullEnd)} · ${bucketLabel(result.bucket_ms)} averages`;
   byId('timingNote').textContent=result.overlay_days?'Typical day averages selected days at each clock time. Daily averages show one measured bar per date, plus a smooth trend. Hover for values; drag a typical-day chart to zoom its clock, or daily bars to select dates.':'Measured averages throughout the selected range, with an optional smooth trend. Hover for values; drag to select times. Reset zoom returns to the preset. Sparse periods keep visible dots; empty periods have no measured values.';
   byId('timingError').textContent=result.errors.join('; ');byId('timingError').hidden=!result.errors.length;drawAll();
  }catch(error){if(error.name!=='AbortError'){byId('timingError').hidden=false;byId('timingError').textContent=error.message;}}
  finally{if(current===generation){loadingKey=null;byId('timingLoading').hidden=true;document.querySelector('.timing-section').classList.remove('is-loading');document.dispatchEvent(new CustomEvent('dyad-timing-settled'));}}
 }
 document.addEventListener('dyad-tab',event=>{if(event.detail.view==='input')refresh();});
 document.addEventListener('dyad-range',event=>refresh(event?.detail?.force===true,event?.detail?.requestedAt));document.addEventListener('dyad-input-settings',()=>refresh(true));
 let resizeTimer;window.addEventListener('resize',()=>{clearTimeout(resizeTimer);resizeTimer=setTimeout(drawAll,120);});
})();
