import type { NativeModule, Result, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call } from './protocol'

type Field = {
  key:string, kind:string, mode?:string, text?:string, choices?:string[],
  allowsCustom?:boolean, error?:string, min?:number, max?:number,
}
type Form = {
  entry?:string, chatId?:string, advanced?:boolean, canEditSystemPrompt?:boolean,
  canEditParameters?:boolean, systemPrompt:Field, parameters?:Field[], otherKept?:boolean,
  applied?:{key:string,value?:string}[], params?:Record<string,unknown>, saved?:boolean, hasErrors?:boolean,
}
type Draft = Result<'setEffort'> | null

// Drafts can contain explicit nulls and settings the current editor cannot
// display. Give the original map back to the core for every patch.
export function draftSettings(account:string, chat:string, model:string, pick:Draft) {
  if (!pick?.params) return {}
  if (chat!=='new' || !account || pick.account!==account || model!==pick.model) throw Error('Draft changed')
  return {chatParams:JSON.parse(pick.params)}
}

function query(account:string,chat:string,modelId:string,pick:Draft) {
  if (!chat || !modelId) throw Error('Missing chat')
  const {chatParams}=draftSettings(account,chat,modelId,pick)
  return chat==='new' ? {modelId,draft:chatParams} : {modelId,chatId:chat}
}

async function read(host:NativeModule | null | undefined,account:string,chat:string,model:string,pick:Draft) {
  await requireAccount(host,account)
  const q=query(account,chat,model,pick)
  const state=await call<Form>(host,'chatSettings.get',q)
  await requireAccount(host,account)
  if ((state.chatId ?? 'new')!==chat) throw Error('Chat changed')
  return state
}

function editable(form:Form,key:string) {
  return form.entry==='editor' && (key==='system' ? form.canEditSystemPrompt : form.canEditParameters)
}

export const chatSettings:Pick<Sources,'chatForm'|'saveChatForm'>={
  chatForm:async ([account,chat,model,pick],_store,_storage,host)=>{
    const empty={entry:'',advanced:false,system:false,parameters:false,other:false,fields:[],applied:[]}
    if (!account || !chat || !model || !host?.available) return empty
    host.watch('settings')
    const form=await read(host,account,chat,model,pick)
    if (form.entry!=='editor' && form.entry!=='applied') return empty
    const fields=[form.systemPrompt,...form.parameters ?? []].filter(f=>editable(form,f.key))
    return {
      entry:form.entry,advanced:!!form.advanced,system:!!form.canEditSystemPrompt,
      parameters:!!form.canEditParameters,other:!!form.otherKept,
      fields:fields.map(f=>({
        key:f.key,kind:f.kind,mode:f.mode ?? 'inherit',value:f.text ?? '',
        choices:f.choices ?? [],custom:!!f.allowsCustom,
      })),
      applied:(form.applied ?? []).map(f=>({key:f.key,value:f.value ?? null})),
    }
  },
  saveChatForm:async ([account,chat,model,pick,edits],_store,_storage,host)=>{
    const queryFields=query(account,chat,model,pick)
    const form=await read(host,account,chat,model,pick)
    const offered=[form.systemPrompt,...form.parameters ?? []]
    const fields=edits.map(({key,mode,value})=>{
      if (!editable(form,key) || !offered.some(f=>f.key===key)) throw Error('Setting unavailable')
      return {key,mode,text:value}
    })
    if (!fields.length) throw Error('No changes')
    // save validates the entire patch, returning field errors without a
    // write. A separate check cannot reserve the state it validated.
    const result=await call<Form>(host,'chatSettings.save',{...queryFields,fields})
    await requireAccount(host,account)
    if ((result.chatId ?? 'new')!==chat) throw Error('Chat changed')
    const errors=[result.systemPrompt,...result.parameters ?? []].filter(f=>f.error).map(f=>({
      key:f.key,reason:f.error!,min:String(f.min ?? 0),max:String(f.max ?? ''),
    }))
    if (!result.saved && !errors.length) throw Error('Settings unavailable')
    const draft=result.saved && chat==='new' ? {account,model,params:JSON.stringify(result.params ?? {})} : null
    return {draft,errors}
  },
}
