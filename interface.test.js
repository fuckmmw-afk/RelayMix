const {JSDOM}=require('jsdom')
const assert=require('node:assert/strict')
const test=require('node:test')
test('two logins, preview, confirm and reset',async()=>{
 const dom=await JSDOM.fromFile('index.html',{resources:'usable',runScripts:'dangerously'})
 const w=dom.window
 await new Promise(resolve=>w.addEventListener('load',resolve))
 const el=id=>w.document.getElementById(id)
 let login=0,write=0
 w.webkit={messageHandlers:{relay:{postMessage(q){
   let r={status:200,data:{items:[]}}
   if(q.op==='login')r={code:++login,verifier:'xyz'}
   else if(q.op==='store')r='{}'
   else if(q.op==='awake')r=1
   else if(q.url.endsWith('token'))r.data={access_token:'T'+login}
   else if(q.url.endsWith('/me'))r.data={id:q.access}
   else if(q.url.includes('/me/tracks'))r.data.items=[{track:{uri:'spotify:track:xyz'}}]
   else if(q.url.includes('following'))r.data={artists:{items:[]}}
   else if(q.url.includes('contains'))r.data=[false]
   else if(q.method==='PUT')write++
   w.receive(q.seq,r)
 }}}}
 el('client').value='a'.repeat(32)
 el('client').oninput()
 await el('a').onclick()
 await el('b').onclick()
 assert.equal(el('action').disabled,false)
 await el('action').onclick()
 assert.equal(el('track').textContent,'1')
 assert.equal(write,0)
 await el('action').onclick()
 assert.equal(write,1)
 assert.match(el('status').textContent,/Готово/)
 el('reset').click()
 assert(el('action').disabled)
 w.close()
})
