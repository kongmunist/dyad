'use strict';
(() => {
 const tip=document.createElement('div');tip.id='instantTooltip';tip.role='tooltip';tip.hidden=true;document.body.append(tip);
 let lastText=null,lastIcon=null,lastX=null,lastY=null,tipW=0,tipH=0;
 function hide(){tip.hidden=true;}
 function show(content,event,icon,placement,target){
  const text=typeof content==='string'?content:'';if(!text){hide();return;}
  const wasHidden=tip.hidden;
  let contentChanged=false;
  if(text!==lastText||icon!==lastIcon){
   tip.replaceChildren();
   if(icon){const img=document.createElement('img');img.src=icon;img.alt='';tip.append(img);}
   const body=document.createElement('span');body.textContent=text;tip.append(body);
   lastText=text;lastIcon=icon;contentChanged=true;
  }
  tip.hidden=false;
  if(wasHidden||contentChanged||!tipW||!tipH){tipW=tip.offsetWidth;tipH=tip.offsetHeight;}
  const x=Number.isFinite(event?.clientX)?event.clientX:20,y=Number.isFinite(event?.clientY)?event.clientY:20;
  lastX=x;lastY=y;
  const timeline=placement==='left'?target?.closest?.('.timeline-card'):null;
  const bounds=timeline?.getBoundingClientRect();
  if(bounds&&bounds.left>=tipW+20){
   tip.style.left=Math.max(8,bounds.left-tipW-12)+'px';
   tip.style.top=Math.max(8,Math.min(y-tipH/2,window.innerHeight-tipH-8))+'px';
  }else if(bounds){
   tip.style.left=Math.max(8,Math.min(bounds.left,window.innerWidth-tipW-8))+'px';
   tip.style.top=(bounds.top>=tipH+16?bounds.top-tipH-8:Math.min(window.innerHeight-tipH-8,bounds.bottom+8))+'px';
  }else{
   tip.style.left=Math.max(8,Math.min(x+14,window.innerWidth-tipW-8))+'px';
   tip.style.top=Math.max(8,Math.min(y+16,window.innerHeight-tipH-8))+'px';
  }
 }
 function bind(node,content,icon,placement){
  node._dyadTip={content,icon,placement};
  const hover=e=>show(typeof content==='function'?content(e):content,e,typeof icon==='function'?icon():icon,placement,node);
  node.onmouseenter=hover;node.onmousemove=hover;node.onmouseleave=hide;
  node.onfocus=()=>{const rect=node.getBoundingClientRect();hover({clientX:rect.left,clientY:rect.bottom});};node.onblur=hide;
 }
 function refresh(){
  if(tip.hidden||lastX===null||!document.elementFromPoint)return;
  let node=document.elementFromPoint(lastX,lastY);while(node&&!node._dyadTip)node=node.parentElement;
  if(!node){hide();return;}const {content,icon}=node._dyadTip;
  show(typeof content==='function'?content({clientX:lastX,clientY:lastY}):content,{clientX:lastX,clientY:lastY},typeof icon==='function'?icon():icon,node._dyadTip.placement,node);
 }
 document.addEventListener('scroll',hide,true);document.addEventListener('keydown',e=>{if(e.key==='Escape')hide();});window.addEventListener('blur',hide);
 window.DyadUI={show,hide,bind,refresh};
})();

// All temporal canvases share one range-selection and midnight-marker convention.
(() => {
 const states=new WeakMap();
 function fraction(canvas,event,rect){const r=rect||canvas.getBoundingClientRect(),p=canvas._dyadPlot;return Math.max(0,Math.min(1,(event.clientX-r.left-p.left)/p.width));}
 function findRow(rows,f){
  let low=0,high=rows.length-1;
  while(low<=high){
   const mid=(low+high)>>1,row=rows[mid];
   if(f<row.from)high=mid-1;
   else if(f>=row.to)low=mid+1;
   else return row;
  }
  return null;
 }
 function attach(canvas,redraw,tip,onBrush){
  const state={hover:null,drag:null,suppressClick:false,rafId:null};states.set(canvas,state);
  const scheduleRedraw=()=>{
   if(typeof requestAnimationFrame!=='function'){redraw();return;}
   if(state.rafId!==null)return;
   state.rafId=requestAnimationFrame(()=>{state.rafId=null;redraw();});
  };
  const flushRedraw=()=>{
   if(state.rafId!==null&&typeof cancelAnimationFrame==='function'){cancelAnimationFrame(state.rafId);state.rafId=null;}
   redraw();
  };
  canvas.style.touchAction='pan-y';canvas.tabIndex=0;
  window.DyadUI.bind(canvas,event=>{
   if(!canvas._dyadPlot||state.drag)return '';
   const r=canvas.getBoundingClientRect(),p=canvas._dyadPlot,rows=canvas._dyadRows||[];
   const inside=event.clientX>=r.left+p.left&&event.clientX<=r.left+p.left+p.width&&event.clientY>=r.top+p.top&&event.clientY<=r.top+p.top+p.height;
   const f=inside?fraction(canvas,event,r):-1;
   const row=inside?findRow(rows,f):null;
   if(state.hover!==row){state.hover=row;redraw();}
   return row?tip(row):'';
  });
  canvas.addEventListener('mouseleave',()=>{if(state.hover!==null){state.hover=null;redraw();}});
  canvas.addEventListener('pointerdown',event=>{
   if(event.button!==0||!canvas._dyadPlot)return;
   const r=canvas.getBoundingClientRect(),p=canvas._dyadPlot;
   if(event.clientX<r.left+p.left||event.clientX>r.left+p.left+p.width||event.clientY<r.top+p.top||event.clientY>r.top+p.top+p.height)return;
   const startFrac=fraction(canvas,event,r);
   state.drag={first:startFrac,last:startFrac,x:event.clientX};
   canvas.setPointerCapture?.(event.pointerId);window.DyadUI.hide();
  });
  canvas.addEventListener('pointermove',event=>{if(state.drag){state.drag.last=fraction(canvas,event);scheduleRedraw();}});
  canvas.addEventListener('pointerup',event=>{
   if(!state.drag)return;const drag=state.drag;state.drag=null;
   const p=canvas._dyadPlot,endFrac=fraction(canvas,event),a=Math.min(drag.first,endFrac),b=Math.max(drag.first,endFrac);
   state.suppressClick=Math.abs(event.clientX-drag.x)>=6;
   if(state.suppressClick&&(b-a)*p.width>=6){
    const start=Math.round(p.start+a*(p.end-p.start)),end=Math.round(p.start+b*(p.end-p.start));
    if(end-start>=1000){if(onBrush)onBrush({start,end});else document.dispatchEvent(new CustomEvent('dyad-brush',{detail:{start,end}}));}
   }
   flushRedraw();
  });
  const cancel=()=>{if(state.drag!==null){state.drag=null;flushRedraw();}};
  canvas.addEventListener('pointercancel',cancel);
  canvas.addEventListener('keydown',event=>{if(event.key==='Escape'){cancel();document.dispatchEvent(new CustomEvent('dyad-reset-range'));}});
  canvas.addEventListener('click',event=>{if(state.suppressClick){event.stopImmediatePropagation();state.suppressClick=false;}},true);
 }
 function paint(canvas,ctx){
  const s=states.get(canvas),p=canvas._dyadPlot;if(!s||!p)return;
  if(s.hover){ctx.fillStyle='rgba(56,189,248,0.16)';ctx.fillRect(p.left+s.hover.from*p.width,p.top,Math.max(1,(s.hover.to-s.hover.from)*p.width),p.height);}
  if(s.drag){
   const a=Math.min(s.drag.first,s.drag.last),b=Math.max(s.drag.first,s.drag.last);
   ctx.fillStyle='rgba(52,211,153,0.22)';ctx.fillRect(p.left+a*p.width,p.top,(b-a)*p.width,p.height);
   ctx.strokeStyle='#34d399';ctx.strokeRect(p.left+a*p.width,p.top,(b-a)*p.width,p.height);
  }
 }
 function midnights(ctx,start,end,left,top,width,height){
  const date=new Date(start);date.setHours(0,0,0,0);if(date.getTime()<start)date.setDate(date.getDate()+1);
  ctx.save();ctx.strokeStyle='rgba(251,191,36,0.82)';ctx.lineWidth=1;ctx.setLineDash([3,3]);
  for(;date.getTime()<end;date.setDate(date.getDate()+1)){
   const x=left+(date.getTime()-start)/(end-start)*width;
   ctx.beginPath();ctx.moveTo(x,top);ctx.lineTo(x,top+height);ctx.stroke();
  }
  ctx.restore();
 }
 window.DyadCharts={attach,paint,midnights};
})();
