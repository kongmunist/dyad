const assert=require('node:assert/strict'),vm=require('node:vm'),fs=require('node:fs');
class Element{constructor(){this.children=[];this.style={};this.offsetWidth=200;this.offsetHeight=80;}append(...n){this.children.push(...n);}replaceChildren(...n){this.children=[...n];}}
const body=new Element(),env={document:{body,createElement:()=>new Element(),addEventListener(){}},window:{innerWidth:800,innerHeight:600,addEventListener(){}},setTimeout(){throw Error('Hover must not wait on a timer');}};
vm.runInNewContext(fs.readFileSync(__dirname+'/ui.js','utf8'),env);
const target=new Element();env.window.DyadUI.bind(target,'App\nWindow');target.onmouseenter({clientX:790,clientY:590});
const tip=body.children[0];assert.equal(tip.hidden,false);assert.equal(tip.children[0].textContent,'App\nWindow');assert.equal(tip.style.left,'592px');assert.equal(tip.style.top,'512px');
target.onmouseleave();assert.equal(tip.hidden,true);target.onmousemove({clientX:20,clientY:20});assert.equal(tip.hidden,false);
const timeline={getBoundingClientRect:()=>({left:650,top:100,bottom:500})};
const block=new Element();block.closest=selector=>selector==='.timeline-card'?timeline:null;
env.window.DyadUI.bind(block,'Timeline activity',null,'left');block.onmouseenter({clientX:720,clientY:300});
assert.equal(tip.style.left,'438px');assert.equal(tip.style.top,'260px');
console.log('Hover popups: immediate show, no timers, viewport clamping and hide/reentry passed.');

// Exercise actual shared chart gestures, including reverse brushes and tiny clicks.
const chart=new Element(),events=[],doc=env.document;
chart.listeners={};chart.addEventListener=(name,callback)=>chart.listeners[name]=callback;
chart.getBoundingClientRect=()=>({left:10,top:20,width:600});
chart._dyadPlot={left:50,top:10,width:500,height:150,start:1000,end:11000};
const row={from:0.2,to:0.4,row:{count:5}};chart._dyadRows=[row];
env.CustomEvent=class{constructor(type,options){this.type=type;this.detail=options?.detail;}};
doc.dispatchEvent=event=>events.push(event);let paints=0;
env.window.DyadCharts.attach(chart,()=>paints++,item=>'Count '+item.row.count);
chart.onmousemove({clientX:200,clientY:50});assert.equal(tip.children[0].textContent,'Count 5');assert(paints>0);
const highlights=[];env.window.DyadCharts.paint(chart,{fillRect:(...args)=>highlights.push(args)});
assert.deepEqual(highlights[0],[150,10,100,150],'Hover must highlight its bar/time bin');
chart.listeners.pointerdown({button:0,clientX:460,clientY:60});
chart.listeners.pointermove({clientX:160});chart.listeners.pointerup({clientX:160});
assert.equal(events[0].type,'dyad-brush');assert.equal(events[0].detail.start,3000);assert.equal(events[0].detail.end,9000);
let stopped=false;chart.listeners.click({stopImmediatePropagation(){stopped=true;}});assert(stopped,'Brush must suppress the following click');
chart.listeners.pointerdown({button:0,clientX:160,clientY:60});chart.listeners.pointerup({clientX:162});assert.equal(events.length,1,'Tiny clicks do not zoom');
chart.listeners.keydown({key:'Escape'});assert.equal(events[1].type,'dyad-reset-range');
console.log('Shared chart hover, reverse drag selection, click suppression, tiny-click guard and reset passed.');
