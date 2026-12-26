'use strict'
const apiRoot='https://api.spotify.com/v1/'
const categories={
  track:'Любимые треки',artist:'Подписки на артистов',album:'Альбомы',
  playlist:'Свои плейлисты',follow:'Чужие плейлисты',
  show:'Подкасты',episode:'Эпизоды',audiobook:'Аудиокниги'
}
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms))
class Account {
  constructor(client,write,send,status){
    Object.assign(this,{client,write,send,status})
  }
  async token(fields){
    const body=new URLSearchParams({client_id:this.client,...fields}).toString()
    const r=await this.send({url:'https://accounts.spotify.com/api/token',method:'POST',body})
    if(!r.data.access_token) throw Error('Войдите заново. Проверьте Client ID и Redirect URI.')
    this.access=r.data.access_token
    this.refresh=r.data.refresh_token||this.refresh
  }
  async login(){
    const scope=this.write ?
      'user-library-modify user-follow-modify playlist-modify-private playlist-modify-public user-library-read user-follow-read playlist-read-private' :
      'user-library-read user-follow-read playlist-read-private playlist-read-collaborative'
    const auth=await this.send({op:'login',client:this.client,scope})
    await this.token({grant_type:'authorization_code',code:auth.code,code_verifier:auth.verifier,redirect_uri:'relaymix-ios://callback'})
    const me=await this.request('me')
    if(!me.id)throw Error('Spotify не вернул идентификатор профиля')
    this.id=me.id
    this.key=me.account_id||me.id
    this.name=me.display_name||me.id
    return this
  }
  async request(path,method='GET',data){
    if(method!=='GET'&&!this.write)throw Error('Источник доступен только для чтения')
    const url=path.startsWith(apiRoot)?path:apiRoot+path
    let refreshed=false
    for(let i=0;;i++){
      const r=await this.send({url,method,access:this.access,...(data?{body:JSON.stringify(data)}:{})})
      if(r.status>=200&&r.status<300)return r.data
      if(r.status===401&&!refreshed&&this.refresh){
        refreshed=true
        await this.token({grant_type:'refresh_token',refresh_token:this.refresh})
        continue
      }
      const reason=r.data.error?.reason||r.data.reason
      const delay=Math.max(1,Math.ceil(Number(r.retry)||5))
      if(r.status===429&&!reason&&delay<=90&&i<4){
        this.status('Лимит Spotify. Пауза '+delay+' с')
        await sleep(delay*1000)
        continue
      }
      const hint={401:'Войдите заново',403:'Проверьте доступ и User Management',429:'Лимит Spotify. Повторите позже'}
      throw Object.assign(Error('Spotify '+r.status+' · '+(reason||hint[r.status]||r.data.error?.message||'Запрос отклонён')),{status:r.status})
    }
  }
  async pages(path,artists=false){
    const result=[],seen=new Set()
    while(path){
      if(seen.has(path))throw Error('Spotify повторил страницу')
      seen.add(path)
      const data=await this.request(path)
      const page=artists?data.artists:data
      if(!Array.isArray(page?.items))throw Error('Некорректный ответ Spotify')
      result.push(...page.items)
      path=page.next
      if(path&&!path.startsWith(apiRoot))throw Error('Неверная ссылка Spotify')
      if(path)this.status('Прочитано объектов · '+result.length)
    }
    return result
  }
}
function checkPair(a,b){
  if(!a?.key||!b?.key||a.key===b.key||a.id===b.id)throw Error('Выберите два разных аккаунта')
}
function usable(item,type){
  return !item?.is_local && item?.uri?.startsWith('spotify:'+type+':') && /^[a-zA-Z0-9]+$/.test(item.uri.split(':').slice(2).join(':'))
}
async function scan(a,keys,status){
  const plan=[],errors=[]
  let lists
  for(const key of keys){
    status('Чтение · '+categories[key])
    try{
      if(key==='playlist'||key==='follow'){
        lists=lists||await a.pages('me/playlists?limit=50')
        const rows=lists.filter(p=>p?.owner?.id&&((p.owner.id===a.id)===(key==='playlist')))
        const valid=rows.filter(p=>p.id&&usable(p,'playlist'))
        plan.push({key,items:key==='playlist'?valid:valid.map(p=>p.uri),skip:rows.length-valid.length})
        if(lists.some(p=>!p?.owner?.id)&&!errors.includes('Есть плейлисты без владельца'))errors.push('Есть плейлисты без владельца')
      }else{
        const rows=key==='artist'?await a.pages('me/following?type=artist&limit=50',true):await a.pages('me/'+key+'s?limit=50')
        const items=rows.map(row=>row?.[key]||row).filter(x=>usable(x,key)).map(x=>x.uri)
        plan.push({key,items:[...new Set(items)],skip:rows.length-items.length})
      }
    }catch(e){errors.push(categories[key]+' · '+e.message);if(e.status===429)break}
  }
  return {plan,errors}
}
async function contents(account,id){
  const rows=await account.pages('playlists/'+encodeURIComponent(id)+'/items?limit=50&additional_types=track%2Cepisode')
  return rows.map(row=>{
    const item=row?.item||row?.track
    return !row?.is_local&&(usable(item,'track')||usable(item,'episode'))?item.uri:null
  })
}
async function transfer(a,b,plan,memo,persist,status){
  checkPair(a,b)
  const report={added:0,existing:0,created:0,appended:0,skipped:0,errors:[]}
  const record=(name,e)=>{
    report.errors.push(name+' · '+e.message)
    if(!e.status||[401,429].includes(e.status)||e.status>=500)throw e
  }
  async function save(uris){
    if(!uris.length)return
    try{
      const query='?uris='+encodeURIComponent(uris.join(','))
      const flags=await b.request('me/library/contains'+query)
      if(!Array.isArray(flags)||flags.length!==uris.length||flags.some(v=>typeof v!=='boolean'))throw Error('Не удалось сверить библиотеку')
      const missing=uris.filter((u,i)=>!flags[i])
      if(missing.length)await b.request('me/library?uris='+encodeURIComponent(missing.join(',')),'PUT')
      report.existing+=uris.length-missing.length
      report.added+=missing.length
    }catch(e){
      if([400,404].includes(e.status)&&uris.length>1){
        const mid=Math.floor(uris.length/2)
        await save(uris.slice(0,mid))
        await save(uris.slice(mid))
      }else record(uris[0]+' ('+uris.length+')',e)
    }
  }
  try{
    for(const {key,items,skip} of plan){
      report.skipped+=skip
      if(key!=='playlist'){
        const ordered=items.slice().reverse()
        for(let i=0;i<ordered.length;i+=40){
          status(categories[key]+' · '+Math.min(i+40,ordered.length)+' / '+ordered.length)
          await save(ordered.slice(i,i+40))
        }
        continue
      }
      for(const [index,p] of items.entries()){
        status('Плейлист '+(index+1)+' / '+items.length+' · '+p.name)
        try{
          const source=await contents(a,p.id)
          const tracks=source.filter(Boolean)
          report.skipped+=source.length-tracks.length
          const link=JSON.stringify([a.key,b.key,p.id])
          let id=memo[link],offset=0
          if(id){
            const existing=await contents(b,id)
            if(existing.some((u,i)=>!u||u!==tracks[i]))throw Object.assign(Error('Копия изменена, пропускаю'),{status:409})
            offset=existing.length
          }else{
            const copy=await b.request('me/playlists','POST',{name:p.name,description:p.description||'',public:false})
            if(!copy.id)throw Error('Нет ID новой копии')
            id=memo[link]=copy.id
            await persist(memo)
            report.created++
          }
          for(let i=offset;i<tracks.length;i+=100){
            status(p.name+' · '+Math.min(i+100,tracks.length)+' / '+tracks.length)
            const uris=tracks.slice(i,i+100)
            await b.request('playlists/'+encodeURIComponent(id)+'/items','POST',{uris})
            report.appended+=uris.length
          }
        }catch(e){record(p.name,e)}
      }
    }
  }catch(e){report.errors.push('Перенос прерван. Повторите проверку.')}
  return report
}
if(typeof module!=='undefined')module.exports={Account,scan,transfer,checkPair,categories}
