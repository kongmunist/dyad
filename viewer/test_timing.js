const assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm');
const listeners={},nodes=new Map(),requests=[],labels=[],midnights=[];
let now=Date.now();class TestDate extends Date {static now(){return now;}}
const day=86400000,start=new Date(2026,8,22,7).getTime();let selected='three',span=3*day;
class Element{
 constructor(){this.children=[];this.hidden=false;this.textContent='';this.width=600;this.height=190;this.style={};this.listeners={};const classes=new Set();this.classList={add:x=>classes.add(x),remove:x=>classes.delete(x)};}
 set id(value){this._id=value;nodes.set(value,this);}get id(){return this._id;}
 append(...items){this.children.push(...items);}replaceChildren(...items){this.children=items;}
 getBoundingClientRect(){return {width:600,left:0,top:0};}setAttribute(n,v){this[n]=v;}
 addEventListener(n,fn){this.listeners[n]=fn;}
 getContext(){return new Proxy({},{get:(_,key)=>(...args)=>{if(key==='fillText')labels.push(args[0]);if(['fillRect','moveTo','lineTo','arc'].includes(key))assert(args.every(Number.isFinite),key+' needs finite coordinates');},set:()=>true});}
}
const get=id=>{if(!nodes.has(id)){const node=new Element();node.id=id;}return nodes.get(id);};get('dayStart').value='07:00';
const charts=[],sandbox={console,Date:TestDate,localStorage:{getItem(){return null;},setItem(){}},document:{getElementById:get,createElement:()=>new Element(),querySelector:selector=>selector.startsWith('#range')?{dataset:{range:selected}}:get('timing-section'),addEventListener:(n,fn)=>listeners[n]=fn,dispatchEvent:event=>listeners[event.type]?.(event)},CustomEvent:class{constructor(type){this.type=type;}},window:{devicePixelRatio:1,addEventListener(){},DyadCharts:{attach(canvas,draw,tip,onBrush){charts.push({canvas,draw,tip,onBrush});},midnights(...args){midnights.push(args);},paint(){}}},sessionStorage:{getItem:()=> 'token'},range:()=>[start,start+span,start+span],setInterval(){},setTimeout,clearTimeout,AbortController,fetch:async url=>{requests.push(url);const overlay=url.includes('overlay_days=1'),bucket=overlay?900000:300000;return {ok:true,json:async()=>({start,end:start+span,bucket_ms:bucket,day_start_minutes:420,overlay_days:overlay,errors:[],series:Object.fromEntries(['double_click_interval','mouse_speed','key_interval'].map(name=>[name,[{start,count:2,mean:100,sd:10}]])),daily_series:overlay?Object.fromEntries(['double_click_interval','mouse_speed','key_interval'].map(name=>[name,[{day:'2026-09-22',series:[{start:0,count:2,weight:2,mean:100,sd:10,duration_ms:150,distance:10},{start:900000,count:1,weight:1,mean:400}]},{day:'2026-09-23',series:[{start:0,count:1,weight:1,mean:300}]}]])):{} })};}};
vm.runInNewContext(fs.readFileSync(__dirname+'/timing.js','utf8'),sandbox);
const flush=()=>new Promise(resolve=>setImmediate(resolve));
(async()=>{
 assert.equal(charts.length,22,'All 11 metrics have interactive time and daily charts');
 listeners['dyad-tab']({detail:{view:'input'}});assert.equal(get('timingLoading').hidden,false);
 const initialRequestedAt=now;
 listeners['dyad-range']();listeners['dyad-range']({detail:{force:true,requestedAt:initialRequestedAt}});
 assert.equal(requests.length,1,'A range response reuses the same calculation already started by tab opening');await flush();
 listeners['dyad-range']({detail:{force:true,requestedAt:initialRequestedAt}});await flush();
 assert.equal(requests.length,1,'A late range response also reuses a calculation completed after that range request began');
 assert.equal(get('timingLoading').hidden,true);assert.equal(get('timingError').hidden,true);
 assert.equal(get('dailyTimingSection').hidden,false);
 const daily=get('mouse_speedDailyChart')._dyadRows;
 assert.equal(daily.length,3,'Empty days stay on the axis');assert.equal(daily[0].row.mean,200,'Daily mean weights sample counts');assert.equal(daily[2].row.count,0);
 const speed=charts.find(c=>c.canvas.id==='mouseSpeedChart');
 assert.match(get('mouseSpeedChartCount').textContent,/samples/);
 const yDomain=JSON.stringify(get('mouseSpeedChart')._dyadYDomain);get('timingUncertainty').value='sd';get('timingUncertainty').onchange();assert.equal(JSON.stringify(get('mouseSpeedChart')._dyadYDomain),yDomain,'Spread bars do not drive the axis');
 get('timingUncertainty').value='se';get('timingUncertainty').onchange();
 assert.match(speed.tip(get('mouseSpeedChart')._dyadRows[0]),/averaged across 2 days/);
 assert.match(speed.tip(get('mouseSpeedChart')._dyadRows[0]),/A1 · Pointer speed/);
 assert.match(get('key_holdChart').getAttribute?.('aria-label')||get('key_holdChart')['aria-label'],/B2/);
 assert.match(get('click_intervalChart')['aria-label'],/C2/);
 assert.match(get('scroll_speedChart')['aria-label'],/D1/);
 assert.equal(get('mouseSpeedChart')._dyadRows[0].row.mean,200,'Typical day weights sampled days equally, not their event counts');
 assert(Math.abs(get('mouseSpeedChart')._dyadRows[0].row.sd-Math.sqrt(20000))<1e-6);
 assert.match(get('movementStats').textContent,/Qualified moving time: 0.15 s/);
 assert.equal(get('mouseSpeedChart')._dyadPlot.start,0,'Typical-day chart uses clock offsets');
 assert.equal(get('mouseSpeedChart')._dyadPlot.end,day);
 assert.match(get('timingViewHeading').textContent,/Typical day/);
 assert.equal(midnights.length,0,'Typical-day and daily bar charts never draw vertical day markers');
 speed.onBrush({start:3600000,end:3*3600000});assert.equal(get('resetClockRange').hidden,false);assert.equal(get('mouseSpeedChart')._dyadPlot.start,3600000);
 get('resetClockRange').onclick();assert.equal(get('mouseSpeedChart')._dyadPlot.start,0);
 const beforePassive=requests.length;now+=45*60000;listeners['dyad-range']();await flush();assert.equal(requests.length,beforePassive,'New writes do not refresh charts inside one hour');
 listeners['dyad-range']({detail:{force:true}});await flush();assert.equal(requests.length,beforePassive+1,'Clicking the same timescale forces a fetch');
 now+=3600001;listeners['dyad-range']();await flush();assert.equal(requests.length,beforePassive+2,'One-hour expiry refreshes calculated data');
 assert.match(speed.tip(get('mouseSpeedChart')._dyadRows[0]),/samples\/day/);
 selected='week';span=7*day;listeners['dyad-range']();await flush();assert.equal(get('mouse_speedDailyChart')._dyadRows.length,7);assert.equal(get('dailyTimingSection').hidden,false);
 selected='month';span=30*day;listeners['dyad-range']();await flush();assert.equal(get('mouse_speedDailyChart')._dyadRows.length,30);assert.equal(midnights.length,0,'Month view has no day-divider lines');
 assert.match(get('timingNote').textContent,/Drag|drag/);assert.match(get('timingCalculated').textContent,/Calculated at/);
 selected='quarter';span=90*day;listeners['dyad-range']();await flush();
 assert(requests.at(-1).includes(`end=${start+90*day}`));assert.equal(get('mouse_speedDailyChart')._dyadRows.length,90);
 const cachedRequests=requests.length;selected='month';span=30*day;listeners['dyad-range']();await flush();assert.equal(requests.length,cachedRequests,'Switching back to a cached range avoids a fetch');
 selected='day';span=day;listeners['dyad-range']();await flush();assert(requests.at(-1).includes('overlay_days=0'));assert.equal(get('dailyTimingSection').hidden,true);
 get('excludeGameMouse').checked=false;listeners['dyad-input-settings']();await flush();assert(requests.at(-1).includes('exclude_game_mouse=0'));
 selected='hour';span=3600000;sandbox.range=()=>[now-span,now,now];listeners['dyad-range']();await flush();
 const rollingRequests=requests.length;now+=60000;listeners['dyad-tab']({detail:{view:'input'}});await flush();
 assert.equal(requests.length,rollingRequests,'Rolling range remains cached when returning to the tab');
 sandbox.customRange={start:now-900000,end:now};sandbox.range=()=>[sandbox.customRange.start,sandbox.customRange.end,sandbox.customRange.end];
 listeners['dyad-range']();await flush();assert.equal(requests.length,rollingRequests+1,'A brush in a rolling preset has its own cache identity');
 console.log('Timing: numbered metrics, typical-day clock zoom, week/month daily bars, no long-range/daily vertical markers and 3-month range passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
