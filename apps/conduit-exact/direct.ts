import type { NativeModule, Result, Sources } from './app.contract.d.ts'
import { call, CoreFailure } from './protocol'

type Host = NativeModule | null | undefined
type LocalProfile = Result<'connectionForm'>
type Summary = {
  id:string, name:string, baseUrl:string, kind:string, openWebUi?:boolean, compatible?:boolean,
  enabled?:boolean, apiMode?:string, apiVersion?:string, apiKeyHeader?:boolean, hasApiKey?:boolean,
  manualModelIds?:string[], modelIdPrefix?:string, tags?:string[], tailscaleRouting?:string,
  allowSelfSignedCertificates?:boolean,
}

async function localProfile(host:Host,id:string) {
  if (!id) return undefined
  const list = await call<{connections:Summary[]}>(host,'direct.list')
  const p = list.connections.find(c=>c.id===id)
  if (!p || p.openWebUi || p.compatible===false || !['openai','ollama'].includes(p.kind)) {
    throw Error('Local connection unavailable')
  }
  return p
}

function form(p?:Summary):LocalProfile {
  return {
    id:p?.id ?? '', enabled:p?.enabled!==false, hasKey:!!p?.hasApiKey,
    fields:{
      kind:p?.kind ?? 'openai', name:p?.name ?? '', endpoint:p?.baseUrl ?? '',
      manual:(p?.manualModelIds ?? []).join('\n'), prefix:p?.modelIdPrefix ?? '',
      tags:(p?.tags ?? []).join(', '), version:p?.apiVersion ?? '',
      header:!!p?.apiKeyHeader, responses:p?.apiMode==='responses',
    },
  }
}

function sameForm(a:LocalProfile,b:LocalProfile) {
  return a.enabled===b.enabled && a.hasKey===b.hasKey && a.id===b.id &&
    (Object.keys(a.fields) as (keyof LocalProfile['fields'])[]).every(k=>a.fields[k]===b.fields[k])
}

function lines(text:string,separator:RegExp) {
  return [...new Set(text.split(separator).map(s=>s.trim()).filter(Boolean))]
}

export const direct:Pick<Sources,'connectionForm'|'saveConnection'|'toggleConnection'> = {
  connectionForm: async ([id],_store,_storage,host) => form(await localProfile(host,id)),
  toggleConnection: async ([id,enabled],_store,_storage,host) => {
    if (!await localProfile(host,id)) throw Error('Missing connection')
    await call(host,'direct.setEnabled',{id,enabled})
    return {id}
  },
  saveConnection: async ([original,fields,key,clearKey],_store,_storage,host) => {
    const {id} = original
    const previous = await localProfile(host,id)
    if (!sameForm(original,form(previous))) return {status:'conflict'}
    const openai = fields.kind==='openai'
    const edit = {
      id:id || undefined, name:fields.name.trim(), kind:fields.kind, baseUrl:fields.endpoint.trim(),
      apiMode:openai && fields.responses ? 'responses' : 'chat',
      apiVersion:openai ? fields.version.trim() || undefined : undefined,
      apiKeyHeader:openai && fields.header, modelIdPrefix:fields.prefix.trim() || undefined,
      tags:previous && fields.tags===original.fields.tags ? previous.tags : lines(fields.tags,/[,\r\n]+/),
      manualModelIds:previous && fields.manual===original.fields.manual ? previous.manualModelIds : lines(fields.manual,/[\r\n]+/),
      enabled:original.enabled, tailscaleRouting:previous?.tailscaleRouting,
      allowSelfSignedCertificates:previous?.allowSelfSignedCertificates,
      apiKey:clearKey ? '' : key.trim() || undefined,
    }
    try {
      const probe = await call<{reachable:boolean}>(host,'direct.test',edit)
      if (!probe.reachable) return {status:'unreachable'}
      // Discovery can take long enough for another window to edit the profile.
      if (id) {
        const current = await localProfile(host,id)
        if (!sameForm(original,form(current)) ||
            current?.tailscaleRouting!==previous?.tailscaleRouting ||
            current?.allowSelfSignedCertificates!==previous?.allowSelfSignedCertificates) {
          return {status:'conflict'}
        }
      }
      await call(host,'direct.save',edit)
    } catch (error) {
      if (error instanceof CoreFailure && error.code==='resource.conflict') return {status:'conflict'}
      throw error
    }
    if (!id) {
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
