const assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm');
class Element {
 constructor(tag){this.tagName=tag;this.children=[];this.dataset={};this.style={};const classes=new Set();this.classList={toggle:(name,force)=>force===undefined?(classes.has(name)?(classes.delete(name),false):(classes.add(name),true)):(force?classes.add(name):classes.delete(name),Boolean(force)),remove:name=>classes.delete(name),add:name=>classes.add(name),contains:name=>classes.has(name)};this.clientHeight=600;this.scrollHeight=1440;this.scrollTop=0;this.replacements=0;}
 append(...nodes){this.children.push(...nodes);}
 replaceChildren(...nodes){this.children=[...nodes];this.replacements++;}
 setAttribute(key,value){this[key]=value;}
 addEventListener(name,callback){(this.listeners??={})[name]=callback;}
 querySelectorAll(){return this.children;}
 getBoundingClientRect(){return {top:0};}
}
const nodes=new Map(),get=id=>{if(!nodes.has(id))nodes.set(id,new Element('div'));return nodes.get(id);};
get('dayStart').value='07:00';
for(const value of ['hour','six','day','three','week','month','quarter']){const button=new Element('button');button.dataset={range:value};get('range').append(button);}
const nav=['activity','input'].map(view=>{const button=new Element('button');button.dataset={view};return button;});
const context=app=>({app,state:'active',title:'Window',accessibility:'observed'});
const start=new Date();start.setHours(7,0,0,0);if(new Date()<start)start.setDate(start.getDate()-1);const origin=start.getTime();
const data={start:origin,end:origin+600,now:origin+600,last_seen:origin+500,totals:[{app:'A',milliseconds:200},{app:'B',milliseconds:100}],latest:{},metadata:[],telemetry:[],errors:[],segments:[{start:origin,end:origin+100,context:context('A')},{start:origin+200,end:origin+300,context:context('B')},{start:origin+400,end:origin+500,context:context('A'),inferred_from_input:true},{start:origin+22*3600000,end:origin+22*3600000+100,context:context('A')}]};
const saved={},messages=[],listeners={},events=[];let fetches=0;
const frames=[],timers=new Map();let nextTimer=0;
const flushFrames=()=>{while(frames.length)frames.shift()();};
const flushTimers=()=>{for(const [id,callback] of [...timers]){timers.delete(id);callback();}};
const env={window:{DyadSettings:{dayStart:'07:00'},webkit:{messageHandlers:{settings:{postMessage:value=>messages.push(value)}}},DyadUI:{bind(node,text){node.onmouseenter=()=>typeof text==='function'?text():text;},hide(){},refresh(){}}},document:{hidden:false,getElementById:get,createElement:tag=>new Element(tag),createTextNode:text=>({text}),querySelectorAll:()=>nav,querySelector:selector=>selector==='main'?get('main'):nav.find(button=>selector.includes(button.dataset.view)),addEventListener:(name,callback)=>listeners[name]=callback,dispatchEvent:event=>{events.push(event);listeners[event.type]?.(event);}},location:{hash:'',pathname:'/'},sessionStorage:{getItem:()=> 'token'},localStorage:{getItem:key=>saved[key],setItem:(key,value)=>saved[key]=value},history:{replaceState(){}},setInterval(){},setTimeout:callback=>{timers.set(++nextTimer,callback);return nextTimer;},clearTimeout:id=>timers.delete(id),requestAnimationFrame:callback=>frames.push(callback),CustomEvent:class{constructor(type,options){this.type=type;this.detail=options?.detail;}},fetch:async()=>{fetches++;return {ok:true,json:async()=>data};}};
const contextVM=vm.createContext(env);
vm.runInContext(fs.readFileSync(__dirname+'/app.js','utf8'),contextVM);
setImmediate(async()=>{
 vm.runInContext("setView('input')",contextVM);
 const beforeHourly=fetches;await vm.runInContext('refresh()',contextVM);
 assert.equal(fetches,beforeHourly,'Visible charts suppress five-second dashboard refresh');
 for(let i=0;i<4;i++)listeners.visibilitychange();await new Promise(setImmediate);
 assert.equal(fetches,beforeHourly,'Returning to the window preserves the hourly chart cache');
 listeners['dyad-native-settings']({detail:{dayStart:'07:00',excludeGameMouse:get('excludeGameMouse').checked}});await new Promise(setImmediate);
 assert.equal(fetches,beforeHourly,'Unchanged native settings do not reload charts');
 vm.runInContext('lastLoadedAt=Date.now()-3600001',contextVM);await vm.runInContext('refresh()',contextVM);
 assert.equal(fetches,beforeHourly+1,'Visible charts refresh after one hour');
 const beforeSettings=fetches,beforeEvents=events.length;
 listeners['dyad-native-settings']({detail:{dayStart:'08:00',excludeGameMouse:get('excludeGameMouse').checked}});await new Promise(setImmediate);
 assert.equal(fetches,beforeSettings+1,'Changed day start refreshes the selected range once');
 assert.equal(events.slice(beforeEvents).filter(event=>event.type==='dyad-input-settings').length,0,'A day-start update does not also force a duplicate timing request');
 get('dayStart').value='07:00';
 vm.runInContext("setView('activity')",contextVM);

 assert.equal(get('audioDevice').textContent,'Output device unavailable');
 assert.equal(get('audioActivity').textContent,'Audio input: unknown · output: unknown');
 data.listening=[{epoch_ms:origin,data:{audio_activity:{process_status:'ok',processes:[{running_input:true,running_output:false}]}}}];
 data.metadata=[{epoch_ms:origin,data:{ambient_light:{status:'ok',lux:15},fan_speed:{status:'ok',fans:[{index:0,status:'ok',rpm:2400}]}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.match(get('audioActivity').textContent,/^Audio input: in use · output: idle · observed /);
 assert.match(get('ambientLight').textContent,/^Ambient light: 15 lux · observed /);
 assert.match(get('fanSpeed').textContent,/^Fans: fan 1 2400 rpm · observed /);
 data.listening=[{epoch_ms:origin,data:{audio_activity:{process_status:'unavailable'}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.equal(get('audioActivity').textContent,'Audio input: unknown · output: unknown · observed '+vm.runInContext(`time(${origin})`,contextVM));
 data.listening=[{epoch_ms:origin,data:{audio_activity:{process_status:'ok',level_meter_pid:42,processes:[{pid:42,running_input:true,running_output:false},{pid:43,running_input:false,running_output:false}]}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.match(get('audioActivity').textContent,/^Audio input: idle/,'Our own level measurement is excluded from external mic activity');
 data.metadata=[{epoch_ms:origin,data:{ambient_noise:{status:'ok',rms_dbfs:-36.5}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.match(get('ambientNoise').textContent,/^Ambient noise: -36.5 dBFS · 1-second average/);
 data.metadata=[{epoch_ms:origin,data:{lid_angle:{status:'ok',degrees:131},screen_brightness:{status:'ok',percent:68.8}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.match(get('lidAngle').textContent,/^Lid angle: 131°/);
 assert.match(get('screenBrightness').textContent,/^Screen brightness: 68.8%/);
 data.metadata=[{epoch_ms:origin,data:{temperatures:{groups:{cpu:{max_c:45.2},gpu:{max_c:37.1},battery:{max_c:23.4},ssd_nand:{max_c:24.7}}}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.match(get('computerTemperatures').textContent,/CPU 45.2°C max · GPU 37.1°C max · battery 23.4°C max · SSD\/NAND 24.7°C max/);
 data.listening=[];data.metadata=[];
 assert.equal(vm.runInContext('duration(125)',contextVM),'125 ms');
 assert.equal(vm.runInContext('duration(1125)',contextVM),'1.125 s');
 vm.runInContext("setRange('quarter');displayEnd=range()[2];render(snapshot)",contextVM);
 assert.equal(get('timelineScroll').hidden,true);assert.equal(get('timelineMultiDay').hidden,false);
 const quarterly=vm.runInContext('range()',contextVM);assert(quarterly[2]-quarterly[0]>=89*86400000);
 vm.runInContext("setRange('day');displayEnd=range()[2];render(snapshot)",contextVM);
 assert.equal(get('timelineScroll').hidden,false);
 data.listening=[{epoch_ms:origin+1,data:{audio:{status:'ok',name:'Event headphones',transport:'bluetooth',noise_control:{mode:'anc',status:'ok'}}}}];
 vm.runInContext('render(snapshot)',contextVM);
 assert.equal(get('audioDevice').textContent,'Output: Event headphones · bluetooth');
 data.listening=[];
 for(const [mode,label] of Object.entries({anc:'Noise cancellation',off:'Off',transparency:'Transparency',adaptive:'Adaptive',unknown:'Unknown'})){
  data.metadata=[{epoch_ms:origin,data:{audio:{status:'ok',name:'Headphones',transport:'bluetooth',noise_control:{mode,status:mode==='unknown'?'peer_unavailable':'ok'}}}}];
  vm.runInContext('render(snapshot)',contextVM);
  assert.equal(get('audioDevice').textContent,'Output: Headphones · bluetooth');
  assert.match(get('noiseControl').textContent,new RegExp('^Noise control: '+label+' · sampled '));
 }
 const timeline=get('timeline'),track=timeline.children[0];
 assert.equal(track.className,'unified-track');assert.equal(track.children.length,3);
 assert.equal(track.children[0].style.background,track.children[2].style.background);
 assert.notEqual(track.children[0].style.background,track.children[1].style.background);
 assert.equal(track.children[0].style.top,'0%');
 assert(parseFloat(track.children[1].style.top)>parseFloat(track.children[0].style.height));
 assert.equal(get('legend').children.length,2);
 assert.equal(get('appTotals').children.length,2);
 get('main').scrollTop=275;nav[1].onclick();assert.equal(get('activityView').hidden,true);assert.equal(get('inputView').hidden,false);assert.equal(nav[1]['aria-current'],'page');assert.equal(get('main').scrollTop,0);
 get('main').scrollTop=120;nav[0].onclick();assert.equal(get('activityView').hidden,false);assert.equal(get('main').scrollTop,275);
 assert.match(track.children[2].onmouseenter(),/activity confirmed by input/);
 assert(get('axis').children.length>2);
 assert.equal(new Date(vm.runInContext('range()[0]',contextVM)).getHours(),7);
 const before=parseFloat(timeline.style.height);get('zoomIn').onclick();
 assert(parseFloat(timeline.style.height)>before);
 assert.equal(get('zoomLevel').textContent,'1.25×');
 let prevented=false;
 const axisReplacements=get('axis').replacements,blockReplacements=track.replacements;
 get('timelineScroll').listeners.wheel({ctrlKey:true,deltaY:-10,clientY:100,preventDefault(){prevented=true;}});
 get('timelineScroll').listeners.wheel({ctrlKey:true,deltaY:-10,clientY:100,preventDefault(){prevented=true;}});
 assert(prevented);assert.equal(frames.length,1);assert.equal(get('axis').replacements,axisReplacements);
 flushFrames();
 assert(parseFloat(get('zoomLevel').textContent)>1.32);
 assert.equal(get('axis').replacements,axisReplacements);
 assert.equal(track.replacements,blockReplacements);
 flushTimers();assert.equal(get('axis').replacements,axisReplacements+1);
 get('timelineScroll').scrollTop=150;
 const oldHeight=parseFloat(timeline.style.height),anchor=(150+100)/oldHeight;
 get('timelineScroll').listeners.gesturestart({preventDefault(){}});
 get('timelineScroll').listeners.gesturechange({scale:1.5,clientY:100,preventDefault(){}});
 get('timelineScroll').listeners.wheel({ctrlKey:true,deltaY:-100,clientY:100,preventDefault(){}});
 flushFrames();
 assert(Math.abs((get('timelineScroll').scrollTop+100)/parseFloat(timeline.style.height)-anchor)<0.001);
 const gestureHeight=parseFloat(timeline.style.height);
 get('timelineScroll').listeners.gestureend({preventDefault(){}});
 assert(gestureHeight>oldHeight);
 assert.equal(timers.size,0);
 vm.runInContext('setZoom(32)',contextVM);assert.equal(get('zoomLevel').textContent,'32×');
 vm.runInContext('setZoom(1)',contextVM);
 get('timelineScroll').scrollTop=1200;get('timelineScroll').listeners.scroll();flushFrames();
 assert.equal(track.children.length,1);
 assert.equal(track.children[0].style.top,String(22/24*100)+'%');
 // Selecting a block highlights it and invalidates memoized tooltip when end grows.
 get('timelineScroll').scrollTop=0;get('timelineScroll').listeners.scroll();flushFrames();
 track.children[0].onclick();
 assert.equal(track.children[0].classList.contains('is-selected'),true);
 assert.equal(track.children[1].classList.contains('is-selected'),false);
 const firstTip=vm.runInContext('segmentTip(snapshot.segments[0])',contextVM);
 data.segments[0].end+=500;
 const updatedTip=vm.runInContext('segmentTip(snapshot.segments[0])',contextVM);
 assert.notEqual(updatedTip,firstTip,'Memoized tooltip refreshes when segment end advances');
 data.segments[0].end-=500;
 assert.equal(timeline.children[1].className,'section-track');
 assert(timeline.children[1].children.length>=1,'Section label column renders sections');
 assert.equal(timeline.children[2].id,'timelineNow');
 const weekButton=get('range').children.find(button=>button.dataset.range==='week');weekButton.onclick();
 assert.equal(weekButton['aria-pressed'],'true');
 assert(Math.round((vm.runInContext('range()[2]-range()[0]',contextVM))/86400000)>=7);
 get('date').onchange();assert.equal(weekButton['aria-pressed'],'true');
 get('dayStart').value='09:00';get('dayStart').onchange();
 assert.equal(saved['dyad-day-start'],'09:00');
 assert.equal(messages[0].dayStart,'09:00');
 assert.equal(new Date(vm.runInContext('range()[0]',contextVM)).getHours(),9);
 // Multi-device selector & side-by-side timeline lanes (Mac + iPhone)
 get('dayStart').value='07:00';
 vm.runInContext("setRange('day');displayEnd=range()[2];",contextVM);
 const multiData={
  start:origin,end:origin+3600000,now:origin+3600000,last_seen:origin+1200000,
  totals:[{app:'Ghostty',milliseconds:1200000,devices:['macbook']},{app:'Messages',milliseconds:300000,devices:['iPhone']}],
  latest:{},metadata:[],telemetry:[],errors:[],
  available_devices:[
   {device_uuid:'MAC-1',device_name:'macbook',kind:'macos',source:'native',default_selected:true},
   {device_uuid:'IOS-1',device_name:'iPhone',kind:'ios',source:'biome',default_selected:false,event_count:22542,last_ms:origin+1200000},
  ],
  selected_devices:['MAC-1','IOS-1'],
  cross_device:{mac_ms:1200000,remote_ms:300000,concurrent_overlap_ms:120000,remote_only_ms:180000,mac_only_ms:1080000,union_active_ms:1380000},
  segments:[
   {start:origin,end:origin+1200000,device_id:'MAC-1',device_name:'macbook',device_kind:'macos',source:'native',context:{app:'Ghostty',state:'active',title:'Terminal'}},
   {start:origin+600000,end:origin+900000,device_id:'IOS-1',device_name:'iPhone',device_kind:'ios',source:'biome',context:{app:'Messages',bundleID:'com.apple.MobileSMS',state:'active',title:'iPhone · Home Screen',launchReason:'Home Screen',shortVersion:'26.0'}},
  ],
 };
 vm.runInContext('selectedDevices=["MAC-1","IOS-1"];',contextVM);
 contextVM.render(multiData);
 assert.equal(get('devicePicker').hidden,false,'Device picker is shown when 2+ devices exist');
 assert.equal(get('timelineLanes').hidden,false,'Multi-lane header is shown for Mac + iPhone');
 assert.equal(track.classList.contains('multi-lane'),true);
 assert.equal(track.children.length,2);
 assert.equal(track.children[0].style.left,'0%');
 assert.equal(track.children[1].style.left,'50%');
 assert.match(track.children[1].className,/\bdevice-ios\b/);
 assert.match(get('coverage').textContent,/Mac .*Phone .*concurrent/);
 track.children[1].onclick();
 assert.match(get('details').children.map(n=>n.textContent).join(' '),/Synced via Apple Biome/);
 console.log('Vertical timeline, gaps, inferred input, zoom, multi-device lanes and day-start setting passed.');
});
