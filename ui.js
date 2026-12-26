'use strict'
const el=id=>document.getElementById(id)
const pending=new Map()
let seq=0,source,target,preview,busy=false,memo={}
window.receive=(n,r)=>{
  const task=pending.get(n)
  if(!task)return
  pending.delete(n)
  if(r.error)task.reject(Error(r.error))
  else task.resolve(r)
}
function send(body){
  return new Promise((resolve,reject)=>{
    pending.set(++seq,{resolve,reject})
    window.webkit.messageHandlers.relay.postMessage({...body,seq})
  })
}
function status(text){el('status').textContent=text}
const boxes=[]
for(const [key,name] of Object.entries(categories)){
  const label=document.createElement('label')
  const box=document.createElement('input')
  box.type='checkbox'
  box.checked=true
  box.value=key
  box.onchange=clearPlan
  boxes.push(box)
  const title=document.createElement('span')
  title.textContent=name
  const count=document.createElement('b')
  count.id=key
  label.append(title,count,box)
  el('choices').append(label)
}
function render(){
  const valid=/^[a-z0-9]{32}$/i.test(el('client').value.trim())
  el('client').disabled=busy||!!source||!!target
  el('reset').disabled=busy
  for(const [id,title,account] of [['a','from',source],['b','to',target]]){
    el(id).disabled=busy||!valid
    el(id).textContent=account?'Сменить':'Войти'
    el(title).textContent=account?account.name+' · '+account.id:id==='a'?'Источник':'Получатель'
  }
  for(const box of boxes)box.disabled=busy
  el('action').disabled=busy||!source||!target||!boxes.some(x=>x.checked)
  el('action').textContent=busy?'Подождите…':preview?'Начать перенос':'Проверить медиатеку'
}
function clearPlan(){
  preview=null
  status('')
  el('results').textContent=''
  boxes.forEach(x=>el(x.value).textContent='')
  render()
}
async function run(work){
  if(busy)return
  busy=true
  render()
  try{await work()}catch(e){status(e.message)}
  finally{busy=false;render()}
}
el('client').oninput=render
el('reset').onclick=()=>{
  source=target=null
  el('client').value=''
  el('setup').open=true
  clearPlan()
}
for(const id of ['a','b'])el(id).onclick=()=>run(async()=>{
  clearPlan()
  const next=await new Account(el('client').value.trim(),id==='b',send,status).login()
  const other=id==='a'?target:source
  if(other)checkPair(next,other)
  if(id==='a')source=next
  else target=next
  el('setup').open=false
})
el('action').onclick=()=>run(async()=>{
  checkPair(source,target)
  await send({op:'awake',on:true})
  try{
    if(!preview){
      clearPlan()
      const result=await scan(source,boxes.filter(x=>x.checked).map(x=>x.value),status)
      for(const row of result.plan)el(row.key).textContent=row.items.length
      el('results').textContent=result.errors.join('\n')
      if(result.plan.some(x=>x.items.length)){
        preview=result.plan
        status(source.name+' → '+target.name+'\n'+(result.errors.length?'Доступна только часть данных. ':'')+'Проверьте направление и количество.')
      }else status('Нет доступных объектов для переноса')
    }else{
      memo=JSON.parse(await send({op:'store'}))
      const plan=preview
      preview=null
      const warnings=el('results').textContent
      const r=await transfer(source,target,plan,memo,data=>send({op:'store',data:JSON.stringify(data)}),status)
      status((r.errors.length||warnings||r.skipped?'Завершено с замечаниями':'Готово')+
        '\nДобавлено в библиотеку · '+r.added+'\nУже сохранено · '+r.existing+
        '\nСоздано плейлистов · '+r.created+'\nДобавлено позиций в плейлисты · '+r.appended+'\nПропущено недоступных · '+r.skipped)
      el('results').textContent=[warnings,...r.errors].filter(Boolean).join('\n')
    }
  }finally{await send({op:'awake',on:false})}
})
render()
