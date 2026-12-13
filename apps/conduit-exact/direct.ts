import type { NativeModule, Result, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call, CoreFailure } from './protocol'

type Host = NativeModule | null | undefined
type Profile = Result<'connectionForm'>
type Summary = {
  id:string, name:string, baseUrl:string, kind:string, openWebUi?:boolean, compatible?:boolean,
  enabled?:boolean, apiMode?:string, apiVersion?:string, apiKeyHeader?:boolean, hasApiKey?:boolean,
  manualModelIds?:string[], modelIdPrefix?:string, tags?:string[], tailscaleRouting?:string,
  allowSelfSignedCertificates?:boolean,
}

export type ConnectionList = {
  connections:Summary[], openWebUiAvailable?:boolean, openWebUiLoadFailed?:boolean, openWebUiMovedToTether?:boolean
}

export function accountStore(list:ConnectionList) {
  if (list.openWebUiMovedToTether) return 'tether'
  if (list.openWebUiLoadFailed) return 'failed'
  return list.openWebUiAvailable ? 'available' : 'unavailable'
}

async function profile(host:Host,id:string,owner:string) {
  if (!id && !owner) return undefined
  if (owner) await requireAccount(host,owner)
  const list = await call<ConnectionList>(host,'direct.list')
  if (owner) {
    await requireAccount(host,owner)
    if (accountStore(list)!=='available') throw Error('Account connections unavailable')
  }
  if (!id) return undefined
  const p = list.connections.find(c=>c.id===id)
  if (!p || !!p.openWebUi!==!!owner || p.compatible===false ||
      (p.kind!=='openai' && (owner || p.kind!=='ollama'))) throw Error('Connection unavailable')
  return p
}

function form(owner:string,p?:Summary):Profile {
  return {
    owner, id:p?.id ?? '', enabled:p?.enabled!==false, hasKey:!!p?.hasApiKey,
    fields:{
      kind:p?.kind ?? 'openai', name:p?.name ?? '', endpoint:p?.baseUrl ?? '',
      manual:(p?.manualModelIds ?? []).join('\n'), prefix:p?.modelIdPrefix ?? '',
      tags:(p?.tags ?? []).join(', '), version:p?.apiVersion ?? '',
      header:!!p?.apiKeyHeader, responses:p?.apiMode==='responses',
    },
  }
}

function sameForm(a:Profile,b:Profile) {
  return a.enabled===b.enabled && a.hasKey===b.hasKey && a.id===b.id &&
    (Object.keys(a.fields) as (keyof Profile['fields'])[]).every(k=>a.fields[k]===b.fields[k])
}

function lines(text:string,separator:RegExp) {
  return [...new Set(text.split(separator).map(s=>s.trim()).filter(Boolean))]
}

export const direct:Pick<Sources,'connectionForm'|'saveConnection'|'toggleConnection'|'reloadConnections'|'removeConnection'> = {
  connectionForm: async ([id,owner],_store,_storage,host) => form(owner,await profile(host,id,owner)),
  reloadConnections: async ([owner],_store,_storage,host) => {
    await requireAccount(host,owner)
    await call(host,'direct.reload')
    await requireAccount(host,owner)
    return {id:owner}
  },
  removeConnection: async ([id,owner],_store,_storage,host) => {
    if (!await profile(host,id,owner)) throw Error('Missing connection')
    await call(host,'direct.remove',{id})
    return {id}
  },
  toggleConnection: async ([id,enabled,owner],_store,_storage,host) => {
    if (!await profile(host,id,owner)) throw Error('Missing connection')
    await call(host,'direct.setEnabled',{id,enabled})
    return {id}
  },
  saveConnection: async ([original,fields,key,clearKey],_store,_storage,host) => {
    const {id,owner} = original
    if (owner && (fields.kind!=='openai' || fields.header)) throw Error('Unsupported account provider')
    const previous = await profile(host,id,owner)
    if (!sameForm(original,form(owner,previous))) return {status:'conflict'}
    const openai = fields.kind==='openai'
    const edit = {
      id:id || undefined, openWebUi:!!owner, name:owner ? 'Open WebUI' : fields.name.trim(), kind:fields.kind, baseUrl:fields.endpoint.trim(),
      apiMode:openai && fields.responses ? 'responses' : 'chat',
      apiVersion:openai ? fields.version.trim() || undefined : undefined,
      apiKeyHeader:openai && fields.header, modelIdPrefix:fields.prefix.trim() || undefined,
      tags:previous && fields.tags===original.fields.tags ? previous.tags : lines(fields.tags,/[,\r\n]+/),
      manualModelIds:previous && fields.manual===original.fields.manual ? previous.manualModelIds : lines(fields.manual,/[\r\n]+/),
      enabled:original.enabled, tailscaleRouting:previous?.tailscaleRouting,
      allowSelfSignedCertificates:previous?.allowSelfSignedCertificates,
      apiKey:clearKey ? '' : key.trim() || undefined,
    }
    let saving=false
    try {
      const probe = await call<{reachable:boolean}>(host,'direct.test',edit)
      if (!probe.reachable) return {status:'unreachable'}
      // Discovery can take long enough for another window to edit the profile.
      if (id || owner) {
        const current = await profile(host,id,owner)
        if (!sameForm(original,form(owner,current)) ||
            current?.tailscaleRouting!==previous?.tailscaleRouting ||
            current?.allowSelfSignedCertificates!==previous?.allowSelfSignedCertificates) {
          return {status:'conflict'}
        }
      }
      saving=true
      await call(host,'direct.save',edit)
    } catch (error) {
      if (error instanceof CoreFailure && error.code==='resource.conflict') return {status:'conflict'}
      if (!saving || !owner) throw error
      // A lost reply can still mean an account connection was created.
      try {
        await requireAccount(host,owner)
        await call(host,'direct.reload')
      } catch {
        // Keep the warning even if the reload also lost its connection.
      }
      return {status:'unconfirmed'}
    }
    if (!id && !owner) {
      try {
        await call(host,'direct.setPreferred',{preferred:true})
      } catch {
        // The connection already exists. A retry must not create a duplicate.
        return {status:'preferenceFailed'}
      }
    }
    return {status:'saved'}
  },
}
