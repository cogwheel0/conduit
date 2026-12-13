import type { Result, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call } from './protocol'

type ProjectItem = Result<'projectLookup'>['items'][number]
type Item = {id:string,name:string}
type Overview = {
  folderId:string,
  participantsAvailable?:boolean, participants?:(Item & {count?:number,you?:boolean})[],
  tagsAvailable?:boolean, tags?:(Item & {count?:number})[],
  automationsAvailable?:boolean, automations?:(Item & {
    userName?:string, active?:boolean, lastRunAt?:number, lastRunStatus?:string, nextRunAt?:number
  })[],
}
type Settings = Item & {
  icon?:string, systemPrompt:string, modelIds:string[],
  knowledge:(Item & {type:string,missing:boolean})[],
  canRename:boolean, canWrite:boolean, canEditSystemPrompt:boolean,
  iconChoices:{alias:string,emoji:string}[], modelChoices:Item[],
}

function item(type:string,id:string,name:string,missing=false):ProjectItem {
  return {type,id,key:type+':'+id,name:name || id,missing}
}

function changed(before:ProjectItem[],after:ProjectItem[]) {
  return before.length !== after.length || before.some((m,i)=>m.key !== after[i].key)
}

function runTime(ms?:number) {
  if (ms == null || !Number.isFinite(new Date(ms).getTime())) return ''
  return new Intl.DateTimeFormat(undefined,{dateStyle:'medium',timeStyle:'short'}).format(ms)
}

export const projects:Pick<Sources,'readProject'|'projectOverview'|'saveProject'|'projectDefault'|'projectLookup'> = {
  projectOverview: async ([account,folderId], _store, _storage, host) => {
    if (!account || !folderId) return {people:[],tags:[],tasks:[]}
    await requireAccount(host,account)
    const o = await call<Overview>(host,'folders.overview',{folderId})
    await requireAccount(host,account)
    if (o.folderId !== folderId) throw Error('Folder changed')
    return {
      people: o.participantsAvailable ? (o.participants ?? []).map(p=>({
        id:p.id,name:p.name,count:p.count ?? 0,you:!!p.you,
      })) : [],
      tags: o.tagsAvailable ? (o.tags ?? []).map(t=>({id:t.id,name:t.name,count:t.count ?? 0})) : [],
      tasks: o.automationsAvailable ? (o.automations ?? []).map(a=>({
        id:a.id,name:a.name,owner:a.userName ?? '',active:a.active !== false,
        failed:a.lastRunStatus === 'error' || a.lastRunStatus === 'failed',
        last:runTime(a.lastRunAt), next:runTime(a.nextRunAt),
      })) : [],
    }
  },
  readProject: async ([account,folderId], _store, _storage, host) => {
    await requireAccount(host,account)
    const p = await call<Settings>(host,'folders.get',{folderId})
    await requireAccount(host,account)
    if (p.id !== folderId) throw Error('Folder changed')
    const names = new Map(p.modelChoices.map(m=>[m.id,m.name]))
    return {
      account,id:p.id,name:p.name,icon:p.icon ?? '',prompt:p.systemPrompt,
      canRename:p.canRename,canWrite:p.canWrite,canEditPrompt:p.canEditSystemPrompt,
      icons:p.iconChoices, choices:p.modelChoices.map(m=>item('model',m.id,m.name)),
      models:p.modelIds.map(id=>item('model',id,names.get(id) ?? id,!names.has(id))),
      knowledge:p.knowledge.map(k=>item(k.type,k.id,k.name,k.missing)),
    }
  },
  saveProject: async ([base,icon,prompt,models,knowledge], _store, _storage, host) => {
    const fields:Record<string,unknown> = {}
    if (icon !== base.icon) {
      if (!base.canRename) throw Error('Owner required')
      fields.icon = icon
    }
    if (prompt.trim() !== base.prompt.trim()) {
      if (!base.canEditPrompt) throw Error('Prompt access required')
      fields.systemPrompt = prompt.trim()
    }
    if (changed(base.models,models)) fields.modelIds = models.map(m=>m.id)
    if (changed(base.knowledge,knowledge)) fields.knowledge = knowledge.map(({type,id,name})=>({type,id,name}))
    if (!base.canWrite && ('modelIds' in fields || 'knowledge' in fields || 'systemPrompt' in fields)) {
      throw Error('Read-only folder')
    }
    await requireAccount(host,base.account)
    if (Object.keys(fields).length) await call(host,'folders.update',{id:base.id,...fields})
    await requireAccount(host,base.account)
    return {id:base.id}
  },
  projectDefault: async ([account,folderId], _store, _storage, host) => {
    if (!folderId) return {id:'',second:'',missing:false,comparisonFallback:false}
    await requireAccount(host,account)
    const result = await call<{
      folderId:string,modelIds:string[],missing?:boolean,compare?:boolean,comparisonFallback?:boolean
    }>(host,'folders.draftModel',{folderId})
    await requireAccount(host,account)
    if (result.folderId !== folderId) throw Error('Folder changed')
    const [id='',other=''] = result.modelIds
    if (result.compare && (result.modelIds.length !== 2 || !id || !other)) throw Error('Incomplete folder comparison')
    return {id,second:result.compare ? other : '',missing:!!result.missing,comparisonFallback:!!result.comparisonFallback}
  },
  projectLookup: async ([account,type,query,page], _store, _storage, host) => {
    if (!type) return {items:[],total:0}
    await requireAccount(host,account)
    let rows:ProjectItem[]
    let total:number|undefined
    if (type === 'note') {
      const {notes} = await call<{notes:{id:string,title:string}[]}>(host,'notes.list',{query})
      rows = notes.map(n=>item(type,n.id,n.title))
    } else {
      if (type !== 'collection' && type !== 'file') throw Error('Unknown knowledge kind')
      const result = await call<{items:Item[],total?:number}>(
        host, type === 'file' ? 'files.list' : 'composer.knowledge',
        type === 'file' ? {query} : {query,page},
      )
      total = result.total
      rows = result.items.map(m=>item(type,m.id,m.name))
    }
    await requireAccount(host,account)
    const seen = new Set<string>()
    const items = rows.filter(row=>!seen.has(row.key) && seen.add(row.key))
    return {items,total:total ?? items.length}
  },
}
