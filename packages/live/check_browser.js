// Tests live.js in Chromium, with a made-up server: that any page becomes any
// other, and what happens to what people type and tick. Not part of CI:
//
//     npm install playwright && npx playwright install chromium
//     node packages/live/check_browser.js
const { chromium } = require('playwright'); const fs=require('fs'); const assert=require('assert');
(async()=>{
 const b=await chromium.launch(); const p=await b.newPage(); const errs=[]; p.on('pageerror',e=>errs.push(e.stack));
 await p.route('http://x.test/',r=>r.fulfill({contentType:'text/html',body:'<!doctype html><body><div live-page="v"></div></body>'}));
 await p.goto('http://x.test/');
 await p.evaluate(()=>{window.out=[];window.WebSocket=class{constructor(){window.sock=this}send(t){out.push(t)}close(){}}
  window.len=0;window.feed=(h,html)=>{const e=new TextEncoder();const l=e.encode(html).length;if(h.set){delete h.set;h.ops=[[0,len,l]]};if(h.ops||h.whole)len=l;sock.onmessage({data:e.encode(JSON.stringify(h)+"\n"+html).buffer})}});
 await p.addScriptTag({content:fs.readFileSync(__dirname+'/live.js','utf8')});
 const r=await p.evaluate(()=>{
  let seed=7; const R=n=>{seed=seed+0x6D2B79F5|0;let t=Math.imul(seed^seed>>>15,1|seed);t=t+Math.imul(t^t>>>7,61|t)^t;return((t^t>>>14)>>>0)%n};
  const root=document.querySelector('[live-page]');
  const gen=(d,ids)=>{let s='';const n=R(5);for(let i=0;i<n;i++){const k=R(9);
    if(k<2)s+='t'+R(3)+(R(2)?' ':'');else if(k===2)s+=`<input name=a${R(3)} value="${R(3)}"${R(2)?' title=q':''}>`;
    else if(k===3)s+=`<svg><circle r="${R(4)}"></circle></svg>`;else if(k===4)s+='<!--c'+R(2)+'-->';
    else{let t=['div','p','span'][R(3)];let id='';if(R(2)){const j=R(5);if(!ids.has(j)){ids.add(j);t=['div','span'][j%2];id=(R(4)?` id="i${j}"`:` live-key="k${j}"`)}}
     s+=`<${t}${id}${R(2)?` class="c${R(3)}"`:''}>${d>0&&t!=='p'?gen(d-1,ids):'x'+R(3)}</${t}>`}}return s};
  let kept=0,bad=null;
  for(let i=0;i<20000&&!bad;i++){const h=gen(3,new Set());const before=new Map([...root.children].filter(e=>e.id).map(e=>[e.id+e.nodeName,e]));
   feed({n:0,whole:true},h);const t=document.createElement('template');t.innerHTML=h;
   const w=document.createElement('div');w.append(t.content);
   if(!root.isEqualNode((()=>{w.setAttribute('live-page','v');return w})()))bad=[h,root.innerHTML];
   for(const e of root.children)if(e.id&&before.has(e.id+e.nodeName)){if(before.get(e.id+e.nodeName)!==e)bad=['identity',h];kept++}}
  return {bad,kept}});
 console.log('fuzz',r,errs.slice(0,2)); assert(!r.bad);
 // controls
 const html=(o={})=>`<form id=f live-change='"C"' live-submit='"S"'><input id=t name=t value="${o.t??''}"><textarea id=a name=a>${o.a??''}</textarea><select id=s name=s><option${o.s==1?' selected':''}>1</option><option${o.s==2?' selected':''}>2</option></select><input type=checkbox id=c name=c${o.c?' checked':''}><button name=go value=1>go</button></form>
 <input type=checkbox id=own live-click='"Own"'${o.own?' checked':''}><details id=d><summary>x</summary>${o.x??''}</details><div id=k live-keep><i>${o.k??0}</i></div><input id=key live-key-down='"K"' live-keys="Enter,Escape"><input id=w name=w live-change='"W"' live-wait=200><p id=m>${o.m??''}</p>${o.nofo?'':'<b id=fo tabindex=0>f</b>'}`;
 const feed=(h,s)=>p.evaluate(([h,s])=>feed(h,s),[h,s]); const sent=async()=>{const o=await p.evaluate(()=>out.splice(0));return o.filter(x=>x).map(x=>JSON.parse(x))};
 await feed({n:0,whole:true},html()); await sent();
 await p.fill('#t','abc'); let m=await sent(); assert.equal(m[0].f,'t=abc&a=&s=1');
 await p.evaluate(()=>{t=document.querySelector('#t');t.focus()}); await p.keyboard.type('d'); m=await sent(); const n=m[0].n;
 await feed({n:n-1,set:1},html({t:'abc'})); assert.equal(await p.inputValue('#t'),'abcd','an old answer does not undo typing');
 await sent();  await feed({n:n+1,set:1},html({t:'ABCD'})); assert.equal(await p.inputValue('#t'),'ABCD','the last word is the server\'s');
 await sent();
 await p.fill('#a','mine'); await sent(); await feed({n:99,whole:true},html({t:'ABCD',a:'text',s:2,c:1})); 
 // dirty forms keep what people have on a new connection, which every `whole` is
 assert.equal(await p.inputValue('#a'),'mine');
 m=await sent(); assert.equal(m.length,1);
 await p.evaluate(()=>feed({n:999,do:[["clear","f"]]},'')); await sent();
 assert.deepEqual(await p.evaluate(()=>[a.value,s.value,c.checked,t.value]).catch(e=>e.message),await p.evaluate(()=>['text','2',true,'ABCD']));
 await p.click('#own'); m=await sent(); assert.equal(m[0].m,'"Own"'); assert(await p.isChecked('#own'));
 await feed({n:1e6},''); assert(!await p.isChecked('#own'),'refused');
 await p.click('summary'); await p.evaluate(()=>{document.querySelector('#k').innerHTML='mine';document.querySelector('#m').classList.add('js')});
 await feed({n:1e6,set:1},html({x:'more',k:5,m:'z',t:'ABCD',a:'text',s:2,c:1}));
 assert.deepEqual(await p.evaluate(()=>[d.open,d.textContent,k.innerHTML,m.className,m.textContent]),[true,'xmore','mine','js','z']);
 await sent(); await p.focus('#key'); await p.keyboard.press('a'); await p.keyboard.press('Enter'); m=await sent(); assert.deepEqual(m.map(x=>[x.m,x.k]),[['"K"','Enter']]);
 await p.focus('#w'); await p.keyboard.type('hello',{delay:20}); assert.equal((await sent()).length,0); await p.waitForTimeout(300); m=await sent(); assert.equal(m.length,1); assert.equal(m[0].f,'w=hello');
 await p.click('button'); await p.click('button'); m=await sent(); assert.equal(m.length,1,'one submit while it is under way'); assert(m[0].f.endsWith('&go=1'));
 console.log('controls ok',errs); await b.close();
})().catch(e=>{console.error(e);process.exit(1)});
