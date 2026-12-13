import type { NativeModule, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call } from './protocol'

type Host = NativeModule | null | undefined
type Option = { id:string, kind:string, name?:string, targetId?:string }
type Quick = Required<Option> & {on:boolean}

export function buttons(offered:Option[]=[],defaults:string[]=[]):Quick[] {
  const seen=new Set<string>()
  return offered.flatMap(({id,kind,name='',targetId=''})=>{
    if (!id || seen.has(id)) return []
    if (kind!=='web' && kind!=='image' && !((kind==='tool' || kind==='filter') && targetId && name)) return []
    seen.add(id)
    return [{id,kind,name,targetId,on:kind==='filter' && defaults.includes(targetId)}]
  })
}

async function read(host:Host,account:string) {
  await requireAccount(host,account)
  const [settings,catalog]=await Promise.all([
    call<{quickPills?:string[]}>(host,'settings.get'),
    call<{options?:Option[]}>(host,'settings.quickPills'),
  ])
  await requireAccount(host,account)
  return {selected:settings.quickPills ?? [],offered:buttons(catalog.options)}
}

export const quickActions:Pick<Sources,'quickSettings'|'setQuick'>={
  quickSettings:async ([account],_store,_storage,host)=>{
    if (!host?.available || !account) return {selected:[],offered:[]}
    host.watch('settings')
    host.watch('models')
    return read(host,account)
  },
  setQuick:async ([account,prior,id,on],_store,_storage,host)=>{
    const current=await read(host,account)
    if (JSON.stringify(prior.selected)!==JSON.stringify(current.selected) ||
        (id ? !current.offered.some(p=>p.id===id) : on)) throw Error('Quick actions changed')
    const selected=id ? current.selected.filter(key=>key!==id) : []
    if (on) selected.push(id)
    const saved=await call<{quickPills?:string[]}>(host,'settings.set',{quickPills:selected})
    await requireAccount(host,account)
    if (JSON.stringify(saved.quickPills ?? [])!==JSON.stringify(selected)) throw Error('Quick actions changed')
    return {id:account}
  },
}

// A filter without a shortcut still starts with the model's own default.
export function quickArgs(picks:Quick[] | undefined, target:{pills:Quick[],filterDefaults:string[],backend:string}) {
  if (!picks?.length) return {}
  const filterIds=new Set(target.filterDefaults)
  const toolIds=new Set<string>()
  let webSearch=false,imageGeneration=false
  for (const pick of picks) {
    const offered=target.pills.find(p=>p.id===pick.id)
    if (target.backend!=='openWebUi' || !offered || offered.kind!==pick.kind || offered.targetId!==pick.targetId) {
      throw Error('Quick actions changed')
    }
    switch (offered.kind) {
      case 'web': webSearch=pick.on; break
      case 'image': imageGeneration=pick.on; break
      case 'tool': if (pick.on) toolIds.add(offered.targetId); break
      case 'filter':
        if (pick.on) filterIds.add(offered.targetId)
        else filterIds.delete(offered.targetId)
    }
  }
  return {webSearch,imageGeneration,toolIds:[...toolIds],filterIds:[...filterIds]}
}
