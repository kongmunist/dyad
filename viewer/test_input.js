// Dependency-free functional checks of the renderer and its range/filter controls.
const assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm');
const nodes=new Map(), listeners={}, requests=[], rectangles=[], fills=[];
class Element {
 constructor(tag='div'){this.tagName=tag;this.children=[];this.style={};this.value='';this.textContent='';this.hidden=false;const classes=new Set();this.classList={add:value=>classes.add(value),remove:value=>classes.delete(value),contains:value=>classes.has(value)};}
 get options(){return this.children;}
 append(...items){this.children.push(...items);}replaceChildren(...items){this.children=[...items];}add(item){this.append(item);}
 setAttribute(k,v){this[k]=v;}getBoundingClientRect(){return {width:700,left:0,top:0};}
 getContext(){return new Proxy({},{get:(_,key)=> (...args)=> {if(['fillRect','strokeRect','moveTo','lineTo'].includes(key))assert(args.every(Number.isFinite),key+' coordinates must be finite');if(key==='strokeRect')rectangles.push(args);if(key==='fillRect')fills.push(args);},set:()=>true});}
}
const get=id=>{if(!nodes.has(id))nodes.set(id,new Element());return nodes.get(id);};
get('mapMode').value='clicks';get('inputKind').value='all';
get('inputView').hidden=false;
const full={start:1000000,end:1600000,bucket_ms:300000,totals:{keys:2,repeats:1,modifiers:0,clicks:1,moves:2,drags:1,observations:7},bins:[{start:1000000,keys:2,clicks:1,moves:2},{start:1300000,keys:0,clicks:0,moves:0}],keys:[{code:0,count:2},{code:18,count:1},{code:82,count:1},{code:47,count:1},{code:36,count:1},{code:51,count:1},{code:122,count:1},{code:49,count:1}],buttons:[{button:0,count:1}],cells:[{x:-64,y:0,clicks:1,moves:2}],cell_size:64,paths:[[-20,5,-30,6,1000100,true]],recent:[{timestamp:1000100,kind:2,code:0,flags:1<<20,repeat:true},{timestamp:1000050,kind:11,button:0,flags:0}],last:1000100,errors:[]};
const sandbox={console,range:()=>[full.start,full.end],document:{hidden:false,getElementById:get,createElement:tag=>new Element(tag),addEventListener:(name,fn)=>listeners[name]=fn},window:{devicePixelRatio:2,addEventListener(){},DyadCharts:{attach(){},midnights(){},paint(){}},DyadUI:{bind(node,content){node.onmousemove=e=>typeof content==='function'?content(e):content;},refresh(){}}},sessionStorage:{getItem:()=> 'test-token',setItem(){}},Option:function(text,value){this.text=text;this.value=value;},AbortController,setTimeout,clearTimeout,fetch:async(url,options)=>{assert.equal(options.headers.Authorization,'Bearer test-token');requests.push(url);return {ok:true,json:async()=>structuredClone(full)};}};
vm.runInNewContext(fs.readFileSync(__dirname+'/input.js','utf8'),sandbox);
async function flush(){await new Promise(resolve=>setImmediate(resolve));}
(async()=>{
 listeners['dyad-tab']({detail:{view:'input'}});assert.equal(get('inputUpdated').classList.contains('is-loading'),true);listeners['dyad-range']({detail:{start:full.start,end:full.end}});assert.equal(requests.length,1);await flush();assert.equal(get('keyTotal').textContent,'2');assert.equal(get('inputUpdated').classList.contains('is-loading'),false);
 listeners['dyad-range']({detail:{start:full.start,end:full.end}});await flush();
 assert.equal(get('keyTotal').textContent,'2');assert.equal(get('clickTotal').textContent,'1');assert.equal(get('inputEvents').children.length,2);
 get('inputKind').value='keys';get('inputKind').onchange();assert.equal(get('inputEvents').children.length,1);
 assert.equal(get('inputEvents').children[0].children[1].textContent,'A');
 const firstPeriodOption=get('inputBin').children[1];
 assert.equal(get('hideControlKeys').checked,true);
 assert.deepEqual(get('keyFrequency').children.map(r=>r.children[0].textContent),['A','1','Num 0','Period']);
 get('hideControlKeys').checked=false;get('hideControlKeys').onchange();assert.equal(get('keyFrequency').children.length,8);
 get('hideControlKeys').checked=true;get('hideControlKeys').onchange();assert.equal(get('keyFrequency').children.length,4);
 assert.equal(get('inputEvents').children[0].children[1].textContent,'A');
 full.display_layout={displays:[{id:1,name:'Main display',main:true,x:0,y:0,width:1512,height:982}]};
 listeners['dyad-range']({detail:{start:full.start,end:full.end}});await flush();
 assert.equal(get('inputBin').children[1],firstPeriodOption);
 full.cells=[{x:0,y:0,clicks:1,moves:1},{x:64,y:0,clicks:1,moves:1}];
 get('excludeGameMouse').checked=false;listeners['dyad-input-settings']();await flush();
 fills.length=0;get('mapMode').value='clicks';get('mapMode').onchange();
 const tiles=fills.filter(r=>r[2]>0&&r[2]<30&&r[3]>0&&r[3]<30);assert.equal(tiles.length,2);assert.equal(tiles[0][0]+tiles[0][2],tiles[1][0]);assert.equal(tiles[0][1],tiles[1][1]);
 assert.match(get('mouseMap').onmousemove({clientX:350,clientY:160}),/64 × 64 display cell/);
 const frame=rectangles.at(-1);assert(Math.abs(frame[2]/frame[3]-1512/982)<1e-9);assert(frame[3]>250);
 get('mapScope').value='all';get('mapScope').onchange();assert.match(get('mapNote').textContent,/Older display layouts/);
 for(const value of ['clicks','moves','paths']){get('mapMode').value=value;get('mapMode').onchange();}
 get('excludeGameMouse').checked=true;listeners['dyad-input-settings']();await flush();
 get('inputBin').value='1000000';get('inputBin').onchange();await flush();assert(requests.some(url=>url.includes('start=1000000&end=1300000')));
 full.keys=[];full.cells=[];full.paths=[];full.recent=[];full.totals.keys=0;full.totals.clicks=0;
 get('clearInput').onclick();await flush();assert.equal(get('keyTotal').textContent,'0');assert.equal(get('inputError').hidden,true);
 assert.match(get('mapNote').textContent,/different day/);
 get('inputView').hidden=true;const beforeHidden=requests.length;listeners['dyad-range']({detail:{start:full.start,end:full.end}});await flush();assert.equal(requests.length,beforeHidden);
 get('inputView').hidden=false;get('excludeGameMouse').checked=false;listeners['dyad-input-settings']();await flush();assert(requests.at(-1).includes('exclude_game_mouse=0'));
 const beforeMonth=requests.length,monthEnd=Date.now();listeners['dyad-range']({detail:{start:monthEnd-30*86400000,end:monthEnd}});
 assert.equal(requests.length,beforeMonth);assert.match(get('inputUpdated').textContent,/Waiting for timing charts/);
 listeners['dyad-timing-settled']();await flush();assert.equal(requests.length,beforeMonth+1);
 full.recent=[{timestamp:1000100,kind:16,code:0,flags:0,event_details:{hold_ns:125000000,pairing_status:'paired'}}];
 get('inputKind').value='keys';get('hideControlKeys').checked=false;
 listeners['dyad-range']({detail:{start:1000000,end:1600001}});await flush();
 assert.equal(get('inputEvents').children.length,1);
 assert.equal(get('inputEvents').children[0].children[1].textContent,'A key up');
 assert.match(get('inputEvents').children[0].children[3].textContent,/held 125.0 ms/);
 get('inputKind').value='mouse';get('inputKind').onchange();
 assert.match(get('inputEvents').children[0].children[0].textContent,/No matching events/);
 const beforeEndChange=requests.length;listeners['dyad-range']({detail:{start:1000000,end:1400000,displayEnd:1400000}});await flush();assert(requests.length>beforeEndChange,'Changing only the zoom end invalidates cached input');
 console.log('Input renderer: totals, physical labels, filters, range selection, maps and empty state passed.');
})().catch(error=>{console.error(error);process.exitCode=1;});
