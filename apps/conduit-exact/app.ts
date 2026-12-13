import { quickActions, quickArgs } from './quick-actions'
import { chatSettings, draftSettings } from './chat-settings'
import { accountStore, type ConnectionList, direct as directSources } from './direct'
import { projects } from './projects'
import { composer } from './composer'
import { sections, type Block } from './blocks'
import { branches } from './branches'
import { history } from './history'
import { folders, requireAccount } from './folders'
import { preferences } from './preferences'
import { notes } from './notes'
import type { Answer, NativeModule, Result, Sources } from './app.contract.d.ts'
import { call, CoreFailure, followChat } from './protocol'
import { attachmentSources, composerTarget } from './attachments'
import { accountSources } from './accounts'

export const grants = 'device.camera cameraChatPurpose\ndevice.photos-add saveChatPhotoPurpose\nfs.write app:/tmp/picked\nfs.read app:/tmp/picked\nfs.read app:/tmp/previews'

type Item = { id: string, name: string }
type ModelList = {
  showImageGenerationModel?:boolean,
  models: (Item & {connection?:string,device?:string,description?:string,pinned?:boolean,ollama?:{profileId:string,remoteModelId:string}})[], selectedId?:string, canPin?:boolean,
  featuredIds?:string[], moreSections?:{label?:string,ids:string[]}[],
}
type ModelOptions = {
  modelId?:string, fastTier?:boolean, draft?:Record<string,unknown>,
  reasoning?:{visible?:boolean, current?:string, options?:string[], allowsCustom?:boolean},
}

type ControlList = {
  modelId?:string,
  controls?:Array<{
    key:string,label?:string,description?:string,value?:string,
    options?:Array<{value:string,label?:string}>,
  }>,
}
type Summary = { id: string, title: string, readOnly: boolean, answering: boolean }
type FooterAction = { id: string, enabled: boolean }
type AnswerInfo = { displayName?: string, canRegenerate: boolean, footerActions: FooterAction[], inlineActionIds?:string[], moreActionIds?:string[] }
type Usage = {
  generationPerSecond?: number, generationTokens?: number, promptPerSecond?: number, promptTokens?: number,
  reasoningTokens?: number, totalTokens?: number, totalSeconds?: number, queueSeconds?: number,
  loadSeconds?: number, contextTokens?: number, contextLength?: number, incomplete?: boolean,
}
type QueuedAnswer = {
  failed: boolean, offline: boolean, error?: string, parentGone: boolean, reasoningEffortRejected: boolean,
}
type Version = {
  id:string, content:string, model?:string, modelName?:string, streaming?:boolean,
  merged?:string, blocks?:Block[], errorCode?:string, usage?:Usage,
  sources?:{label:string,snippet?:string}[],
}
type ComparisonSlot = {index:number, answerIds:string[], model?:string}
type ChatFile = {id?:string, name:string, image?:boolean, dataUrl?:string}

function pictureId(file:ChatFile) {
  return file.image && !file.dataUrl && file.id && /^[a-zA-Z0-9_-]+$/.test(file.id) ? file.id : ''
}

type Message = Version & {
  role: string, hidden?: boolean, answer?: AnswerInfo, queued?: QueuedAnswer,
  rating?:number, questionActions?: string[],
  versions?: Version[], siblingIds?: string[], comparison?: ComparisonSlot[], mergeableIds?:string[],
  serverRows?: {title: string, body: string}[], files?: ChatFile[],
}
type Detail = {
  hasOlder?: boolean
  summary: Summary, messages: Message[], readOnly: boolean,
  abilities: { deleteMessages: boolean, continueResponse: boolean, branch?: boolean, compare?: boolean, stopAnswer?: boolean },
}
type Event = {
  event: string
  runningIds?: string[]
  payload: { chatId: string, messageId: string, targetId?:string, running?:boolean, error?:string, text?: string, partialText?: string, blocks?: Block[] }
}

const events = ['accounts.changed','capabilities.changed','socket.health','notes.changed','settings.changed','chats.changed','models.changed','queue.changed','messages.merge','turn.started','turn.blocks','turn.completed','turn.failed']
const scope = (id: string) => id && id !== 'new' ? { chatId: id } : {}
type DirectOptions = {
  imagesPerRequest?:number, imagesPerRequestChoices?:number[], contextLimitChoices?:number[],
  contextModels?:Array<Item & {connection?:string,limit:number,ollama?:boolean}>,
}
function tokenCount(n:number) {
  return n % 1048576 === 0 ? n/1048576+'M' : n % 1024 === 0 ? n/1024+'K' : n.toLocaleString()
}
type OllamaModels = {
  lifecycle?:boolean, cloud?:boolean,
  models?:Array<Item & {loaded?:boolean,keepAlive?:string,thinking?:string}>,
}

function modelChoices(list: ModelList) {
  const counts = new Map<string,number>()
  for (const {name} of list.models) counts.set(name,(counts.get(name) ?? 0) + 1)
  const models: Item[] = []
  const items = new Map(list.models.map(({id,name,connection,device,description,pinned,ollama}) => {
    const ambiguous = counts.get(name)! > 1
    const detail = connection || device || (ambiguous ? description?.trim() || id : '')
    const subtitle = detail === name ? '' : detail.replace(/\s+/g,' ')
    models.push({id,name:ambiguous && subtitle ? name+' · '+subtitle : name})
    return [id,{id,name,subtitle,pinned:!!pinned,ollama:ollama ?? null}]
  }))
  const {featuredIds = [], moreSections = []} = list
  // A selected hidden model can label the chat without appearing in the picker.
  // The core can also return an unarranged list while settings are unavailable.
  const featured = featuredIds.length || moreSections.length ? featuredIds : [...items.keys()]
  const groups = [{ids:featured,label:''},...moreSections].map(({ids,label},index) => ({
    index,label:label ?? '',items:ids.flatMap(id => items.get(id) ?? []),
  })).filter(group => group.items.length)
  return {models,groups,canPin:!!list.canPin}
}

async function serverChoices(host:NativeModule,account:string,chat:string) {
  await requireAccount(host,account)
  const list = await call<ModelList>(host,'models.list',scope(chat))
  await requireAccount(host,account)
  // The sections leave out hidden saved picks. The core checks each proposed
  // slot's actual destination again before the draft can leave this device.
  const server = new Set(list.models.filter(m=>m.connection == null && !m.id.startsWith('hermes:agent:')).map(m=>m.id))
  return modelChoices(list).groups.flatMap(g=>g.items).filter(m=>server.has(m.id))
}

function mergePreview(body:string) {
  const flat = body.trim().replace(/\s+/g,' ')
  if (flat.length <= 200 || typeof Intl.Segmenter !== 'function') return flat
  let count = 0
  for (const {index} of new Intl.Segmenter().segment(flat)) {
    if (++count > 200) return flat.slice(0,index)+'…'
  }
  return flat
}

function versionInfo(v:Version,index:number) {
  return {
    index,streaming:!!v.streaming,usage:index < 0 ? null : statistics(v.usage),
    sources:index < 0 ? [] : (v.sources ?? []).map((s,i)=>({position:i+1,label:s.label,snippet:s.snippet ?? ''})),
  }
}

function comparison(m:Message,canStop:boolean) {
  if (m.role !== 'assistant' || !m.comparison?.length || m.serverRows?.length) return []
  const indices = new Map(m.versions?.map((v,i)=>[v,i]))
  const byId = new Map(m.versions?.map(v=>[v.id,v]))
  byId.set(m.id,m)
  const seen = new Set<string>()
  const slots = m.comparison.flatMap(slot => {
    const runs = slot.answerIds.flatMap(id=>{
      const v = byId.get(id)
      if (!id || !v || seen.has(id)) return []
      seen.add(id)
      return [v]
    })
    const current = runs.includes(m) ? m : runs.at(-1)
    if (!current) return []
    const name = (current === m && m.answer?.displayName) || current.modelName || current.model || slot.model || ''
    return [{runs,current,name,number:slot.index+1}]
  })
  if (!seen.has(m.id)) return []
  const eligible = new Set(m.mergeableIds)
  return slots.flatMap(({runs,current,name,number}) => {
    const numbered = !name || slots.some(s=>s.number!==number && s.name===name)
    return runs.map((v,i) => {
      const mergeable = v === current && eligible.has(v.id)
      return {
        id:v.id,name,number,numbered,current:v === current,position:i+1,total:runs.length,
        previous:runs[i-1]?.id ?? '',next:runs[i+1]?.id ?? '',
        canStop:v === current && canStop,body:v.content,merged:v.merged ?? '',sections:sections(v.blocks),
        failed:!!v.errorCode,...versionInfo(v,indices.get(v) ?? -1),mergeable,
        preview:mergeable && eligible.size > 2 ? mergePreview(v.content) : '',
      }
    })
  })
}

function versions(m: Message, chat: Detail) {
  if (!m.versions?.length || m.comparison?.length) return []
  const order = new Map(m.siblingIds?.map((id,i) => [id,i]))
  const entries = [...m.versions,m]
  const indices = new Map(m.versions.map((v,i)=>[v,i]))
  // A Direct regeneration may reuse the answer ID. Keep both for reading,
  // but only a distinct sibling can be selected on the server.
  const seen = new Set<string>(), repeated = new Set<string>()
  for (const {id} of entries) {
    if (seen.has(id)) repeated.add(id)
    seen.add(id)
  }
  const branch = !!chat.abilities.branch && !chat.readOnly && !chat.summary.readOnly
  // Only the core's sibling order can drive a question's next/previous
  // controls. Creation time in the branch overview can differ.
  if (m.role === 'user' && (!branch || m.serverRows?.length || m.queued || repeated.size ||
      order.size !== entries.length || m.siblingIds?.length !== entries.length ||
      entries.some(v=>!v.id || !order.has(v.id)))) return []
  const index = (v: Version) => order.get(v.id) ?? order.size
  return entries.sort((a,b) => index(a) - index(b)).map((v,i) => ({
    id:v.id, position:i+1, current:v === m, body:v.content,
    ...versionInfo(v,indices.get(v) ?? -1),
    author:v === m ? m.answer?.displayName || m.modelName || '' : v.modelName || '',
    selectable:branch && v !== m && !!v.id && !v.streaming && !repeated.has(v.id) && order.has(v.id),
  }))
}

function statistics(u?: Usage) {
  if (!u) return null
  const count = (n?: number) => n == null ? '' : String(n)
  const fixed = (n?: number, digits = 1) => n == null ? '' : n.toFixed(digits)
  const percent = u.contextLength && u.contextLength > 0 && u.contextTokens != null
    ? new Intl.NumberFormat(undefined,{style:'percent'}).format(u.contextTokens/u.contextLength) : ''
  return {
    percent, used:count(u.contextTokens), total:count(u.contextLength),
    generationRate:fixed(u.generationPerSecond), generationTokens:count(u.generationTokens),
    promptRate:fixed(u.promptPerSecond), promptTokens:count(u.promptTokens),
    reasoningTokens:count(u.reasoningTokens), totalTokens:count(u.totalTokens),
    totalSeconds:fixed(u.totalSeconds,2), queueSeconds:fixed(u.queueSeconds,3),
    loadSeconds:fixed(u.loadSeconds,2), incomplete:!!u.incomplete,
  }
}

function offeredActions(answer?: AnswerInfo): FooterAction[] {
  if (!answer?.footerActions) return []
  return answer.footerActions.flatMap<FooterAction>(({id,enabled}) => {
    switch (id) {
      case 'copy':
      case 'merge':
      case 'stop-merge':
      case 'usage':
      case 'fork':
      case 'share':
      case 'delete':
        return [{id,enabled}]
      case 'regenerate':
      case 'retry':
      case 'retry-without-effort':
        return [{id,enabled:enabled && answer.canRegenerate}]
      default:
        return []
    }
  })
}

function footer(answer?:AnswerInfo) {
  const actions=offeredActions(answer)
  if (!answer?.inlineActionIds || !answer.moreActionIds) return {actions,inlineCount:null}
  // Position comes only from the layout. Permissions still come from the
  // offered action. A stray id can never introduce a command.
  const remaining=new Map(actions.map(a=>[a.id,a]))
  const take=(ids:string[])=>ids.flatMap(id=>{
    const action=remaining.get(id)
    if (!action) return []
    remaining.delete(id)
    return [action]
  })
  const inline=take(answer.inlineActionIds)
  return {actions:inline.concat(take(answer.moreActionIds)),inlineCount:inline.length}
}

type Feedback = {rating?:number, details?:{score?:number, reason?:string, comment?:string}}

function answering(chat:Detail) {
  return chat.summary.answering || chat.messages.some(m =>
    m.streaming || (m.comparison?.length && m.versions?.some(v=>v.streaming)),
  )
}

// Branch controls are the core's verdict for the user's own saved Open WebUI chat.
function ratingFor(m:Message,chat:Detail) {
  if (!chat.abilities.branch || chat.readOnly || chat.summary.readOnly || m.role !== 'assistant' ||
      !m.answer || !m.id || m.hidden || m.errorCode || m.queued || m.streaming || m.serverRows?.length) return null
  return m.rating === 1 || m.rating === -1 ? m.rating : 0
}

async function ratingTarget(host:NativeModule | null | undefined, account:string, chatId:string, messageId:string) {
  await requireAccount(host,account)
  const {chat}=await call<{chat:Detail|null}>(host,'chats.get',{id:chatId})
  if (!chat || chat.summary.id !== chatId || answering(chat) ||
      !chat.messages.some(m=>m.id === messageId && ratingFor(m,chat) !== null)) throw Error('Answer unavailable')
  await requireAccount(host,account)
}

async function loadPicture(host: NativeModule | null | undefined, account: string, file: string) {
  await requireAccount(host,account)
  const result = await call<{path:string}>(host,'previewImage',{account,file})
  try {
    await requireAccount(host,account)
    if (!/^app:\/tmp\/previews\/view-[a-z0-9-]+\.(png|jpg|gif|webp|bmp)$/i.test(result.path)) throw Error('Invalid preview')
    return result
  } catch (error) {
    await call(host,'closeImage')
    throw error
  }
}

export const sources: Sources = {
  ...chatSettings,
  ...quickActions,
  ...directSources,
  ...accountSources,
  ...preferences,
  ...composer,
  ...notes,
  ...attachmentSources,
  ...history,
  ...folders,
  ...projects,
  ...branches,
  options: async ([id], _store, _storage, host) => {
    if (!host?.available) return {models: [], selected: '', imageSetting:false, accountStore:null, connections: [],groups:[],canPin:false}
    host.watch('models')
    const [list, direct] = await Promise.all([
      call<ModelList>(host, 'models.list', scope(id)),
      call<ConnectionList>(host, 'direct.list'),
    ])
    return {
      imageSetting:list.showImageGenerationModel===true,
      ...modelChoices(list), accountStore:accountStore(direct), connections: direct.connections.map(c=>({
        id:c.id, name:c.name, local:!c.openWebUi, enabled:c.enabled!==false, ollama:c.kind==='ollama' && !c.openWebUi, editable:c.compatible!==false,
      })),
      selected: list.selectedId ?? '',
    }
  },
  directLimits: async ([action,id,value], _store, _storage, host) => {
    const n=Number(value)
    if (action!=='list' && (!Number.isSafeInteger(n) || n<=0)) throw Error('Invalid limit')
    let result: DirectOptions
    if (action==='list') result=await call(host,'direct.options')
    else if (action==='images') result=await call(host,'direct.setImagesPerRequest',{count:n})
    else if (action==='context' && id) result=await call(host,'direct.setContextLimit',{modelId:id,tokens:n})
    else throw Error('Invalid limit action')
    return {
      images:String(result.imagesPerRequest ?? 10),
      imageChoices:(result.imagesPerRequestChoices ?? []).map(n=>({id:String(n),name:String(n)})),
      tokens:(result.contextLimitChoices ?? []).map(n=>({id:String(n),name:tokenCount(n)})),
      models:(result.contextModels ?? []).map(m=>({
        id:m.id,name:m.name,connection:m.connection ?? '',ollama:!!m.ollama,
        value:String(m.limit),label:tokenCount(m.limit),
      })),
    }
  },
  ollamaModels: async ([id,action,model,value], _store, _storage, host) => {
    const methods:Record<string,string>={
      list:'direct.ollamaModels',load:'direct.ollamaLoad',unload:'direct.ollamaUnload',
      keep:'direct.ollamaKeepAlive',thinking:'direct.ollamaThinking',
    }
    if (!id || !Object.hasOwn(methods,action) || (action!=='list' && !model)) throw Error('Invalid model action')
    const params = action==='list' ? {id} : (action==='keep' || action==='thinking') && value
      ? {id,model,value} : {id,model}
    try {
      const reply = await call<OllamaModels>(host,methods[action],params)
      return {
        invalid:false,lifecycle:!!reply.lifecycle,cloud:!!reply.cloud,
        models:(reply.models ?? []).map(m=>({
          id:m.id,name:m.name,loaded:m.loaded ?? null,keepAlive:m.keepAlive ?? '',thinking:m.thinking ?? '',
        })),
      }
    } catch (error) {
      if (action==='keep' && error instanceof CoreFailure && error.code==='rpc.invalidParams') {
        return {invalid:true,lifecycle:false,cloud:false,models:[]}
      }
      throw error
    }
  },
  promptChoices: async ([account], _store, _storage, host) => {
    if (!account || !host?.available) return []
    host.watch('models')
    return serverChoices(host,account,'new')
  },
  comparisonOptions: async ([account,chat], _store, _storage, host) => {
    if (!host?.available || !account || !chat) return []
    host.watch('models')
    return serverChoices(host,account,chat)
  },
  compareMessage: async ([account,chat,selected,text,fileIds,folderId,first,second,project,effort,pills], store, storage, host) => {
    if (!host?.available || !chat || !selected || !text.trim() || (chat !== 'new' && folderId)) {
      throw Error('Invalid comparison draft')
    }
    const choices = await serverChoices(host,account,chat)
    const names = new Map(choices.map(m=>[m.id,m.name]))
    const refused = (reason:string, models:string[]=[]) => ({
      id:'',reason,first:names.get(models[0]) ?? models[0] ?? '',second:names.get(models[1]) ?? models[1] ?? '',
    })
    const compareModels = [first,second]
    const missing = compareModels.filter(id=>!id || !names.has(id))
    if (missing.length) return refused('modelUnavailable',missing)
    const targets = await Promise.all([...new Set([selected,first,second])].map(id=>composerTarget(host,chat,id,folderId)))
    if (fileIds.length && targets.some(t=>t.id !== 'openWebUi')) return refused('unavailable')
    if (project) {
      // A saved pair can run with Advanced off. A change in either slot
      // needs a fresh choice before sending a draft to different models.
      if (!folderId || selected !== first || targets.some(t=>t.backend !== 'openWebUi')) return refused('unavailable')
      const draft = await projects.projectDefault([account,folderId],store,storage,host)
      if (draft.id !== first || draft.second !== second) return refused('unavailable')
    } else if (targets.some(t=>!t.compare)) return refused('unavailable')
    await requireAccount(host,account)
    try {
      const result = await call<{chatId:string}>(host,'turns.send',{
        ...scope(chat),text,fileIds,folderId:folderId || undefined,compareModels,
        ...quickArgs(pills,targets[0]),
        ...draftSettings(account,chat,selected,effort),
      })
      return {id:result.chatId,reason:'',first:'',second:''}
    } catch (e) {
      if (!(e instanceof CoreFailure) || !e.reason) throw e
      return refused(e.reason === 'settingsConflict' ? e.source || 'settingsConflict' : e.reason,e.models)
    }
  },
  earlierMessages: async ([id], _store, _storage, host) => {
    // The core merges pages, cursor resets and in-flight turns into chats.get.
    await call(host,'chats.loadOlder',{id})
    return {id}
  },
  readRating: async ([account,chatId,messageId],_store,_storage,host) => {
    await ratingTarget(host,account,chatId,messageId)
    const {rating,details}=await call<Feedback>(host,'turns.feedback',{chatId,messageId})
    await requireAccount(host,account)
    return {rating:rating ?? 0,score:details?.score ?? 0,reason:details?.reason ?? '',comment:details?.comment ?? ''}
  },
  writeRating: async ([account,chatId,messageId,rating,score,reason,comment],_store,_storage,host) => {
    await ratingTarget(host,account,chatId,messageId)
    if (rating === 0) {
      await call(host,'turns.unrate',{chatId,messageId})
    } else {
      const details={score:score || undefined,reason:reason || undefined,comment:comment.trim() || undefined}
      await call(host,'turns.rate',{chatId,messageId,rating,details})
    }
    return {id:messageId}
  },
  savedImage: async ([account,id,message,file], _store, _storage, host) => {
    await requireAccount(host,account)
    const { chat } = await call<{chat: Detail | null}>(host,'chats.get',{id})
    const row = chat?.messages.find(m => m.id === message && !m.hidden)
    if (!file || !row?.files?.some(f => pictureId(f) === file)) throw Error('Picture unavailable')
    return loadPicture(host,account,file)
  },
  draftImage: async ([file], _store, _storage, host) => {
    if (file.target !== 'openWebUi' || file.preview || !file.owner || !pictureId(file)) {
      throw Error('Picture unavailable')
    }
    return loadPicture(host,file.owner,file.id)
  },
  closeImage: async (_, _store, _storage, host) => {
    await call(host,'closeImage')
    return {id:''}
  },
  transcript: async ([id], _store, _storage, host) => {
    const empty = { title: '', rows: [], hasOlder: false, branchable: false, deletable: false, continuable: false, comparable:false, streaming: false, readOnly: false, error: false }
    if (!host?.available) return empty
    host.watch('thread')
    const { chatId } = scope(id)
    // A synced turn can reach storage after its completion event.
    if (chatId) {
      host.watch('history')
      host.watch('models')
      host.watch('settings')
    }
    await followChat(host,events,chatId)
    if (!chatId) return empty
    const { chat } = await call<{chat: Detail | null}>(host, 'chats.get', { id })
    if (!chat) throw Error('Missing chat')
    const visible = chat.messages.filter(m => !m.hidden)
    const last = visible.at(-1)
    const readOnly = chat.readOnly || chat.summary.readOnly
    const streaming = answering(chat)
    const suggestions = !readOnly && !streaming && last?.role === 'assistant' && !last.queued && !last.serverRows?.length
      ? last.blocks?.find(b => b.kind === 'followUps')?.followUps ?? [] : []
    return {
      title: chat.summary.title,
      hasOlder: !!chat.hasOlder,
      readOnly, streaming,
      branchable: !!chat.abilities.branch,
      comparable: !!chat.abilities.compare,
      deletable: chat.abilities.deleteMessages,
      continuable: chat.abilities.continueResponse,
      error: false,
      rows: visible.map(m => {
        const report = !!m.serverRows?.length
        const assistant = !report && m.role === 'assistant'
        const tabs = comparison(m,!readOnly && !!chat.abilities.stopAnswer)
        return {
          suggestions: m === last ? suggestions.map((name,i) => ({id:String(i),name})) : [],
          sections: assistant && !tabs.length ? sections(m.blocks) : [],
          comparison: tabs,
          id: m.id, report, mine: !report && m.role === 'user',
          author: assistant ? m.answer?.displayName || m.modelName || '' : '',
          usage: assistant ? statistics(m.usage) : null,
          versions: (assistant || m.role === 'user') && !m.queued ? versions(m,chat) : [],
          ...assistant ? footer(m.answer) : {inlineCount:null,actions: !report && m.role === 'user'
            ? (m.questionActions ?? []).filter(id => ['edit','copy','delete'].includes(id)).map(id => ({id,enabled:true}))
            : []},
          rating: ratingFor(m,chat),
          editable: assistant && !!m.answer && !!chat.abilities.branch && !chat.readOnly && !chat.summary.readOnly &&
            !m.queued && !m.errorCode && !m.streaming && !m.comparison?.length && !!m.id,
          queued: assistant && m.queued ? {
            failed: !!m.queued.failed, offline: !!m.queued.offline, error: m.queued.error ?? '',
            parentGone: !!m.queued.parentGone, reasoningEffortRejected: !!m.queued.reasoningEffortRejected,
          } : null,
          files: (m.files ?? []).map((file,i) => ({id:String(i), name:file.name, picture:pictureId(file)})),
          body: report ? m.serverRows!.map(r => [r.title,r.body].filter(Boolean).join('\n')).join('\n\n') : m.content,
        }
      }),
    }
  },
  live: async ([id,messageId], _store, _storage, host) => {
    host?.watch('answer')
    const empty = { id: '', body: '', sections: [], runningIds:[], streaming: false, error: false, mergeId:'', mergeError:'' }
    if (!host?.available || !scope(id).chatId) return empty
    const event = await call<Event | null>(host, 'latest',{messageId})
    if (event?.payload.chatId !== id) return empty
    if (event.event === 'messages.merge') {
      const {targetId,running,text,error} = event.payload
      return {...empty,mergeId:targetId ?? '',mergeError:error ?? '',body:running === false ? '' : text ?? ''}
    }
    return {
      ...empty,
      runningIds:event.runningIds ?? [],
      id: event.payload.messageId, body: event.payload.text ?? event.payload.partialText ?? '',
      sections: sections(event.payload.blocks),
      streaming: event.event === 'turn.blocks' || event.event === 'turn.delta', error: event.event === 'turn.failed',
    }
  },
  versionText: async ([chatId,id,v,action], _store, _storage, host) => {
    // The copy RPC takes a storage index. Branches can reorder while the
    // request is in flight, and Direct can reuse an ID for later runs.
    const verify = async () => {
      const {chat} = await call<{chat:Detail|null}>(host,'chats.get',{id:chatId})
      const row = chat?.messages.find(m=>m.id === id && !m.hidden && m.role === 'assistant')
      const version = row?.versions?.[v.index]
      if (!version || version.id !== v.id || version.content !== v.body || version.streaming ||
          (action !== 'copy' && action !== 'share') ||
          !row?.answer?.footerActions.some(a=>a.id === action && a.enabled)) throw Error('Answer unavailable')
    }
    await verify()
    const result = await call<{text:string}>(host,'messages.copyText',{chatId,messageIds:[id],version:v.index})
    await verify()
    return result
  },
  messageText: async ([chatId,id], _store, _storage, host) =>
    call<{text:string}>(host, 'messages.copyText', {chatId, messageIds:[id]}),
  answerText: async ([chatId,messageId], _store, _storage, host) => {
    const {text} = await call<{text:string|null}>(host,'messages.answerText',{chatId,messageId})
    return {text:text ?? '',available:text != null}
  },
  revise: async ([chatId,messageId,text,question,model,asCopy], _store, _storage, host) => {
    if (question) {
      if (!model || asCopy) throw Error('A model is required to resend a question')
      const result = await call<{chatId:string}>(host,'turns.edit',{chatId,messageId,text,model})
      return {id:result.chatId}
    }
    const {chat} = await call<{chat:Detail|null}>(host,'messages.editAnswer',{chatId,messageId,text,asCopy})
    if (!chat) throw Error('Conversation no longer available')
    return {id:chat.summary.id}
  },
  forkChat: async ([chatId,messageId], _store, _storage, host) => {
    const fork = await call<{chatId:string}>(host,'chats.fork',{chatId,messageId})
    return {id:fork.chatId}
  },
  useQuestion: async ([account,chatId,id,other], store, storage, host) => {
    await requireAccount(host,account)
    const {chat} = await call<{chat:Detail|null}>(host,'chats.get',{id:chatId})
    const question = chat?.messages.find(m=>!m.hidden && m.role === 'user' && m.id === id)
    if (!chat || !question || chat.summary.answering ||
        !versions(question,chat).some(v=>v.id === other && v.selectable)) throw Error('Question changed')
    await requireAccount(host,account)
    return sources.useVersion([chatId,id,other],store,storage,host)
  },
  useVersion: async ([chatId,alternativeTo,messageId], _store, _storage, host) => {
    const {chat} = await call<{chat:Detail|null}>(host,'chats.setCurrent',{chatId,messageId,...(alternativeTo ? {alternativeTo} : {})})
    if (!chat) throw Error('Conversation no longer available')
    return {id:chat.summary.id}
  },
  recoverAnswer: async ([chatId,messageId,action], _store, _storage, host) => {
    if (action === 'remove') {
      await call(host,'turns.removeQueued',{chatId,messageId})
      return {id:chatId,effortCleared:true}
    }
    if (action !== 'retry' && action !== 'retry-without-effort') throw Error('Unknown queued action')
    const result = await call<{effortCleared:boolean}>(host,'turns.retryQueued',{
      chatId,messageId,withoutReasoningEffort:action === 'retry-without-effort',
    })
    return {id:chatId,effortCleared:result.effortCleared}
  },
  deleteMessages: async ([chatId,id,dryRun], _store, _storage, host) => {
    const {count} = await call<{count:number}>(host, 'messages.delete', {chatId, messageIds:[id], dryRun})
    return {count}
  },
  mergeSelected: async ([account,chatId,messageId,chosen], _store, _storage, host) => {
    await requireAccount(host,account)
    const {chat} = await call<{chat:Detail|null}>(host,'chats.get',{id:chatId})
    const row = chat?.messages.find(m=>m.id === messageId && !m.hidden && m.role === 'assistant')
    const eligible = row?.mergeableIds ?? []
    const sourceIds = eligible.filter(id=>chosen.includes(id))
    // Empty sourceIds tells the core to merge everything. Never broaden a
    // selection if a new generation replaced one of the chosen answers.
    if (!chat || chat.readOnly || chat.summary.readOnly || chat.summary.answering ||
        !row?.answer?.footerActions.some(a=>a.id === 'merge' && a.enabled) ||
        !eligible.includes(messageId) || sourceIds.length < 2 || sourceIds.length !== chosen.length ||
        new Set(sourceIds).size !== chosen.length) throw Error('Merge selection changed')
    await requireAccount(host,account)
    await call(host,'turns.merge',{chatId,messageId,targetId:messageId,sourceIds})
    return {id:chatId}
  },
  restartTurn: async ([chatId,messageId,action], _store, _storage, host) => {
    if (action === 'stop-merge') {
      await call(host,'turns.merge',{chatId,messageId,targetId:messageId,stop:true})
    } else if (action === 'continue') {
      await call(host,'turns.continue',{chatId,messageId})
    } else if (['regenerate','retry','retry-without-effort'].includes(action)) {
      await call(host,'turns.regenerate',{chatId,messageId,withoutReasoningEffort:action === 'retry-without-effort'})
    } else {
      throw Error('Unknown answer action')
    }
    return {id:chatId}
  },
  // Exact owns its tray. The protocol's openChat followUp flag is for
  // hosts sharing the Flutter composer, where the core owns the tray.
  sendSuggestion: async ([id,model,text,account,pills], store, storage, host) =>
    sources.sendMessage([id,model,text,[],false,'',account,null,pills],store,storage,host),
  sendMessage: async ([id,model,text,fileIds,temporary,folderId,account,effort,pills], _store, _storage, host) => {
    let actions={}
    if (pills?.length || folderId || (account && fileIds.length)) {
      if (!host?.available || (folderId && (id !== 'new' || temporary))) throw Error('Invalid folder draft')
      await requireAccount(host,account)
      const target = await composerTarget(host,id,model,folderId)
      actions=quickArgs(pills,target)
      if (target.backend !== 'openWebUi') throw Error('Folder model unavailable')
      if (fileIds.length && !target.id) throw Error('Attachment destination changed')
      await requireAccount(host,account)
    }
    const owner=account || effort?.account || ''
    const settings=draftSettings(owner,id,model,effort)
    if (settings.chatParams) await requireAccount(host,owner)
    const accepted = await call<{chatId:string}>(host, 'turns.send', {
      ...scope(id), model, text, fileIds, temporary, folderId:folderId || undefined,
      ...settings,...actions,
    })
    return { id: accepted.chatId }
  },
  stopResponse: async ([chatId,messageId], _store, _storage, host) => {
    if (!scope(chatId).chatId || !messageId) throw Error('Missing response')
    const result = await call<{stopped:boolean}>(host,'turns.stop',{chatId,messageId})
    return {id:result.stopped ? messageId : ''}
  },
  stopMessage: async ([id], _store, _storage, host) => {
    await call(host, 'turns.stop', { chatId: id })
    return { id }
  },
  selectModel: async ([chat,id], _store, _storage, host) => {
    await call(host, 'models.select', { ...scope(chat), id })
    return { id }
  },
  modelExtras: async ([account,chat,modelId],_store,_storage,host) => {
    const empty={efforts:[],current:'',custom:false,fast:null}
    if (!host?.available || !modelId || !chat) return empty
    host.watch('models')
    if (account) await requireAccount(host,account)
    const data=await call<ModelOptions>(host,'models.options',{...scope(chat),modelId})
    if (account) await requireAccount(host,account)
    if (data.modelId!==modelId) return empty
    const r=data.reasoning
    return {
      efforts:r?.visible ? r.options ?? [] : [], current:r?.current ?? 'automatic',
      custom:!!(r?.visible && r.allowsCustom),fast:data.fastTier ?? null,
    }
  },
  setEffort: async ([account,chat,modelId,effort,pick],_store,_storage,host) => {
    if (!chat || !modelId || !effort.trim()) throw Error('No effort selected')
    if (account) await requireAccount(host,account)
    const data=await call<ModelOptions>(host,'models.setReasoningEffort',{...scope(chat),modelId,effort:effort.trim(),draft:draftSettings(account,chat,modelId,pick).chatParams})
    if (account) await requireAccount(host,account)
    if (data.modelId!==modelId) throw Error('Model changed')
    const params=account && chat==='new' && data.draft ? JSON.stringify(data.draft) : ''
    return {model:modelId,account,params}
  },
  setFast: async ([account,modelId,on],_store,_storage,host) => {
    if (!modelId) throw Error('No selected model')
    if (account) await requireAccount(host,account)
    const data=await call<ModelOptions>(host,'models.setFastTier',{modelId,on})
    if (account) await requireAccount(host,account)
    if (data.modelId!==modelId || data.fastTier!==on) throw Error('Tier unchanged')
    return {id:modelId}
  },
  modelControls: async ([account,chat,modelId],_store,_storage,host) => {
    if (!host?.available || !account || !chat || !modelId) return []
    host.watch('models')
    await requireAccount(host,account)
    const list=await call<ControlList>(host,'models.controls',{...scope(chat),modelId})
    await requireAccount(host,account)
    if (list.modelId!==modelId) throw Error('Model unavailable')
    return (list.controls ?? []).map(c=>({
      key:c.key, name:c.label || c.key, detail:c.description ?? '', value:c.value ?? '',
      choices:(c.options ?? []).map(o=>({id:o.value,name:o.label || o.value})),
    })).filter(c=>c.choices.length)
  },
  setModelControl: async ([account,chat,modelId,key,value],_store,_storage,host) => {
    if (!chat || !modelId || !key) throw Error('Missing control')
    await requireAccount(host,account)
    const result=await call<ControlList>(host,'models.setControl',{
      ...scope(chat),modelId,key,...(value ? {value} : {}),
    })
    await requireAccount(host,account)
    if (result.modelId!==modelId) throw Error('Model changed')
    return {id:modelId}
  },
  pinModel: async ([chat,id,pinned], _store, _storage, host) => {
    await call(host,'models.setPinned',{...scope(chat),id,pinned})
    return {id}
  },
}
export const answer: Answer = (source, args, store, storage, host) =>
  sources[source](args, store, storage, host)
