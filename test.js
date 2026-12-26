const test=require('node:test')
const assert=require('node:assert/strict')
const {Account,scan,transfer,checkPair,categories}=require('./transfer')
const noop=()=>{}
const track=i=>({uri:'spotify:track:'+i})
test('source is read-only, account linking and refresh',async()=>{
  let n=0
  const a=new Account('abc',false,async r=>{
    if(r.op==='login'){assert(!r.scope.includes('modify'));return {code:'c',verifier:'v'}}
    if(r.body)return {data:{access_token:'t',refresh_token:'r'}}
    return n++?{status:200,data:{id:'a',account_id:'x'}}:{status:401}
  },noop)
  await a.login()
  assert.throws(()=>checkPair(a,{key:'x',id:'b'}))
  await assert.rejects(a.request('me/library','PUT'))
})
test('pagination, all categories, playlist duplicates, local items, interrupted write and restart',async()=>{
  const a=Object.assign(new Account('',false,noop,noop),{key:'a',id:'a'})
  const rows=Array.from({length:105},(_,i)=>({item:track(i)}))
  rows.push(rows[1],{item:{uri:'spotify:episode:xyz'}},{is_local:true,item:track(4)},{item:null})
  a.request=async path=>{
    if(path.startsWith('me/tracks'))return {items:[{track:track('A')}],next:'https://api.spotify.com/v1/next'}
    if(path.endsWith('/next'))return {items:Array.from({length:41},(_,i)=>({track:track(i)}))}
    if(path.includes('following'))return {artists:{items:[{uri:'spotify:artist:art'}]}}
    if(path.startsWith('me/playlists'))return {items:['a','b'].map(id=>({owner:{id},name:id,id,uri:'spotify:playlist:'+id}))}
    if(path.startsWith('playlists/a/'))return {items:rows}
    const k=path.split('/')[1].split('?')[0].slice(0,-1)
    return {items:[{[k]:{uri:'spotify:'+k+':xyz'}}]}
  }
  const {plan,errors}=await scan(a,Object.keys(categories),noop)
  assert.deepEqual(errors,[])
  assert.deepEqual(plan.map(p=>p.items.length),[42,1,1,1,1,1,1,1])
  const saved=new Set(['spotify:track:A']),copy=[],memo={}
  let creates=0,interrupted=false
  const b={id:'b',key:'b',pages:async()=>copy.map(uri=>({item:{uri}})),request:async(path,m,data)=>{
    if(path==='me/playlists'){assert.equal(data.public,false);creates++;return {id:'new'}}
    if(path==='playlists/new/items'){
      assert(data.uris.length<=100)
      copy.push(...data.uris)
      if(!interrupted){interrupted=true;throw Error('offline')}
      return
    }
    const uris=decodeURIComponent(path.split('=')[1]).split(',')
    assert(uris.length<=40)
    if(m==='PUT')uris.forEach(u=>{assert(!saved.has(u));saved.add(u)})
    else return uris.map(u=>saved.has(u))
  }}
  const run=()=>transfer(a,b,plan,memo,noop,noop)
  assert((await run()).errors.length)
  assert.equal(copy.length,100)
  const r=await run()
  assert.equal(r.skipped,2)
  assert.equal(r.appended,7)
  assert.deepEqual(copy,rows.slice(0,-2).map(x=>x.item.uri))
  assert.equal(saved.size,48)
  assert.equal((await run()).appended,0)
  assert.equal(creates,1)
  copy[0]='spotify:track:changed'
  assert((await run()).errors.length)
})
test('quota stops writes',async()=>{
  const b={id:'b',key:'b',request:async()=>{throw Object.assign(Error('quota'),{status:429})}}
  const r=await transfer({id:'a',key:'a'},b,[{key:'track',items:['spotify:track:xyz'],skip:0}],{},noop,noop)
  assert.equal(r.added,0)
  assert.match(r.errors[0],/quota/)
})
