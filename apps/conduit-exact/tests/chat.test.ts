import { expect, test } from 'bun:test'
import { sources } from '../app'
import type { NativeModule, Store, Storage } from '../app.contract.d.ts'
import { withCore } from './core'

test('appearance and composer settings survive a fresh read and can be reversed', async () => {
  await withCore(async rpc => {
    const host: NativeModule = {
      available: true,
      watch() {},
      call() { throw Error('No synchronous RPC') },
      async later({method,params}) { return { result: await rpc.call(method as string,params as object) } },
    }
    const env = [{} as Store,{} as Storage,host] as const
    expect(await sources.connection([], ...env)).toEqual({available:false,connected:false})
    const prefs = await sources.preferences([], ...env)
    await sources.theme(['dark'], ...env)
    await sources.toggleSetting(['sendOnEnter',!prefs.enter], ...env)
    await sources.defaultModel(['elm'], ...env)
    expect(await sources.preferences([], ...env)).toMatchObject({mode:'dark',enter:!prefs.enter,defaultId:'elm'})
    await sources.defaultModel([''], ...env)
    await sources.theme([prefs.mode], ...env)
    await sources.toggleSetting(['sendOnEnter',prefs.enter], ...env)
    expect(await sources.preferences([], ...env)).toEqual(prefs)
  })
},60000)

test('a Direct turn streams through the core, then reopens from local history', async () => {
  await withCore(async (rpc, baseUrl) => {
    const done = Promise.withResolvers<void>()
    let latest: object | null = null
    const events: string[] = []
    rpc.notify = (event, payload) => {
      if (!event.startsWith('turn.')) return
      events.push(event)
      latest = { event, payload }
      if (event === 'turn.completed') done.resolve()
      if (event === 'turn.failed') done.reject(Error('Turn failed'))
    }
    const host: NativeModule = {
      available: true,
      watch() {},
      call() { throw Error('No synchronous RPC') },
      async later({method,params}) {
        if (method === 'upload') {
          return {result: await rpc.upload(params as Parameters<typeof rpc.upload>[0], 'A green leaf.')}
        }
        return { result: method === 'latest' ? latest : await rpc.call(method as string,params as object) }
      },
    }
    const env = [{} as Store, {} as Storage, host] as const
    expect((await sources.accounts([], ...env)).rows).toEqual([])
    expect((await sources.chats(['',''], ...env)).rows).toEqual([])
    const fresh = await sources.connectionForm(['',''], ...env)
    const fields = {...fresh.fields,name:'Garden',endpoint:baseUrl}
    const create = await sources.saveConnection([fresh,fields,'',false], ...env)
    expect(create.status).toBe('saved')
    const catalog = await sources.options(['new'], ...env)
    expect(catalog.models.length).toBe(2)
    const model = catalog.models.find(m => m.id !== catalog.selected)!
    const limits = (action='list',id='',value='') => sources.directLimits([action,id,value], ...env)
    const initial = await limits()
    const context = initial.models.find(m=>m.id===model.id)!
    expect(context.ollama).toBe(false)
    expect(initial.tokens).toContainEqual({id:'1048576',name:'1M'})
    expect(initial.imageChoices).toContainEqual({id:'2',name:'2'})
    await limits('context',model.id,'8192')
    await limits('images','','2')
    const newLimits = await limits()
    expect(newLimits.images).toBe('2')
    expect(newLimits.models.find(m=>m.id===model.id)?.label).toBe('8K')
    expect(newLimits.models.filter(m=>m.id!==model.id)).toEqual(initial.models.filter(m=>m.id!==model.id))
    await limits('context',model.id,context.value)
    await limits('images','',initial.images)
    expect(await limits()).toEqual(initial)
    expect(catalog.canPin).toBe(true)
    await sources.pinModel(['new',model.id,true], ...env)
    const pinned = await sources.options(['new'], ...env)
    expect(pinned.groups[0].items[0]).toMatchObject({id:model.id,pinned:true})
    expect(pinned.selected).toBe(catalog.selected)
    await sources.pinModel(['new',model.id,false], ...env)
    expect((await sources.options(['new'], ...env)).groups.flatMap(g => g.items).some(m => m.pinned)).toBe(false)
    await sources.selectModel(['new',model.id], ...env)
    expect((await sources.options(['new'], ...env)).selected).toEqual(model.id)
    const target = await sources.attachmentTarget(['new',model.id,''], ...env)
    expect(target.id).toBe('device')
    expect(target.limits?.maxDocuments).toBeGreaterThan(0)
    expect(target.limits?.extensions).toContain('txt')
    const picked = {path:'app:/tmp/picked/1.txt',name:'Garden note.txt',type:'text/plain',size:12,width:null,height:null,duration:null}
    const pick = async () => (await sources.uploadFiles([
      'new',model.id,target.id,[picked],[],'','',
    ], ...env)).items[0]
    // With Bun's rejects matcher the RPC socket can close during this read.
    const rejectedUpload = await Promise.resolve(sources.uploadFiles([
      'new',model.id,'openWebUi',[picked],[],'','',
    ], ...env)).catch((error:unknown) => error)
    expect(rejectedUpload).toEqual(Error('Attachment destination changed'))
    const discarded = await pick()
    await sources.releaseFiles([[discarded.id]], ...env)
    const file = await pick()
    expect(file.name).toBe('Garden note.txt')
    expect(file.id).not.toBe(discarded.id)
    await sources.storeDraft(["new","A new draft"], ...env)
    expect((await sources.draftFor(["new",false], ...env)).text).toBe("A new draft")
    expect((await sources.draftFor(["new",true], ...env)).text).toBe("")
    await sources.storeDraft(["new",""], ...env)
    await sources.transcript(['new'], ...env)
    const extras=()=>sources.modelExtras(['','new',model.id], ...env)
    expect((await extras()).efforts).toContain('high')
    const effort=await sources.setEffort(['','new',model.id,'high',null], ...env)
    expect(effort.params).toBe('')
    expect((await extras()).current).toBe('high')
    await sources.setEffort(['','new',model.id,'automatic',null], ...env)
    expect((await extras()).current).toBe('automatic')
    const {id} = await sources.sendMessage(['new',model.id,'Name a leaf.',[file.id],false,'','',null,[]], ...env)
    await sources.transcript([id], ...env)
    await done.promise
    expect(events).toContain('turn.blocks')
    expect((await sources.live([id,''], ...env)).body).toBe('A green leaf.')
    expect((await sources.live(['unrelated',''], ...env)).body).toBe('')
    expect((await sources.chats(['',''], ...env)).rows.map(c => c.id)).toContain(id)
    let changed = Promise.withResolvers<void>()
    rpc.notify = event => { if (event === 'chats.changed') changed.resolve() }
    await sources.showChat([id], ...env)
    // The completed turn can also invalidate the list before the read is stored.
    while (true) {
      const row = (await sources.chats(['',''], ...env)).rows.find(c => c.id === id)
      expect(row).toBeDefined()
      if (row?.unread === false) break
      await changed.promise
      changed = Promise.withResolvers<void>()
    }
    await sources.showChat([''], ...env)
    const chat = await sources.transcript([id], ...env)
    expect((await sources.queueFor([id], ...env)).rows).toEqual([])
    await Promise.all(["one","two",""].map(text => sources.storeDraft([id,text], ...env)))
    expect((await sources.draftFor([id,false], ...env)).text).toBe("")
    expect(chat.rows.map(row => row.body)).toEqual(['Name a leaf.','A green leaf.'])
    expect(chat.rows[0].files.map(f => f.name)).toContain('Garden note.txt')
    expect(chat.rows[1].actions.some(a => a.id === 'copy' && a.enabled)).toBe(true)
    const auto = await sources.actionSettings([true], ...env)
    expect(auto.automatic).toBe(true)
    expect(auto.offered).toContain('copy')
    const manual = await sources.setActions([auto,false,['share','copy']], ...env)
    expect(manual.inline).toEqual(['share','copy'])
    const answer = async () => (await sources.transcript([id], ...env)).rows[1]
    const ordered = await answer()
    expect(ordered.actions.slice(0,ordered.inlineCount ?? 0).map(a=>a.id)).toEqual(['share','copy'])
    const stale = await sources.setActions([auto,true,[]], ...env).catch((e:Error)=>e.message)
    expect(stale).toBe('Actions changed')
    const empty = await sources.setActions([manual,false,[]], ...env)
    expect(empty.automatic).toBe(false)
    expect((await answer()).inlineCount).toBe(0)
    expect(await sources.setActions([empty,true,[]], ...env)).toEqual(auto)
    expect((await answer()).inlineCount).toBe(chat.rows[1].inlineCount)
    expect(chat.streaming).toBe(false)
    const outline = await sources.outline([id], ...env)
    expect(outline.map(row => row.id)).toEqual(chat.rows.map(row => row.id))
    expect(outline.every(row => row.current)).toBe(true)
    expect((await sources.messageText([id,chat.rows[1].id], ...env)).text).toBe("A green leaf.")
    expect((await sources.chats(['leaf',''], ...env)).rows.map(c => c.id)).toContain(id)
    await sources.changeChat(['rename',id,'Spring',false], ...env)
    await sources.changeChat(['pin',id,'',true], ...env)
    expect((await sources.chats(['',''], ...env)).rows[0]).toMatchObject({id,title:'Spring',pinned:true})
    await sources.changeChat(['pin',id,'',false], ...env)
    await sources.changeChat(['archive',id,'',true], ...env)
    await sources.pageChats(['archive',true], ...env)
    expect((await sources.chats(['',''], ...env)).rows[0]).toMatchObject({id,archived:true})
    await sources.changeChat(['archive',id,'',false], ...env)
    await sources.changeChat(['delete',id,'',false], ...env)
    expect((await sources.chats(['',''], ...env)).rows).toEqual([])
    const connection = catalog.connections[0].id
    const before = await sources.connectionForm([connection,''], ...env)
    expect(before.fields.name).toBe('Garden')
    const renamed = {...before.fields,name:'Orchard',tags:'green, pine',manual:'spruce\ncedar'}
    expect((await sources.saveConnection([before,renamed,'',false], ...env)).status).toBe('saved')
    const revised = await sources.connectionForm([connection,''], ...env)
    expect(revised.fields).toMatchObject({name:'Orchard',tags:'green, pine',manual:'spruce\ncedar'})
    expect((await sources.saveConnection([before,fields,'',false], ...env)).status).toBe('conflict')
    for (const enabled of [false,true]) {
      await sources.toggleConnection([connection,enabled,''], ...env)
      expect((await sources.connectionForm([connection,''], ...env)).enabled).toBe(enabled)
    }
    await sources.removeConnection([connection,''], ...env)
    expect((await sources.options(['new'], ...env)).connections).toEqual([])
  })
}, 60000)

async function withServers(run:(servers:{open:string,libre:string,gateway:string})=>Promise<void>) {
  const servers = Bun.spawn(process.env.CONDUIT_TEST_SERVERS ? [process.env.CONDUIT_TEST_SERVERS] : ['dart','tests/servers.dart'],{cwd:import.meta.dir+'/..',stdin:'pipe',stdout:'pipe',stderr:'inherit'})
  try {
    const first = await servers.stdout.getReader().read()
    if (first.done) throw Error('Test servers did not start')
    await run(JSON.parse(new TextDecoder().decode(first.value)))
  } finally {
    servers.stdin.end()
    await servers.exited
  }
}

test('two-step sign-in, note lifecycle, server switch and inactive account removal', async () => {
  await withServers(async ({open,libre}) => {
    await withCore(async (rpc, baseUrl) => {
      const host: NativeModule = {
        available:true, watch() {}, call() {throw Error('No synchronous RPC')},
        async later({method,params}) {return { result: await rpc.call(method as string,params as object) }},
      }
      const env = [{} as Store, {} as Storage, host] as const
      const credentials = ['fern@example.test','synthetic-garden'] as const
      const step = await sources.signIn(['openWebUi','Greenhouse',open,...credentials], ...env)
      expect(step.id).toBe('openWebUi')
      await sources.verify([step.id,'123456',false], ...env)
      expect((await sources.preferences([], ...env)).notes).toBe(true)
      expect((await sources.connection([], ...env)).available).toBe(true)
      // The account's notes list follows its database watch. Committing a
      // write can precede the snapshot that carries it to the window.
      await sources.transcript(['new'], ...env)
      let changed = Promise.withResolvers<void>()
      rpc.notify = event => {
        if (event === 'notes.changed') changed.resolve()
      }
      async function snapshot(query:string, ready:(rows:Awaited<ReturnType<typeof sources.listNotes>>) => boolean) {
        while (true) {
          changed = Promise.withResolvers<void>()
          const rows = await sources.listNotes([true,query], ...env)
          if (ready(rows)) return rows
          await changed.promise
        }
      }
      expect(await sources.listNotes([true,''], ...env)).toEqual([])
      const editor = await sources.openNote(['','','',''], ...env)
      await sources.saveNote(['','Orchard','**Plums**',editor.page,editor.base,editor.account], ...env)
      const created = await snapshot('', rows => rows.some(row => row.title === 'Orchard'))
      expect(created).toHaveLength(1)
      const note = await sources.openNote([created[0].id,'','',''], ...env)
      expect(note.body).toContain('Plums')
      expect(note.editable).toBe(true)
      await sources.saveNote([note.id,'Garden','Green leaves',note.page,note.base,note.account], ...env)
      const savedNotes = await snapshot('Garden', rows => rows.length > 0)
      expect(savedNotes).toHaveLength(1)
      await sources.pinNote([savedNotes[0].id,true], ...env)
      const pinned = await snapshot('Garden', rows => rows.some(note => note.pinned))
      expect(pinned).toMatchObject([{title:'Garden',pinned:true}])
      expect(await sources.listNotes([true,'Orchard'], ...env)).toEqual([])
      await sources.deleteNote([pinned[0].id], ...env)
      expect(await snapshot('', rows => rows.length === 0)).toEqual([])
      const initial = await sources.accounts([], ...env)
      expect(initial.rows).toHaveLength(1)
      expect(initial.rows[0].active).toBe(true)
      const owner=initial.rows[0].id
      const profile=await sources.connectionForm(['',owner], ...env)
      const fields={...profile.fields,endpoint:baseUrl}
      expect((await sources.saveConnection([profile,fields,'synthetic',false], ...env)).status).toBe('saved')
      async function connection() {
        await sources.reloadConnections([owner], ...env)
        return (await sources.options(['new'], ...env)).connections.find(c=>!c.local)
      }
      const relay=await connection()
      expect(relay?.enabled).toBe(true)
      const savedForm=await sources.connectionForm([relay!.id,owner], ...env)
      expect(savedForm.hasKey).toBe(true)
      expect((await sources.saveConnection([savedForm,{...savedForm.fields,tags:'wood'},'',true], ...env)).status).toBe('saved')
      const revised=await connection()
      expect((await sources.connectionForm([revised!.id,owner], ...env)).hasKey).toBe(false)
      await sources.toggleConnection([revised!.id,false,owner], ...env)
      const disabled=await connection()
      expect(disabled?.enabled).toBe(false)
      await sources.removeConnection([disabled!.id,owner], ...env)
      expect(await connection()).toBeUndefined()
      await sources.signIn(['libreChat','Gardens',libre,...credentials], ...env)
      const saved = await sources.accounts([], ...env)
      expect(saved.rows).toHaveLength(2)
      const other = saved.rows.find(a => a.kind === 'libreChat')!
      expect(other.active).toBe(true)
      await sources.changeAccount(['switch','openWebUi',initial.rows[0].id], ...env)
      expect((await sources.accounts([], ...env)).rows.find(a => a.active)?.kind).toBe('openWebUi')
      await sources.changeAccount(['remove','libreChat',other.id], ...env)
      expect((await sources.accounts([], ...env)).rows).toEqual(initial.rows)
    })
  })
},120000)

test('the transcript respects hidden rows, server reports and a read-only detail', async () => {
  const host: NativeModule = {
    available: true,
    watch() {},
    call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method !== 'chats.get') return {result:{}}
      return {result:{chat:{
        summary:{title:'Garden',readOnly:false,answering:false}, readOnly:true,
        abilities:{deleteMessages:true,continueResponse:true},
        messages:[
          {id:'old',role:'assistant',content:'Old',hidden:true},
          {id:'report',role:'user',content:'Internal',serverRows:[{title:'Timer',body:'Water plants'}]},
          {id:'leaf',role:'assistant',content:'**New**',blocks:[{kind:'followUps',followUps:['More?']}],files:[{name:'leaf.txt'}],
            versions:[{id:'leaf',content:'Original'}],siblingIds:['leaf'],
            answer:{displayName:'Elm',canRegenerate:false,footerActions:[
              {id:'copy',enabled:true},{id:'tts',enabled:true},{id:'share',enabled:true},
            ]}},
        ],
      }}}
    },
  }
  const chat = await sources.transcript(['garden'],{} as Store,{} as Storage,host)
  expect(chat.readOnly).toBe(true)
  expect(chat.comparable).toBe(false)
  expect(chat.rows[1].suggestions).toEqual([])
  expect(chat.rows.map(m => m.body)).toEqual(['Timer\nWater plants','**New**'])
  expect(chat.rows[0].report).toBe(true)
  expect(chat.rows[1].files.map(f => f.name)).toEqual(['leaf.txt'])
  expect(chat.rows[1].author).toBe('Elm')
  expect(chat.rows[1].editable).toBe(false)
  expect(chat.rows[1].versions.map(v => [v.body,v.current,v.selectable])).toEqual([
    ['Original',false,false],['**New**',true,false],
  ])
  expect(chat.rows[1].actions).toEqual([{id:'copy',enabled:true},{id:'share',enabled:true}])
})

test('a saved picture opens only from its message and is released on account change',async()=>{
  let active='garden', loads=0, releases=0
  const files=[
    {id:'iris',image:true,name:'Iris.jpg'},
    {id:'text',image:false,name:'Notes.txt'},
    {id:'other/leaf',image:true,name:'Leaf.jpg'},
    {image:true,name:'Old.png',dataUrl:'data:image/png;base64,AA=='},
  ]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method}){
      if(method==='system.handshake'||method==='events.subscribe')return {result:{}}
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:active}}
      if(method==='chats.get')return {result:{chat:{
        summary:{title:'Garden',readOnly:false,answering:false},abilities:{},
        messages:[{id:'question',role:'user',content:'Fern',files}],
      }}}
      if(method==='previewImage'){
        loads++
        active='other'
        return {result:{path:'app:/tmp/previews/view-123.jpg'}}
      }
      if(method==='closeImage'){releases++;return {result:{}}}
      throw Error('Unexpected request')
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const chat=await sources.transcript(['thread'],...env)
  expect(chat.rows[0].files.map(f=>f.picture)).toEqual(['iris','','',''])
  const load=(message:string,id:string)=>sources.savedImage(['garden','thread',message,id],...env)
  await expect(load('different','iris')).rejects.toThrow()
  await expect(load('question','text')).rejects.toThrow()
  await expect(load('question','other/leaf')).rejects.toThrow()
  expect(loads).toBe(0)
  await expect(load('question','iris')).rejects.toThrow()
  expect(loads).toBe(1)
  expect(releases).toBe(1)
  await expect(load('question','iris')).rejects.toThrow()
  expect(loads).toBe(1)
})

test('an older answer can offer a retry and a newer one can lack actions', async () => {
  const versions=[
    {id:'after',content:'Second'},
    {id:'before',content:'Draft',sources:[{label:'Elm',snippet:'Tree'}],usage:{generationTokens:12}},
  ]
  let reorder=false
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method,params}) {
      if(method==='messages.copyText'){
        const {version,messageIds}=params as {version:number,messageIds:string[]}
        if(reorder)versions.reverse()
        return {result:{text:messageIds[0]==='early' && version===1?'Clean draft':'Other answer'}}
      }
      if (method !== 'chats.get') return {result:{}}
      return {result:{chat:{
        summary:{title:'Forest',readOnly:false,answering:false},readOnly:false,
        abilities:{deleteMessages:true,continueResponse:false,branch:true},
        messages:[
          {id:'early',role:'assistant',content:'First',blocks:[{kind:'followUps',followUps:['Old']}],
            versions,
            siblingIds:['before','early','after'],
            usage:{generationTokens:0,queueSeconds:0.005,incomplete:true},answer:{
            canRegenerate:true,footerActions:[{id:'copy',enabled:false},{id:'share',enabled:true},{id:'retry',enabled:true},
              {id:'retry-without-effort',enabled:true},{id:'usage',enabled:true},{id:'fork',enabled:true},{id:'delete',enabled:true}],
          }},
          {id:'later',role:'assistant',content:'Second',modelName:'Legacy'},
          {id:'old-question',role:'user',content:'Old question'},
          {id:'new-question',role:'user',content:'New question',questionActions:['edit','copy','delete']},
          {id:'custom',role:'assistant',content:'Daisy',answer:{
            canRegenerate:false,footerActions:[{id:'copy',enabled:true},{id:'retry',enabled:true},{id:'share',enabled:true},{id:'delete',enabled:true}],
            inlineActionIds:['unknown','delete','retry','tts'],moreActionIds:['share','copy','delete'],
          }},
          {id:'overflow',role:'assistant',content:'Oak',answer:{
            canRegenerate:true,footerActions:[{id:'copy',enabled:true}],inlineActionIds:[],moreActionIds:['copy'],
          }},
          {id:'last',role:'assistant',content:'Current',blocks:[{kind:'followUps',followUps:['More?','What next?']}]},
          {id:'hidden',role:'assistant',content:'Hidden',hidden:true},
        ],
      }}}
    },
  }
  const {rows} = await sources.transcript(['forest'],{} as Store,{} as Storage,host)
  expect(rows[0].suggestions).toEqual([])
  expect(rows[4].actions).toEqual([
    {id:'delete',enabled:true},{id:'retry',enabled:false},{id:'share',enabled:true},{id:'copy',enabled:true},
  ])
  expect(rows[4].inlineCount).toBe(2)
  expect(rows[5].inlineCount).toBe(0)
  expect(rows[5].actions).toEqual([{id:'copy',enabled:true}])
  expect(rows[6].suggestions.map(s => s.name)).toEqual(['More?','What next?'])
  expect(rows[0].actions).toEqual([
    {id:'copy',enabled:false},{id:'share',enabled:true},{id:'retry',enabled:true},
    {id:'retry-without-effort',enabled:true},{id:'usage',enabled:true},{id:'fork',enabled:true},{id:'delete',enabled:true},
  ])
  expect(rows[0].usage).toMatchObject({generationTokens:'0',promptTokens:'',queueSeconds:'0.005',incomplete:true})
  expect(rows[0].versions.map(v => [v.id,v.current,v.selectable])).toEqual([
    ['before',false,true],['early',true,false],['after',false,true],
  ])
  const draft=rows[0].versions[0]
  expect(draft).toMatchObject({index:1,usage:{generationTokens:'12'},sources:[{position:1,label:'Elm',snippet:'Tree'}]})
  const preview=(kind:string)=>sources.versionText(['forest','early',draft,kind],{} as Store,{} as Storage,host)
  await expect(preview('copy')).rejects.toThrow()
  expect(await preview('share')).toEqual({text:'Clean draft'})
  reorder=true
  await expect(preview('share')).rejects.toThrow()
  await expect(preview('share')).rejects.toThrow()
  expect(rows[1].usage).toBeNull()
  expect(rows[1].actions).toEqual([])
  expect(rows[1].author).toBe('Legacy')
  expect(rows[1].editable).toBe(false)
  expect(rows[2].actions).toEqual([])
  expect(rows[3].actions.map(a => a.id)).toEqual(['edit','copy','delete'])
})

test('the note editor follows the id assigned during sync', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      return {result:method === 'notes.get' ? {
        note:{summary:{id:'server',title:'Garden',canEdit:true},markdown:'Leaves',pageId:'main',ops:[]},
      } : {}}
    },
  }
  const note = await sources.openNote(['local:seed','','',''],{} as Store,{} as Storage,host)
  expect(note.id).toBe('server')
})

test('Hermes keeps gateway tokens separate from Responses API keys', async () => {
  await withCore(async rpc => {
    const host: NativeModule = {
      available: true,
      watch() {},
      call() { throw Error('No synchronous RPC') },
      async later({method,params}) { return { result: await rpc.call(method as string,params as object) } },
    }
    const env = [{} as Store,{} as Storage,host] as const
    await sources.signIn(['hermes','Garden','http://127.0.0.1:47820','','garden-key'], ...env)
    await sources.signIn(['hermesDesktop','Pond','http://127.0.0.1:47821','','pond-token'], ...env)
    const {connections}:{connections:{name:string}[]} = await rpc.call('hermes.connections.list')
    expect(connections).toHaveLength(2)
    expect(connections.find(c => c.name === 'Garden')).toMatchObject({
      mode:'responses', hasApiKey:true, hasLegacyToken:false,
    })
    expect(connections.find(c => c.name === 'Pond')).toMatchObject({
      mode:'desktop', hasApiKey:false, hasLegacyToken:true,
    })
    expect((await sources.accounts([], ...env)).rows.filter(a => a.kind === 'hermes')).toHaveLength(2)
  })
},60000)

test('an open transcript follows late saves before and after the answering flag clears', async () => {
  let content = 'A green leaf.'
  let answering = true
  const watched = new Set<string>()
  const host: NativeModule = {
    available: true, watch(topic) { watched.add(topic) },
    call() { throw Error('No synchronous RPC') },
    async later({method}) {
      return {result:method === 'chats.get' ? {chat:{
        summary:{title:'Garden',readOnly:false,answering},readOnly:false,
        abilities:{deleteMessages:true,continueResponse:true},
        messages:[{id:'leaf',role:'assistant',content,streaming:false}],
      }} : {}}
    },
  }
  const read = () => {
    watched.clear()
    return sources.transcript(['garden'],{} as Store,{} as Storage,host)
  }
  let chat = await read()
  expect(chat.streaming).toBe(true)
  answering = false
  if (watched.has('history')) chat = await read()
  expect(chat.streaming).toBe(false)
  content = 'The orchard is green.'
  if (watched.has('history')) chat = await read()
  expect(chat.rows[0].body).toBe(content)
})

test('gateway sessions open by chat id and title-only matches keep their explanation', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      const session = {id:'run',chatId:'chat-leaf',listTitle:'Fern',preview:'Fern with attachment metadata',pinned:true,unread:true}
      if (method === 'hermes.sessions') return {result:{
        sessions:[session],archived:[{id:'winter',chatId:'chat-snow',archived:true}],
      }}
      if (method === 'hermes.sessions.search') return {result:{
        hits:[{sessionId:'run',chatId:'chat-leaf',title:'Fern'}],titlesOnly:'unreachable',
      }}
      return {result:{}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  expect((await sources.gatewaySessions(['','',false], ...env)).rows).toEqual([])
  const active = await sources.gatewaySessions(['pond','',false], ...env)
  expect(active.rows).toMatchObject([{id:'chat-leaf',title:'Fern',snippet:'',pinned:true,unread:true}])
  expect(active.archived).toBe(1)
  const expanded = await sources.gatewaySessions(['pond','',true], ...env)
  expect(expanded.rows[1]).toMatchObject({id:'chat-snow',archived:true})
  const search = await sources.gatewaySessions(['pond','Fern',false], ...env)
  expect(search.rows[0].id).toBe('chat-leaf')
  expect(search.titlesOnly).toBe('unreachable')
})

test('search hits use the same menu permissions as their chat and never invent absent ones', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later() {
      return {result:{complete:true,hits:[
        {chatId:'elm',title:'Elm',summary:{menu:{duplicate:true}}},
        {chatId:'fir',title:'Fir'},
      ]}}
    },
  }
  const {rows} = await sources.chats(['trees',''],{} as Store,{} as Storage,host)
  expect(rows[0]).toMatchObject({editable:true,duplicate:true,markUnread:false,generateTitle:false})
  expect(rows[1]).toMatchObject({editable:false,duplicate:false,markUnread:false,generateTitle:false})
})

test('a missing model selection does not route a turn to another connection', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method === 'models.list') return {result:{models:[{id:'hermes:agent:default',name:'Fern'}]}}
      return {result:{connections:[]}}
    },
  }
  const catalog = await sources.options(['new'],{} as Store,{} as Storage,host)
  expect(catalog.selected).toBe('')
  expect(catalog.groups[0].items[0].name).toBe('Fern')
  expect(catalog.canPin).toBe(false)
})

test('server controls keep their order and never cross accounts or model identities', async () => {
  let account='fern', modelId='oak'
  const writes:unknown[]=[]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:account}}
      if(method==='models.setControl')writes.push(params)
      return {result:{modelId,controls:[
        {key:'tone',label:'Variation',value:'calm',options:[{value:'calm',label:'Calm'},{value:'bright',label:'Bright'}]},
        {key:'service_tier',options:[{value:'custom'}]},
      ]}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const read=()=>sources.modelControls(['fern','branch','oak'],...env)
  const set=(option:string)=>sources.setModelControl(['fern','branch','oak','tone',option],...env)
  const controls=await read()
  expect(controls.map(c=>c.key)).toEqual(['tone','service_tier'])
  expect(controls[0].choices.map(c=>c.id)).toEqual(['calm','bright'])
  expect(controls[1].choices[0].name).toBe('custom')
  await set('bright')
  await set('')
  expect(writes).toEqual([
    {modelId:'oak',chatId:'branch',key:'tone',value:'bright'},
    {modelId:'oak',chatId:'branch',key:'tone'},
  ])
  modelId='elm'
  await expect(read()).rejects.toThrow()
  account='ash'
  await expect(set('bright')).rejects.toThrow()
  expect(writes).toHaveLength(2)
})

test('the picker follows the core sections and keeps hidden selections out of the choices', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method !== 'models.list') return {result:{connections:[]}}
      return {result:{
        selectedId:'old',canPin:true,
        models:[{id:'elm',name:'Elm'},{id:'old',name:'Old'},{id:'oak',name:'Oak',connection:'Grove',pinned:true,ollama:{profileId:'garden',remoteModelId:'trees/oak:8b'}}],
        featuredIds:['oak'],moreSections:[{label:'Trees',ids:['elm']}],
      }}
    },
  }
  const catalog = await sources.options(['saved'],{} as Store,{} as Storage,host)
  expect(catalog.selected).toBe('old')
  expect(catalog.groups.map(g => g.items.map(m => m.id))).toEqual([['oak'],['elm']])
  expect(catalog.groups[0].items[0]).toMatchObject({
    pinned:true,subtitle:'Grove',ollama:{profileId:'garden',remoteModelId:'trees/oak:8b'},
  })
  expect(catalog.groups[1].items[0].ollama).toBeNull()
  expect(catalog.groups[1].label).toBe('Trees')
  expect(catalog.canPin).toBe(true)
})

test('a gateway model stays distinguishable from a same-named server model after pinning', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method !== 'models.list') return {result:{connections:[]}}
      return {result:{
        selectedId:'gateway',featuredIds:['gateway','elm'],
        models:[{id:'elm',name:'Elm'},{id:'gateway',name:'Elm',description:'Hermes · Grove',pinned:true}],
      }}
    },
  }
  const catalog = await sources.options(['new'],{} as Store,{} as Storage,host)
  const [gateway,server] = catalog.groups[0].items
  expect(gateway.subtitle).toContain('Hermes')
  expect(gateway.subtitle).not.toEqual(server.subtitle)
  expect(catalog.models[0].name).not.toEqual(catalog.models[1].name)
  expect(catalog.selected).toBe(gateway.id)
})

test('an unsent answer retains the server refusal and its recovery choices', async () => {
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method !== 'chats.get') return {result:{}}
      return {result:{chat:{
        summary:{title:'Forest',readOnly:false,answering:false},readOnly:false,
        abilities:{deleteMessages:true,continueResponse:true},
        messages:[
          {id:'waiting',role:'assistant',content:'',queued:{offline:true}},
          {id:'gone',role:'assistant',content:'',queued:{failed:true,parentGone:true,error:'The question was removed.'}},
          {id:'effort',role:'assistant',content:'',queued:{failed:true,reasoningEffortRejected:true}},
        ],
      }}}
    },
  }
  const {rows} = await sources.transcript(['forest'],{} as Store,{} as Storage,host)
  expect(rows[0].queued).toMatchObject({offline:true,failed:false})
  expect(rows[1].queued).toMatchObject({parentGone:true,error:'The question was removed.'})
  expect(rows[2].queued).toMatchObject({reasoningEffortRejected:true,failed:true})
})

test('the outline keeps edited questions with their replies and marks the active path', async () => {
  const writes:unknown[]=[]
  let owner='maple', branch=true
  const versions=[{id:'first-edit',content:'Other'}]
  const question={id:'second-edit',role:'user',content:'Later',versions,siblingIds:['second-edit','first-edit']}
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method,params}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:owner}}
      if (method === 'chats.setCurrent') {
        writes.push(params)
        return {result:{chat:{summary:{id:'garden'}}}}
      }
      if (method === 'chats.get') return {result:{chat:{
        summary:{title:'Trees'},abilities:{branch},
        messages:[question,{...question,id:'report',serverRows:[{title:'Task'}]}],
      }}}
      if (method !== 'chats.tree') return {result:{}}
      return {result:{chatId:'garden',currentId:'second',nodes:[
        {id:'new',role:'user',timestampMs:3,preview:'New'},
        {id:'old',role:'user',timestampMs:1,preview:'Old'},
        {id:'first',parentId:'old',role:'assistant',timestampMs:2,preview:'One'},
        {id:'second',parentId:'new',role:'assistant',timestampMs:4,preview:'Two'},
        {id:'report',parentId:'missing',role:'user',timestampMs:5,preview:'Internal',
          serverRows:[{title:'Timer',body:'Water plants'}]},
        {id:'loop',parentId:'loop',role:'user',timestampMs:6,preview:'Loop'},
      ]}}
    },
  }
  const rows = await sources.outline(['garden'],{} as Store,{} as Storage,host)
  expect(rows.map(r => [r.preview,r.current,r.mine])).toEqual([
    ['Old',false,true],['One',false,false],['New',true,true],['Two',true,false],['Water plants',false,false],
  ])
  expect(rows[0].indent).toBe(rows[1].indent)
  const env=[{} as Store,{} as Storage,host] as const
  const read=async()=> (await sources.transcript(['garden'],...env)).rows
  const edited=await read()
  expect(edited[0].versions.map(v=>[v.id,v.position,v.selectable])).toEqual([
    ['second-edit',1,false],['first-edit',2,true],
  ])
  expect(edited[1].versions).toEqual([])
  const select=()=>sources.useQuestion(['maple','garden','second-edit','first-edit'],...env)
  expect(await select()).toEqual({id:'garden'})
  owner='oak'
  await expect(select()).rejects.toThrow()
  owner='maple'
  branch=false
  expect((await read())[0].versions).toEqual([])
  await expect(select()).rejects.toThrow()
  branch=true
  question.siblingIds=[]
  expect((await read())[0].versions).toEqual([])
  await expect(select()).rejects.toThrow()
  expect(writes).toEqual([{chatId:'garden',alternativeTo:'second-edit',messageId:'first-edit'}])
})

test('Apple setup requires both the core onboarding decision and a ready on-device model', async () => {
  let onboarding:boolean|undefined
  let available = false
  const host:NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method === 'system.handshake') return {result:{needsOnboarding:onboarding}}
      if (method !== 'apple.refresh') throw Error('Unexpected request')
      return {result:{models:[
        {model:'privateCloudCompute',availability:'available'},
        {model:'onDevice',availability:available ? 'available' : 'unavailable',reason:available ? undefined : 'modelNotReady'},
      ]}}
    },
  }
  const read = () => sources.appleStatus([true],{} as Store,{} as Storage,host)
  expect(await read()).toMatchObject({setup:false,available:false,reason:'modelNotReady'})
  onboarding = true
  expect(await read()).toMatchObject({setup:true,available:false})
  available = true
  expect(await read()).toMatchObject({setup:true,available:true})
  onboarding = false
  expect(await read()).toMatchObject({setup:false,available:true})
})

test('note pages use their own edit base and preserve drafts after refusals', async () => {
  const pages = [
    {id:'main',title:'Garden',path:'Garden',depth:0},
    {id:'bud',title:'Bud',path:'Garden / Bud',depth:1},
  ]
  let account = 'fern'
  let deleted = false
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method,params}) {
      if (method === 'accounts.list') return {result:{activeAccountId:account}}
      const values = params as Record<string,unknown>
      if (method === 'notes.get') {
        const sub = !deleted && values.pageId === 'bud'
        return {result:{note:{
          summary:{id:'one',title:'Garden',canEdit:true}, pages,
          pageId:sub ? 'bud' : 'main', markdown:sub ? 'Leaf' : 'Tree',
          ops:[{insert:sub ? 'Leaf' : 'Tree'}],
        }}}
      }
      if (method === 'notes.save') {
        if (values.id) {
          expect(values.pageId).toBe('bud')
          expect(values.baseOps).toEqual([{insert:'Leaf'}])
          return {error:{data:{code:'resource.notFound',args:{reason:'page'}}}}
        }
        expect(values.accountId).toBe('fern')
        expect(values.pageId).toBe('main')
        expect(values.baseOps).toBeUndefined()
        return {result:{summary:{id:'own'}}}
      }
      return {result:{}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  const page = await sources.openNote(['one','','bud','fern'], ...env)
  expect(page).toMatchObject({pages,page:'bud',body:'Leaf',removed:false})
  deleted = true
  const save = () => sources.saveNote([page.id,page.title,'Revised',page.page,page.base,page.account], ...env)
  expect(await save()).toMatchObject({issue:'page'})
  expect(await sources.openNote(['one','','bud','fern'], ...env)).toMatchObject({page:'main',removed:true})
  expect(await sources.saveNote(['',page.title,'Revised','main','[]',page.account], ...env)).toMatchObject({id:'own',issue:''})
  account = 'oak'
  expect(await save()).toMatchObject({issue:'account'})
  await expect(sources.openNote(['one','','main','fern'], ...env)).rejects.toThrow()
})

test('a note upload stays on its page and account through the file picker and upload', async () => {
  const log: string[] = []
  let account = 'fern'
  let changed = false
  let removed = false
  let readOnly = false
  const file = {id:'file',name:'Leaf.txt',size:8,contentType:'text/plain'}
  const host: NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method,params}) {
      const detail = {
        summary:{id:'garden',title:'Tree',canEdit:!readOnly},pageId:removed?'main':'bud',
        markdown:'Leaf',ops:[{insert:'Leaf'}],pages:[],files:[],
      }
      if (method === 'accounts.list') return {result:{activeAccountId:account}}
      if (method === 'notes.get') return {result:{note:detail}}
      if (method === 'upload') {
        expect(params).toMatchObject({route:'/upload',headers:{'x-conduit-filename':'Leaf.txt'}})
        log.push('upload')
        if (changed) account = 'oak'
        return {result:file}
      }
      if (method === 'notes.attach') {
        expect(params).toEqual({noteId:'garden',pageId:'bud',file})
        log.push('attach')
        return {result:{...detail,files:[file]}}
      }
      if (method === 'notes.detach') {
        expect(params).toEqual({noteId:'garden',pageId:'bud',fileId:'file'})
        log.push('detach')
        return {result:detail}
      }
      return {result:{}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  const leaf = {path:'app:/tmp/picked/leaf',name:'Leaf.txt',type:'text/plain',size:8,width:null,height:null,duration:null}
  const add = () => sources.noteFile(['garden','bud','fern','',[leaf]], ...env)
  const drop = () => sources.noteFile(['garden','bud','fern','file',[]], ...env)
  expect((await add()).snapshot?.files).toEqual([{id:'file',name:'Leaf.txt'}])
  expect((await drop()).snapshot?.files).toEqual([])
  readOnly = true
  await expect(add()).rejects.toThrow()
  await expect(drop()).rejects.toThrow()
  readOnly = false
  removed = true
  await expect(add()).rejects.toThrow()
  removed = false
  changed = true
  await expect(add()).rejects.toThrow()
  await expect(add()).rejects.toThrow()
  expect(log).toEqual(['upload','attach','detach','upload'])
})

test('folder contents preserve the shared owner restrictions and validate the requested folder', async () => {
  const host:NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later() {
      return {result:{folder:{id:'pond',name:'Pond'},chats:[
        {id:'fern',title:'Fern',readOnly:true,menu:{move:true}},
        {id:'fish',title:'Fish',folderId:'pond',menu:{move:true}},
      ]}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  const page = await sources.chats(['','pond'],...env)
  expect(page.folderName).toBe('Pond')
  expect(page.rows[0]).toMatchObject({editable:false,move:false})
  expect(page.rows[1]).toMatchObject({folder:'pond',move:true})
  await expect(sources.chats(['','grove'],...env)).rejects.toThrow()
})

test('folder picker distinguishes nested names, read grants and malformed parent cycles', async () => {
  const host:NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:'garden'}}
      return {result:{foldersEnabled:true,folders:[
        {id:'b',name:'Fern',parentId:'a',canWrite:true},
        {id:'a',name:'Garden',canWrite:true},
        {id:'c',name:'Fern',shared:true,canWrite:false,ownerName:'Rowan'},
        {id:'d',name:'Leaf',parentId:'d',canWrite:true},
      ]}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  const list = await sources.folderOptions(['garden'],...env)
  expect(list.find(f=>f.id==='b')).toMatchObject({path:'Garden / Fern',writable:true})
  expect(list.find(f=>f.id==='c')).toMatchObject({owner:'Rowan',shared:true,writable:false})
  expect(list.find(f=>f.id==='d')?.path).toBe('Leaf')
})

test('a new folder cannot move a chat across an account change', async () => {
  let account = 'garden'
  let moved = false
  const host:NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:account}}
      if (method === 'folders.create') {
        account = 'other'
        return {result:{folder:{id:'new'}}}
      }
      if (method === 'chats.move') moved = true
      return {result:{}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  await expect(sources.changeFolder(['garden','createMove','fern','','Leaf'],...env)).rejects.toThrow()
  expect(account).toBe('other')
  expect(moved).toBe(false)
})

test('a new chat in a folder cannot silently switch to a different model backend', async () => {
  let sent = ''
  const host:NativeModule = {
    available:true, watch() {}, call() { throw Error('No synchronous RPC') },
    async later({method,params}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:'garden'}}
      if (method === 'composer.options') return {result:{attachmentRoute:{destination:(params as {modelId:string}).modelId}}}
      if (method === 'turns.send') sent = (params as {folderId:string}).folderId
      return {result:{chatId:'fern'}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  await expect(sources.sendMessage(['new','device','Leaf',[],false,'pond','garden',null,[]],...env)).rejects.toThrow()
  expect(sent).toBe('')
  await sources.sendMessage(['new','openWebUi','Leaf',[],false,'pond','garden',null,[]],...env)
  expect(sent).toBe('pond')
})

test('project edits preserve unknown defaults and send only changed fields to the original account', async () => {
  let account = 'garden'
  const writes:unknown[] = []
  const project = {
    id:'oak', name:'Oak', icon:'tree', systemPrompt:'Original', modelIds:['lost','elm'],
    knowledge:[{type:'file',id:'1',name:'Map',missing:true}],
    canWrite:true, canRename:true, canEditSystemPrompt:true,
    modelChoices:[{id:'elm',name:'Elm'}], iconChoices:[],
  }
  const env = [{} as Store, {} as Storage, {
    available:true, watch() {}, call(){throw Error('Unexpected sync call')},
    async later({method,params}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:account}}
      if (method === 'folders.update') writes.push(params)
      if (method === 'folders.draftModel') return {result:{folderId:'oak',modelIds:['elm'],missing:false}}
      if (method === 'notes.list') return {result:{notes:[{id:'1',title:'Plan'}]}}
      return {result:project}
    },
  } as NativeModule] as const
  const base = await sources.readProject(['garden','oak'],...env)
  expect(base.models.map(m=>m.missing)).toEqual([true,false])
  expect(await sources.projectDefault(['garden','oak'],...env)).toEqual({id:'elm',second:'',missing:false,comparisonFallback:false})
  const notes = await sources.projectLookup(['garden','note','',1],...env)
  expect(notes.items[0].key).not.toBe(base.knowledge[0].key)
  await sources.saveProject([base,'',' Original ',base.models,base.knowledge],...env)
  await sources.saveProject([base,'tree','',base.models.slice().reverse(),base.knowledge.concat(notes.items)],...env)
  await sources.saveProject([base,'tree','Original',[],[]],...env)
  expect(writes).toEqual([
    {id:'oak',icon:''},
    {id:'oak',systemPrompt:'',modelIds:['elm','lost'],knowledge:[
      {type:'file',id:'1',name:'Map'}, {type:'note',id:'1',name:'Plan'},
    ]},
    {id:'oak',modelIds:[],knowledge:[]},
  ])
  await expect(sources.saveProject([{...base,canEditPrompt:false},'tree','Edited',[],[]],...env)).rejects.toThrow()
  await expect(sources.saveProject([{...base,canWrite:false},'tree','Original',[],[]],...env)).rejects.toThrow()
  await expect(sources.saveProject([{...base,canRename:false},'','Original',[],[]],...env)).rejects.toThrow()
  account = 'river'
  await expect(sources.saveProject([base,'tree','Edit',[],[]],...env)).rejects.toThrow()
  expect(writes).toHaveLength(3)
})

test('a folder can search later knowledge pages without moving Workspace or crossing accounts', async () => {
  let account = 'garden'
  const host:NativeModule = {
    available:true, watch() {}, call(){throw Error('Unexpected sync call')},
    async later({method,params}) {
      if (method === 'system.handshake') return {result:{}}
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:account}}
      if (method !== 'composer.knowledge') throw Error('Unexpected method')
      const {query,page} = params as {query:string,page:number}
      if (page === 3) account = 'lake'
      return {result:{total:41,items:[{id:String(page),name:query},{id:String(page),name:'Duplicate'}]}}
    },
  }
  const read = (page:number) => sources.projectLookup(['garden','collection','Trees',page],{} as Store,{} as Storage,host)
  const second = await read(2)
  expect(second.total).toBe(41)
  expect(second.items.map(i=>[i.key,i.name])).toEqual([['collection:2','Trees']])
  await expect(read(3)).rejects.toThrow('Account changed')
})

test('folder details respect server availability and never cross accounts or folders', async () => {
  let account = 'garden'
  let switchDuringRead = false
  const overview = {
    folderId:'oak', participantsAvailable:true, tagsAvailable:false, automationsAvailable:true,
    participants:[{id:'one',name:'Maple',count:3,you:true}],
    tags:[{id:'two',name:'hidden',count:4}],
    automations:[{id:'three',name:'Leaves',active:false,userName:'Bee',lastRunStatus:'failed',nextRunAt:1820000000000}],
  }
  const host:NativeModule = {
    available:true, watch() {}, call(){throw Error('Unexpected sync call')},
    async later({method}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:account}}
      if (method === 'system.handshake') return {result:{}}
      if (method !== 'folders.overview') throw Error('Unexpected method')
      if (switchDuringRead) account = 'river'
      return {result:overview}
    },
  }
  const read = () => sources.projectOverview(['garden','oak'],{} as Store,{} as Storage,host)
  const result = await read()
  expect(result.people).toEqual(overview.participants)
  expect(result.tags).toEqual([])
  expect(result.tasks[0]).toMatchObject({active:false,failed:true,owner:'Bee'})
  expect(result.tasks[0].next).not.toBe('')
  overview.tagsAvailable = true
  overview.automationsAvailable = false
  expect(await read()).toMatchObject({tags:overview.tags,tasks:[]})
  overview.folderId = 'birch'
  await expect(read()).rejects.toThrow('Folder changed')
  overview.folderId = 'oak'
  switchDuringRead = true
  await expect(read()).rejects.toThrow('Account changed')
})

test('comparison slots keep their own answer, status and merge across history updates', async () => {
  const secondary = {id:'second',modelName:'Elm',content:'Leaves',streaming:true,errorCode:''}
  const host:NativeModule = {
    available:true,watch(){},call(){throw Error('Unexpected sync')},
    async later({method}) {
      if (method !== 'chats.get') return {result:{}}
      return {result:{chat:{
        summary:{title:'Trees',readOnly:false,answering:false}, readOnly:false,
        abilities:{branch:true,deleteMessages:true,continueResponse:true,compare:true},
        messages:[{
          role:'assistant',id:'first',modelName:'Old label',content:'Bark',merged:'Forest',
          answer:{displayName:'Elm',canRegenerate:false,footerActions:[{id:'copy',enabled:true}]},
          versions:[secondary,{id:'old',content:'Old',merged:'Before',usage:{totalTokens:44}}],
          comparison:[{index:0,answerIds:['first']},{index:1,answerIds:['old','second']}],
        }],
      }}}
    },
  }
  const read = () => sources.transcript(['forest'],{} as Store,{} as Storage,host)
  const first = await read()
  expect(first.comparable).toBe(true)
  expect(first.streaming).toBe(true)
  const row = first.rows[0]
  expect(row.versions).toEqual([])
  expect(row.editable).toBe(false)
  expect(row.comparison.filter(a=>a.current)).toMatchObject([
    {id:'first',name:'Elm',number:1,numbered:true,merged:'Forest',streaming:false,body:'Bark'},
    {id:'second',name:'Elm',number:2,numbered:true,merged:'',streaming:true,body:'Leaves'},
  ])
  expect(row.comparison[1]).toMatchObject({id:'old',index:1,usage:{totalTokens:'44'},current:false,position:1,total:2,previous:'',next:'second',merged:'Before',canStop:false})
  expect(row.comparison[2]).toMatchObject({id:'second',position:2,total:2,previous:'old',next:''})
  secondary.streaming=false
  secondary.errorCode='turn.failed'
  const finished=await read()
  expect(finished.streaming).toBe(false)
  expect(finished.rows[0].comparison[2].failed).toBe(true)
  expect(finished.rows[0].comparison[0].failed).toBe(false)
})

test('manual and saved comparisons preserve slot order, validate the server and never fall back to one answer', async () => {
  const writes:unknown[]=[]
  let owner='garden', enabled=true, refuse=false
  let saved = {folderId:'grove',modelIds:['elm','ash'],compare:true,comparisonFallback:true}
  const host:NativeModule = {
    available:true, watch(){}, call(){throw Error('Unexpected sync')},
    async later({method,params}) {
      switch(method) {
        case 'accounts.list': return {result:{primary:'openWebUi',activeAccountId:owner}}
        case 'folders.draftModel': return {result:saved}
        case 'composer.options': return {result:{
          compareModels:enabled,attachments:{files:true},attachmentRoute:{destination:(params as {modelId:string}).modelId==='local'?'device':'openWebUi'},
        }}
        case 'models.list': return {result:{
          models:[{id:'ash',name:'Ash'},{id:'elm',name:'Elm'},{id:'hidden',name:'Hidden'},
            {id:'local',name:'Device',connection:'Direct'},{id:'hermes:agent:default',name:'Hermes'}],
          featuredIds:['elm','ash','local','hermes:agent:default'],
        }}
        case 'turns.send':
          writes.push(params)
          if (refuse) return {error:{data:{code:'invalidParams',args:{reason:'settingsConflict',source:'chatOverride',models:'ash'}}}}
          return {result:{chatId:'wood'}}
        default: return {result:{}}
      }
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  expect((await sources.comparisonOptions(['garden','new'],...env)).map(m=>m.id)).toEqual(['elm','ash'])
  const send=(a:string,b:string,project=false)=>sources.compareMessage(['garden','new','elm','Notes',['paper'],'grove',a,b,project,null,[]],...env)
  expect((await send('ash','elm')).id).toBe('wood')
  expect((await send('elm','elm')).id).toBe('wood')
  expect(writes).toEqual([
    {text:'Notes',fileIds:['paper'],folderId:'grove',compareModels:['ash','elm']},
    {text:'Notes',fileIds:['paper'],folderId:'grove',compareModels:['elm','elm']},
  ])
  const override={account:'garden',model:'elm',params:JSON.stringify({reasoning_effort:'medium'})}
  await sources.compareMessage(['garden','new','elm','Notes',[],'','elm','ash',false,override,[]],...env)
  expect(writes.pop()).toMatchObject({compareModels:['elm','ash'],chatParams:{reasoning_effort:'medium'}})
  refuse=true
  expect(await send('elm','ash')).toMatchObject({id:'',reason:'chatOverride',first:'Ash'})
  expect((await send('elm','local')).id).toBe('')
  expect((await send('hidden','ash')).id).toBe('')
  enabled=false
  expect((await send('elm','ash')).id).toBe('')
  refuse=false
  const read = () => sources.projectDefault(['garden','grove'],...env)
  expect(await read()).toMatchObject({id:'elm',second:'ash',comparisonFallback:true})
  expect((await send('elm','ash',true)).id).toBe('wood')
  expect(writes.at(-1)).toEqual({text:'Notes',fileIds:['paper'],folderId:'grove',compareModels:['elm','ash']})
  saved={...saved,modelIds:['elm','elm']}
  expect((await send('elm','ash',true)).id).toBe('')
  expect((await send('elm','elm',true)).id).toBe('wood')
  saved={...saved,compare:false}
  expect((await read()).second).toBe('')
  expect((await send('elm','elm',true)).id).toBe('')
  owner='other'
  await expect(send('ash','elm')).rejects.toThrow()
  expect(writes).toHaveLength(5)
})

test('merge actions use the current answer and progress stays in its chat', async () => {
  const requests:unknown[]=[]
  const payload = {chatId:'wood',messageId:'oak',targetId:'oak',text:'Grove',running:true,error:''}
  let action = 'merge', owner = 'garden'
  const eligible = ['oak','elm','pine']
  const long = 'x'.repeat(199)+'👨‍👩‍👧‍👦'
  const host:NativeModule = {
    available:true,watch(){},call(){throw Error('Unexpected sync')},
    async later({method,params}) {
      if (method === 'accounts.list') return {result:{primary:'openWebUi',activeAccountId:owner}}
      if (method === 'latest') return {result:{event:'messages.merge',payload}}
      if (method === 'turns.merge') {
        requests.push(params)
        return {result:{targetId:'oak'}}
      }
      if (method === 'chats.get') return {result:{chat:{
        summary:{title:'Wood',readOnly:false,answering:false},readOnly:false,
        abilities:{branch:true,deleteMessages:true,continueResponse:true,compare:true},
        messages:[{
          role:'assistant',id:'oak',content:'Leaves',
          answer:{canRegenerate:false,footerActions:[{id:action,enabled:true},{id:'usage',enabled:true}]},
          versions:[{id:'elm',content:'  Small\n seeds '},{id:'pine',content:long+'z'},{id:'ash',content:'Failed',errorCode:'failed'}],
          mergeableIds:eligible,
          comparison:['oak','elm','pine','ash'].map((id,index)=>({index,answerIds:[id]})),
        }],
      }}}
      return {result:{}}
    },
  }
  const env = [{} as Store,{} as Storage,host] as const
  const read = async () => (await sources.transcript(['wood'],...env)).rows[0].actions.map(a=>a.id)
  expect(await read()).toEqual(['merge','usage'])
  const choices = (await sources.transcript(['wood'],...env)).rows[0].comparison
  expect(choices.filter(a=>a.mergeable).map(a=>a.preview)).toEqual(['Leaves','Small seeds',long+'…'])
  const merge = (ids:string[]) => sources.mergeSelected(['garden','wood','oak',ids],...env)
  for (const ids of [[],['elm'],['elm','elm'],['elm','ash']]) await expect(merge(ids)).rejects.toThrow()
  await merge(['pine','elm'])
  eligible.pop()
  await expect(merge(['pine','elm'])).rejects.toThrow()
  owner='other'
  await expect(merge(['oak','elm'])).rejects.toThrow()
  owner='garden'
  await merge(['oak','elm'])
  action = 'stop-merge'
  expect(await read()).toEqual(['stop-merge','usage'])
  await expect(merge(['oak','elm'])).rejects.toThrow()
  expect(await sources.live(['wood',''],...env)).toMatchObject({mergeId:'oak',body:'Grove',streaming:false})
  expect((await sources.live(['park',''],...env)).mergeId).toBe('')
  await sources.restartTurn(['wood','oak','stop-merge'],...env)
  const target={chatId:'wood',messageId:'oak',targetId:'oak'}
  expect(requests).toEqual([
    {...target,sourceIds:['elm','pine']}, {...target,sourceIds:['oak','elm']}, {...target,stop:true},
  ])
  payload.running=false
  payload.error='unavailable'
  expect(await sources.live(['wood',''],...env)).toMatchObject({mergeId:'oak',mergeError:'unavailable',body:''})
})

test('the visible comparison follows its own blocks and can stop only its own response', async () => {
  const stops:unknown[]=[]
  const host:NativeModule = {
    available:true,watch(){},call(){throw Error('Unexpected sync')},
    async later({method,params}) {
      if(method==='latest'){
        const id=(params as {messageId?:string}).messageId ?? 'second'
        return {result:{event:'turn.blocks',runningIds:['first','second'],payload:{
          chatId:'wood',messageId:id,blocks:[{kind:'text',markdown:id==='first'?'Leaf':'Bark'}],
        }}}
      }
      if(method==='turns.stop') {
        stops.push(params)
        return {result:{stopped:true}}
      }
      return {result:{}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const first=await sources.live(['wood','first'],...env)
  expect(first.id).toBe('first')
  expect(first.sections[0].body).toBe('Leaf')
  expect(first.runningIds).toEqual(['first','second'])
  expect((await sources.live(['wood','second'],...env)).id).toBe('second')
  expect((await sources.live(['park','first'],...env)).runningIds).toEqual([])
  await sources.stopResponse(['wood','second'],...env)
  await expect(sources.stopResponse(['wood',''],...env)).rejects.toThrow()
  expect(stops).toEqual([{chatId:'wood',messageId:'second'}])
})

test('a companion completion can refresh the thread without replaying itself', async () => {
  let scope='', repeats=0, disconnect=false
  const scopes:string[]=[]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('Unexpected sync')},
    async later({method,params}){
      if(method==='events.subscribe'){
        const next=(params as {scopes:string[]}).scopes[0] ?? ''
        if(next && next===scope)repeats++
        scopes.push(next)
        scope=next
      }
      if(method==='chats.get'){
        if(disconnect){
          disconnect=false
          scope=''
          throw Error('Closed')
        }
        return {result:{chat:{summary:{title:'Trees',readOnly:false,answering:true},messages:[],
          abilities:{branch:false,deleteMessages:false,continueResponse:false},readOnly:false}}}
      }
      return {result:{}}
    },
  }
  const show=(id:string)=>sources.transcript([id],{} as Store,{} as Storage,host)
  await show('oak')
  await Promise.all([show('oak'),show('oak')])
  expect(repeats).toBe(0)
  await show('new')
  await show('oak')
  disconnect=true
  await expect(show('oak')).rejects.toThrow()
  await show('oak')
  expect(scopes).toEqual(['oak','','oak','oak'])
})

test('ratings stay on the current saved answer and its account through review and removal',async()=>{
  let account='garden',branch=true,answer='leaf',streaming=false,switchDuringRead=false
  const writes:unknown[]=[]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:account}}
      if(method==='chats.get')return {result:{chat:{
        summary:{id:'tree',readOnly:false,answering:streaming},abilities:{branch},
        messages:[{role:'assistant',id:answer,answer:{footerActions:[]},rating:-1}],
      }}}
      if(method==='turns.feedback'){
        if(switchDuringRead)account='meadow'
        return {result:{rating:-1,details:{score:3,reason:'too_verbose',comment:'Shorter'}}}
      }
      if(method==='turns.rate'||method==='turns.unrate')writes.push({method,params})
      return {result:{}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const read=()=>sources.readRating(['garden','tree','leaf'],...env)
  const save=()=>sources.writeRating(['garden','tree','leaf',1,9,'attention_to_detail','  Clear  '],...env)
  expect(await read()).toEqual({rating:-1,score:3,reason:'too_verbose',comment:'Shorter'})
  expect(writes).toHaveLength(0)
  branch=false
  await expect(save()).rejects.toThrow()
  branch=true
  streaming=true
  await expect(save()).rejects.toThrow()
  streaming=false
  answer='new'
  await expect(save()).rejects.toThrow()
  answer='leaf'
  switchDuringRead=true
  await expect(read()).rejects.toThrow()
  await expect(save()).rejects.toThrow()
  expect(writes).toHaveLength(0)
  account='garden'
  await save()
  await sources.writeRating(['garden','tree','leaf',0,0,'',''],...env)
  expect(writes).toEqual([
    {method:'turns.rate',params:{chatId:'tree',messageId:'leaf',rating:1,details:{score:9,reason:'attention_to_detail',comment:'Clear'}}},
    {method:'turns.unrate',params:{chatId:'tree',messageId:'leaf'}},
  ])
})

test('Direct edits require a successful probe and a still-current profile', async () => {
  let reachable=false
  let changed=false
  const writes:Record<string,unknown>[]=[]
  const local={id:'garden',name:'Garden',kind:'openai',baseUrl:'https://orchard.invalid',
    hasApiKey:true,apiVersion:'sample',apiKeyHeader:true,enabled:false,tailscaleRouting:'never',
    customHeaderNames:['X-Plant'],manualModelIds:['oak','ash'],tags:['pine'],modelIdPrefix:'west'}
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='direct.list')return {result:{connections:[local,{...local,id:'relay',openWebUi:true}]}}
      if(method==='direct.test'){
        if(changed)local.name='Other'
        return {result:{reachable}}
      }
      if(method==='direct.save')writes.push(params as Record<string,unknown>)
      return {result:{}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  await expect(sources.connectionForm(['relay',''],...env)).rejects.toThrow()
  const before=await sources.connectionForm(['garden',''],...env)
  const fields={...before.fields,name:'Grove'}
  const save=(clear=false)=>sources.saveConnection([before,fields,'',clear],...env)
  expect((await save()).status).toBe('unreachable')
  expect(writes).toHaveLength(0)
  reachable=true
  expect((await save()).status).toBe('saved')
  expect(writes[0]).toMatchObject({id:'garden',name:'Grove',enabled:false,apiVersion:'sample',apiKeyHeader:true,
    tailscaleRouting:'never',manualModelIds:['oak','ash'],tags:['pine'],modelIdPrefix:'west'})
  expect(writes[0].apiKey).toBeUndefined()
  expect(writes[0].customHeaders).toBeUndefined()
  await save(true)
  expect(writes[1].apiKey).toBe('')
  changed=true
  expect((await save()).status).toBe('conflict')
  expect(writes).toHaveLength(2)
})

test('Ollama keeps unknown load state distinct and lets the server choose a duration again', async () => {
  const actions:unknown[]=[]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='system.handshake')return {result:{}}
      actions.push({method,params})
      if(method==='direct.ollamaKeepAlive' && (params as {value?:string}).value==='bad'){
        return {error:{data:{code:'rpc.invalidParams'}}}
      }
      return {result:{lifecycle:true,models:[
        {id:'elm',name:'Elm',loaded:false},
        {id:'ash',name:'Ash',loaded:true,keepAlive:'30m'},
        {id:'oak',name:'Oak'},
      ]}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const list=await sources.ollamaModels(['garden','list','',''],...env)
  expect(list.models.map(m=>m.loaded)).toEqual([false,true,null])
  expect(list.models[1].keepAlive).toBe('30m')
  expect((await sources.ollamaModels(['garden','keep','elm','bad'],...env)).invalid).toBe(true)
  await sources.ollamaModels(['garden','keep','elm',''],...env)
  expect(actions.at(-1)).toEqual({method:'direct.ollamaKeepAlive',params:{id:'garden',model:'elm'}})
  await expect(sources.ollamaModels(['garden','other','elm',''],...env)).rejects.toThrow()
  expect(actions).toHaveLength(3)
})

test('quick actions use current core targets and refuse a changed offer or account before sending',async()=>{
  const writes:unknown[]=[]
  let owner='fern', destination='openWebUi'
  const tools=[
    {id:'web',kind:'web'}, {id:'draw',kind:'image'},
    {id:'garden',kind:'tool',targetId:'garden',name:'Garden'},
    {id:'filter:leaf',kind:'filter',targetId:'leaf',name:'Leaf'},
  ]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:owner}}
      if(method==='composer.options')return {result:{
        attachmentRoute:{destination},quickPills:tools,filterDefaults:['leaf','ash'],
        filters:[{id:'leaf'},{id:'ash'}],
      }}
      if(method==='turns.send')writes.push(params)
      return {result:{chatId:'chat'}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const target=()=>sources.attachmentTarget(['new','elm',''],...env)
  const display=await target()
  expect(display).not.toHaveProperty('filterDefaults')
  const choices=display.pills
  expect(choices.map(o=>o.on)).toEqual([false,false,false,true])
  const send=()=>sources.sendMessage(['new','elm','Pond',[],false,'','fern',null,choices.map(p=>({...p,on:!p.on}))],...env)
  expect(await send()).toEqual({id:'chat'})
  expect(writes.pop()).toMatchObject({webSearch:true,imageGeneration:true,toolIds:['garden'],filterIds:['ash']})
  owner='other'
  expect(await send().catch(e=>e.message)).toBe('Account changed')
  owner='fern'
  tools[2].targetId='changed'
  expect(await send().catch(e=>e.message)).toBe('Quick actions changed')
  destination='device'
  expect((await target()).pills).toEqual([])
  expect(await send().catch(e=>e.message)).toBe('Quick actions changed')
  expect(writes).toEqual([])
})

test('server files belong to one account and send by id without an upload',async()=>{
  let primary='garden',backend='openWebUi',available=true,switchOnList=false
  const writes:unknown[]=[]
  let loads=0,releases=0
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:primary}}
      if(method==='composer.options')return {result:{
        attachmentRoute:{destination:backend},attachments:{files:true,serverFiles:available},
      }}
      if(method==='previewImage'){
        loads++
        if(loads===2)primary='other'
        return {result:{path:'app:/tmp/previews/view-123.png'}}
      }
      if(method==='closeImage'){releases++;return {result:{}}}
      if(method==='files.list'){
        expect(params).toEqual({query:'leaf'})
        if(switchOnList)primary='other'
        return {result:{items:[
          {id:'a',name:'Leaf.txt',size:1620,updatedAtMs:1660220102000},
          {id:'a',name:'Duplicate'},
          {id:'b',name:'Leaf.png',contentType:'image/png'},
        ]}}
      }
      if(method==='turns.send'||method==='queue.add'||method==='upload')writes.push({method,params})
      return {result:{chatId:'chat'}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const list=()=>sources.serverFileList(['garden','new','elm','',' leaf ',['b']],...env)
  const target=()=>sources.attachmentTarget(['new','elm',''],...env)
  const send=()=>sources.sendMessage(['new','elm','Tree',['a'],false,'','garden',null,[]],...env)
  const queue=()=>sources.enqueue(['chat','Tree',['a'],'garden'],...env)
  expect((await target()).serverFiles).toBe(true)
  const rows=await list()
  expect(rows.map(r=>r.file.id)).toEqual(['a','b'])
  expect(rows[0].file).toMatchObject({owner:'garden',chat:'new',model:'elm',target:'openWebUi',image:false})
  expect(rows[0].detail).not.toBe('')
  expect(rows[1].file.image).toBe(true)
  expect(rows[1].file.preview).toBe('')
  const photo=rows[1].file
  const preview=(file:typeof photo)=>sources.draftImage([file],...env)
  await expect(preview(rows[0].file)).rejects.toThrow()
  await expect(preview({...photo,id:'../b'})).rejects.toThrow()
  await expect(preview({...photo,owner:'other'})).rejects.toThrow()
  await expect(preview({...photo,target:'device'})).rejects.toThrow()
  expect(loads).toBe(0)
  expect((await preview(photo)).path).toBe('app:/tmp/previews/view-123.png')
  await expect(preview(photo)).rejects.toThrow('Account changed')
  expect(releases).toBe(1)
  await expect(preview(photo)).rejects.toThrow('Account changed')
  expect(loads).toBe(2)
  primary='garden'
  expect(rows.map(r=>r.selected)).toEqual([false,true])
  // A runtime with limited ICU data must still offer the file.
  const format = Intl.NumberFormat
  try {
    Intl.NumberFormat = new Proxy(format,{
      construct(target,args) {
        if (args[1]?.style === 'unit') throw new RangeError('Unit unavailable')
        return Reflect.construct(target,args)
      },
    })
    const limited = await list()
    expect(limited.map(r=>r.file.id)).toEqual(['a','b'])
    expect(limited[0].detail).not.toBe('')
  } finally {
    Intl.NumberFormat = format
  }
  switchOnList=true
  await expect(list()).rejects.toThrow('Account changed')
  await expect(send()).rejects.toThrow('Account changed')
  await expect(queue()).rejects.toThrow('Account changed')
  primary='garden'
  available=false
  expect((await target()).serverFiles).toBe(false)
  await expect(list()).rejects.toThrow()
  available=true
  backend='device'
  expect((await target()).serverFiles).toBe(false)
  await expect(send()).rejects.toThrow()
  expect(writes).toHaveLength(0)
  backend='openWebUi'
  await send()
  await queue()
  expect(writes).toMatchObject([
    {method:'turns.send',params:{fileIds:['a'],model:'elm'}},
    {method:'queue.add',params:{fileIds:['a'],chatId:'chat'}},
  ])
})

test('photo-only models accept images and recheck support before uploading',async()=>{
  let images=true, files=false, pdf=false, uploads=0
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method}){
      if(method==='system.handshake')return {result:{}}
      if(method==='composer.options')return {result:{
        attachmentRoute:{destination:'device'},attachments:{files,images},
        directLimits:{images,pdf,maxImages:3,maxDocuments:4,maxDocumentBytes:2048,
          maxImageBytesTotal:5120,maxPdfBytesTotal:4096,documentExtensions:['txt','md']},
      }}
      if(method!=='upload')throw Error('Unexpected request')
      uploads++
      return {result:{id:'photo',name:'Leaf.png',size:42,contentType:'image/png'}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const target=()=>sources.attachmentTarget(['new','elm',''],...env)
  const upload=(type:string)=>sources.uploadFiles([
    'new','elm','device',[{path:'app:/tmp/picked/1.png',name:'Leaf.png',type}],[],'','',
  ],...env)
  expect(await target()).toMatchObject({id:'device',images:true,files:false,
    limits:{maxImages:3,imageTotal:'5 KiB',pdfTotal:'',extensions:''}})
  expect((await upload('image/png')).items[0].image).toBe(true)
  await expect(upload('text/plain')).rejects.toThrow()
  files=true
  images=false
  expect(await target()).toMatchObject({id:'device',images:false,files:true,
    limits:{maxDocuments:4,documentSize:'2 KiB',imageTotal:'',pdfTotal:'',extensions:'txt, md'}})
  pdf=true
  expect((await target()).limits?.pdfTotal).toBe('4 KiB')
  await expect(upload('image/png')).rejects.toThrow()
  expect(uploads).toBe(1)
})

test('a rejected file leaves its successful predecessors in the next Direct budget',async()=>{
  const budgets:string[]=[]
  let reject=true
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='system.handshake')return {result:{}}
      if(method==='composer.options')return {result:{
        attachmentRoute:{destination:'device'},attachments:{files:true,images:true},
      }}
      if(method!=='upload')throw Error('Unexpected request')
      const {headers}=params as {headers:Record<string,string>}
      const name=headers['x-conduit-filename']
      budgets.push(headers['x-conduit-tray'])
      if(reject && name==='b.txt')return {error:{data:{
        code:'rpc.invalidParams',args:{reason:'tooManyDocuments',limit:'4'},
      }}}
      return {result:{id:name,name,size:8,contentType:name==='a.png'?'image/png':'text/plain'}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const picks=['a.png','b.txt','c.txt'].map((name,i)=>({
    path:'app:/tmp/picked/'+name,name,type:i?'text/plain':'image/png',
  }))
  const first=await sources.uploadFiles(['new','elm','device',picks,[],'',''],...env)
  expect(first.reason).toBe('tooManyDocuments')
  expect(first.items.map(f=>f.id)).toEqual(['a.png'])
  expect(first.items[0].preview).toBe(picks[0].path)
  reject=false
  const rest=await sources.uploadFiles(['new','elm','device',picks.slice(first.items.length),first.items,'',''],...env)
  expect(rest.reason).toBe('')
  expect(rest.items.map(f=>f.id)).toEqual(['b.txt','c.txt'])
  expect(rest.items.map(f=>f.preview)).toEqual(['',''])
  expect(budgets).toEqual(['','a.png:8:image','a.png:8:image','a.png:8:image,b.txt:8:file'])
})

test('a note batch reports a rejected upload and continues on the same page',async()=>{
  let account='fern'
  const saved:{id:string,name:string}[]=[]
  const files=['a','b','c'].map(name=>({
    name:name+'.txt',path:'app:/tmp/picked/'+name+'.txt',type:'text/plain',size:3,
    width:null,height:null,duration:null,
  }))
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      const note={summary:{id:'tree',title:'Tree',canEdit:true},pageId:'bud',markdown:'Bud',ops:[],files:saved}
      if(method==='accounts.list')return {result:{activeAccountId:account}}
      if(method==='notes.get')return {result:{note}}
      if(method==='upload'){
        const {picked}=params as {picked:string}
        const name=files.find(f=>f.path===picked)!.name
        if(name==='b.txt')throw Error('Unable to upload')
        return {result:{id:name,name,size:3}}
      }
      if(method==='notes.attach'){
        const {file}=params as {file:{id:string,name:string}}
        saved.push(file)
        return {result:note}
      }
      return {result:{}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const add=()=>sources.noteFile(['tree','bud','fern','',files],...env)
  const result=await add()
  expect(result.snapshot?.files.map(f=>f.id)).toEqual(['a.txt','c.txt'])
  expect(result.failures.map(f=>f.name)).toEqual(['b.txt'])
  account='oak'
  await expect(add()).rejects.toThrow()
  expect(saved).toHaveLength(2)
})

test('Open WebUI Direct storage stays bound to the account that confirmed the edit', async () => {
  let active='fern', switched=false, loadFailed=false, tether=false, uncertain=false, reloads=0
  const remote={id:'garden',name:'Garden',kind:'openai',openWebUi:true,baseUrl:'https://orchard.invalid',hasApiKey:true}
  const writes:string[]=[]
  const host:NativeModule={
    available:true, watch(){}, call(){throw Error('No synchronous RPC')},
    async later({method,params}){
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:active}}
      if(method==='direct.reload')reloads++
      if(method==='direct.list'||method==='direct.reload')return {result:{connections:[remote,{...remote,id:'legacy',compatible:false}],
        openWebUiAvailable:!tether,openWebUiMovedToTether:tether,openWebUiLoadFailed:loadFailed}}
      if(method==='direct.test'){
        if(switched)active='pine'
        return {result:{reachable:true}}
      }
      if(method==='direct.save'){
        if(uncertain)throw Error('Lost confirmation')
        expect(params).toMatchObject({openWebUi:true,kind:'openai',baseUrl:remote.baseUrl})
        expect((params as {apiKey?:string}).apiKey).toBe((params as {id?:string}).id ? undefined : 'synthetic')
      }
      if(method==='models.list')return {result:{models:[]}}
      if(String(method).startsWith('direct.'))writes.push(String(method))
      return {result:{}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const prepare=(id='',owner='fern')=>sources.connectionForm([id,owner],...env)
  await expect(prepare('garden','')).rejects.toThrow()
  await expect(prepare('legacy')).rejects.toThrow()
  const fresh=await prepare()
  expect(fresh.owner).toBe('fern')
  const create=()=>sources.saveConnection([fresh,{...fresh.fields,endpoint:remote.baseUrl},'synthetic',false],...env)
  expect((await create()).status).toBe('saved')
  const original=await prepare('garden')
  const edit=()=>sources.saveConnection([original,{...original.fields,tags:'new'},'',false],...env)
  expect((await edit()).status).toBe('saved')
  await sources.toggleConnection(['garden',false,'fern'],...env)
  await sources.removeConnection(['garden','fern'],...env)
  expect(writes).toEqual(['direct.save','direct.save','direct.setEnabled','direct.remove'])
  uncertain=true
  expect((await create()).status).toBe('unconfirmed')
  expect(reloads).toBe(1)
  uncertain=false
  switched=true
  await expect(create()).rejects.toThrow()
  await expect(edit()).rejects.toThrow()
  await expect(sources.toggleConnection(['garden',false,'fern'],...env)).rejects.toThrow()
  await expect(sources.removeConnection(['garden','fern'],...env)).rejects.toThrow()
  active='fern'
  loadFailed=true
  await expect(prepare()).rejects.toThrow()
  expect((await sources.options(['new'],...env)).accountStore).toBe('failed')
  loadFailed=false
  tether=true
  await expect(prepare()).rejects.toThrow()
  expect((await sources.options(['new'],...env)).accountStore).toBe('tether')
  expect(writes.length).toBe(4)
})

test('a new effort draft follows one model and account into its first turn only', async () => {
  let account='fern',saved=false
  const writes:object[]=[]
  const host:NativeModule={
    available:true,watch(){},call(){throw Error('Unexpected sync')},
    async later({method,params}){
      if(method==='accounts.list')return {result:{primary:'openWebUi',activeAccountId:account}}
      if(method==='models.options')return {result:{modelId:'elm',reasoning:{visible:true,current:'low',options:['automatic','low'],allowsCustom:true}}}
      if(method==='models.setReasoningEffort'){
        const p=params as {chatId?:string,effort:string,draft?:object}
        saved=!!p.chatId
        return {result:{modelId:'elm',reasoning:{current:p.effort},
          draft:saved ? undefined : {...p.draft,reasoning_effort:p.effort==='automatic' ? null : p.effort}}}
      }
      if(method==='turns.send'){
        writes.push(params as object)
        return {result:{chatId:'tree'}}
      }
      return {result:{}}
    },
  }
  const env=[{} as Store,{} as Storage,host] as const
  const options=await sources.modelExtras(['fern','new','elm'],...env)
  expect(options.efforts).toEqual(['automatic','low'])
  expect(options.custom).toBe(true)
  expect(options.fast).toBeNull()
  const draft=await sources.setEffort(['fern','new','elm','light',null],...env)
  const send=(id:string,model:string)=>sources.sendMessage([id,model,'Notes',[],false,'','',draft,[]],...env)
  await expect(send('new','ash')).rejects.toThrow()
  await expect(send('tree','elm')).rejects.toThrow()
  account='ivy'
  await expect(send('new','elm')).rejects.toThrow()
  account='fern'
  await send('new','elm')
  const prior={...draft,params:JSON.stringify({temperature:0,system:'',reasoning_effort:'light'})}
  const reset=await sources.setEffort(['fern','new','elm','automatic',prior],...env)
  expect(JSON.parse(reset.params)).toEqual({temperature:0,system:'',reasoning_effort:null})
  await sources.sendMessage(['new','elm','Second',[],true,'','',reset,[]],...env)
  expect(writes).toHaveLength(2)
  expect(writes[0]).toMatchObject({chatParams:{reasoning_effort:'light'}})
  expect(writes[1]).toMatchObject({chatParams:{reasoning_effort:null}})
  const changed=await sources.setEffort(['fern','tree','elm','low',null],...env)
  expect(saved).toBe(true)
  expect(changed.params).toBe('')
})

test('Hermes Fast Tier is offered only for the selected model and resets on switching', async () => {
  await withServers(async ({gateway}) => {
    await withCore(async rpc => {
      const host:NativeModule={
        available:true,watch(){},call(){throw Error('Unexpected sync')},
        async later({method,params}) {return {result:await rpc.call(method as string,params as object)}},
      }
      const env=[{} as Store,{} as Storage,host] as const
      await sources.transcript(['new'], ...env)
      let change=Promise.withResolvers<void>()
      rpc.notify=event=>{if(event==='models.changed')change.resolve()}
      await sources.signIn(['hermesDesktop','Garden',gateway,'','synthetic-pond'], ...env)
      async function catalog() {
        while (true) {
          change=Promise.withResolvers<void>()
          const {models}=await sources.options(['new'], ...env)
          const iris=models.find(m=>m.name==='iris')
          const elm=models.find(m=>m.name==='elm')
          if (iris && elm) return {iris:iris.id,elm:elm.id}
          await change.promise
        }
      }
      const {iris,elm}=await catalog()
      const read=async (id:string)=>(await sources.modelExtras(['','new',id], ...env)).fast
      await sources.selectModel(['new',iris], ...env)
      expect(await read(iris)).toBe(false)
      await sources.setFast(['',iris,true], ...env)
      expect(await read(iris)).toBe(true)
      await sources.selectModel(['new',elm], ...env)
      expect(await read(elm)).toBeNull()
      await sources.selectModel(['new',iris], ...env)
      expect(await read(iris)).toBe(false)
    })
  })
},60000)

test('Open WebUI settings validate before first send and stay scoped to their account',async()=>{
  await withServers(async ({open})=>withCore(async rpc=>{
    const host:NativeModule={
      available:true, watch(){}, call(){throw Error('No synchronous RPC')},
      async later({method,params}){return {result:await rpc.call(method as string,params as object)}},
    }
    const env=[{} as Store,{} as Storage,host] as const
    const step=await sources.signIn(['openWebUi','Greenhouse',open,'fern@example.test','synthetic-garden'],...env)
    await sources.verify([step.id,'123456',false],...env)
    const owner=(await sources.accounts([],...env)).rows.find(a=>a.active)!.id
    await sources.toggleSetting(['advancedFeaturesEnabled',true],...env)
    await sources.options(['new'],...env)
    const form=await sources.chatForm([owner,'new','elm',null],...env)
    expect(form.entry).toBe('editor')
    const field=(key:string,value:string)=>({...form.fields.find(f=>f.key===key)!,mode:'custom',value})
    const invalid=await sources.saveChatForm([owner,'new','elm',null,[field('temperature','31')],false],...env)
    expect(invalid.errors[0]).toMatchObject({key:'temperature',reason:'outOfRange'})
    expect(invalid.draft).toBeNull()
    const {draft}=await sources.saveChatForm([owner,'new','elm',null,[field('system',''),field('temperature','0')],false],...env)
    expect(JSON.parse(draft!.params)).toEqual({system:'',temperature:0})
    expect(await sources.chatForm([owner,'tree','elm',draft],...env).catch(e=>e.message)).toBe('Draft changed')
    expect(await sources.chatForm(['other','new','elm',draft],...env).catch(e=>e.message)).toBe('Account changed')
    await sources.toggleSetting(['advancedFeaturesEnabled',false],...env)
    const summary=await sources.chatForm([owner,'new','elm',draft],...env)
    expect(summary.entry).toBe('applied')
    expect(summary.applied).toContainEqual({key:'system',value:''})
    expect(summary.fields).toEqual([])
    expect(await sources.saveChatForm([owner,'new','elm',draft,[field('system','Pine')],false],...env).catch(e=>e.message)).toBe('Setting unavailable')
    await sources.toggleSetting(['advancedFeaturesEnabled',true],...env)
    const reset=await sources.saveChatForm([owner,'new','elm',draft,[{...field('temperature',''),mode:'inherit'}],false],...env)
    expect(JSON.parse(reset.draft!.params)).toEqual({system:''})

    expect((await sources.options(['new'],...env)).imageSetting).toBe(true)
    const imageChoice=async ()=>(await sources.preferences([],...env)).imageModel
    const original=await imageChoice()
    expect(original).toBeNull()
    await sources.setImageModel(['','  synthetic/paint  '],...env)
    expect(await imageChoice()).toBe('synthetic/paint')
    expect(await sources.setImageModel(['','synthetic/other'],...env).catch(e=>e.message)).toBe('Image model changed')
    await sources.setImageModel(['synthetic/paint','  '],...env)
    expect(await imageChoice()).toBeNull()
    const actions=await sources.quickSettings([owner],...env)
    expect(actions.offered.some(p=>p.id==='garden')).toBe(true)
    await sources.setQuick([owner,actions,'garden',true],...env)
    const picked=await sources.quickSettings([owner],...env)
    expect(picked.selected).toContain('garden')
    const current=()=>sources.attachmentTarget(['new','elm',''],...env)
    expect((await current()).pills.some(p=>p.targetId==='garden')).toBe(true)
    expect(await sources.setQuick([owner,actions,'web',true],...env).catch(e=>e.message)).toBe('Quick actions changed')
    await sources.setQuick([owner,picked,'',false],...env)
    expect((await current()).pills).toEqual([])
    const override=async ()=>sources.modelPrompt([owner,'elm'],...env)
    expect(await override()).toEqual({account:owner,model:'elm',editable:true,writable:true,value:''})
    expect(await sources.modelPrompt(['other','elm'],...env).catch(e=>e.message)).toBe('Account changed')
    await sources.saveModelPrompt([owner,'elm','','  Maple  '],...env)
    expect((await override()).value).toBe('Maple')
    expect(await sources.saveModelPrompt([owner,'elm','','Fir'],...env).catch(e=>e.message)).toBe('Prompt changed')
    const prompt=await sources.accountPrompt([owner],...env)
    expect(prompt).toEqual({account:owner,value:''})
    await sources.saveAccountPrompt([owner,'','  Meadow  '],...env)
    expect(await sources.saveAccountPrompt([owner,'','Other'],...env).catch(e=>e.message)).toBe('Prompt changed')
    await sources.saveModelPrompt([owner,'elm','Maple',''],...env)
    expect((await override()).value).toBe('')
    const defaults=await sources.accountForm([owner],...env)
    expect(defaults.fields.some(f=>f.key==='system')).toBe(false)
    expect(await sources.saveChatForm([owner,'','',null,[field('system','')],true],...env).catch(e=>e.message)).toBe('Setting unavailable')
    expect(await sources.saveChatForm([owner,'new','elm',draft,[field('temperature','0')],true],...env).catch(e=>e.message)).toBe('Unexpected chat defaults')
    const edit=await sources.saveChatForm([owner,'','',null,[field('temperature','0.5')],true],...env)
    expect(edit).toEqual({draft:null,errors:[]})
    expect((await sources.accountPrompt([owner],...env)).value).toBe('Meadow')
    const temperature=async ()=>(await sources.accountForm([owner],...env)).fields.find(f=>f.key==='temperature')
    expect(await temperature()).toMatchObject({value:'0.5',mode:'custom'})
    await sources.saveAccountPrompt([owner,'Meadow',''],...env)
    expect((await sources.accountPrompt([owner],...env)).value).toBe('')
    expect(await temperature()).toMatchObject({value:'0.5',mode:'custom'})
    await sources.saveChatForm([owner,'','',null,[{...field('temperature',''),mode:'inherit'}],true],...env)
    expect(await temperature()).toMatchObject({mode:'inherit'})
  }))
},60000)
