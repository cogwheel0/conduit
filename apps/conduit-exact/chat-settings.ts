import type { NativeModule, Result, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call } from './protocol'

type Field = {
  key:string, kind:string, mode?:string, text?:string, choices?:string[],
  allowsCustom?:boolean, error?:string, min?:number, max?:number,
}
type Form = {
  accountDefaults?:boolean, entry?:string, chatId?:string, advanced?:boolean, canEditSystemPrompt?:boolean,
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

function query(account:string,chat:string,modelId:string,pick:Draft,defaults:boolean) {
  if (defaults) {
    if (chat || modelId || pick) throw Error('Unexpected chat defaults')
    return {accountDefaults:true}
  }
  if (!chat || !modelId) throw Error('Missing chat')
  const {chatParams}=draftSettings(account,chat,modelId,pick)
  return chat==='new' ? {modelId,draft:chatParams} : {modelId,chatId:chat}
}

async function read(host:NativeModule | null | undefined,account:string,chat:string,model:string,pick:Draft,defaults:boolean) {
  await requireAccount(host,account)
  const q=query(account,chat,model,pick,defaults)
  const state=await call<Form>(host,'chatSettings.get',q)
  await requireAccount(host,account)
  if (!!state.accountDefaults!==defaults || (state.chatId ?? (defaults ? '' : 'new'))!==chat) throw Error('Chat changed')
  return state
}

function editable(form:Form,key:string) {
  return form.entry==='editor' && (key==='system' ? form.canEditSystemPrompt : form.canEditParameters)
}

const empty={entry:'',advanced:false,system:false,parameters:false,other:false,fields:[],applied:[]}

function present(form:Form) {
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
}

async function readPrompt(host:NativeModule | null | undefined,account:string) {
  await requireAccount(host,account)
  const result=await call<{available?:boolean,systemPrompt?:string}>(host,'settings.getAccount')
  await requireAccount(host,account)
  if (!result.available) throw Error('Prompt unavailable')
  return {account,value:result.systemPrompt ?? ''}
}

type ModelPrompt = {modelId:string, editable?:boolean, writable?:boolean, prompt?:string}

async function readModelPrompt(host:NativeModule | null | undefined,account:string,model:string) {
  if (!model) throw Error('Missing model')
  await requireAccount(host,account)
  const record=await call<ModelPrompt>(host,'settings.modelPrompt',{modelId:model})
  await requireAccount(host,account)
  if (record.modelId!==model) throw Error('Model changed')
  return {
    account,model,editable:!!record.editable,writable:!!record.editable && !!record.writable,
    value:record.prompt ?? '',
  }
}

export const chatSettings:Pick<Sources,'chatForm'|'accountForm'|'saveChatForm'|'accountPrompt'|
  'saveAccountPrompt'|'modelPrompt'|'saveModelPrompt'>={
  modelPrompt:async ([account,model],_store,_storage,host)=>readModelPrompt(host,account,model),
  saveModelPrompt:async ([account,model,original,text],_store,_storage,host)=>{
    const current=await readModelPrompt(host,account,model)
    if (!current.writable || current.value!==original) throw Error('Prompt changed')
    const prompt=text.trim()
    const result=await call<ModelPrompt>(host,'settings.setModelPrompt',{modelId:model,prompt})
    await requireAccount(host,account)
    if (result.modelId!==model || !result.editable || (result.prompt ?? '')!==prompt) {
      throw Error('Prompt not confirmed')
    }
    return {id:model}
  },
  accountPrompt:async ([account],_store,_storage,host)=>readPrompt(host,account),
  saveAccountPrompt:async ([account,original,text],_store,_storage,host)=>{
    const current=await readPrompt(host,account)
    if (current.value!==original) throw Error('Prompt changed')
    const systemPrompt=text.trim()
    const result=await call<{available?:boolean,systemPrompt?:string}>(host,'settings.setAccount',{systemPrompt})
    await requireAccount(host,account)
    if (!result.available || (result.systemPrompt ?? '')!==systemPrompt) throw Error('Prompt not confirmed')
    return {id:account}
  },
  accountForm:async ([account],_store,_storage,host)=>present(await read(host,account,'','',null,true)),
  chatForm:async ([account,chat,model,pick],_store,_storage,host)=>{
    if (!account || !chat || !model || !host?.available) return empty
    host.watch('settings')
    return present(await read(host,account,chat,model,pick,false))
  },
  saveChatForm:async ([account,chat,model,pick,edits,defaults],_store,_storage,host)=>{
    const queryFields=query(account,chat,model,pick,defaults)
    const form=await read(host,account,chat,model,pick,defaults)
    const offered=[form.systemPrompt,...form.parameters ?? []]
    const fields=edits.map(({key,mode,value})=>{
      if ((defaults && (key==='system' || mode==='modelDefault')) || !editable(form,key) || !offered.some(f=>f.key===key)) throw Error('Setting unavailable')
      return {key,mode,text:value}
    })
    if (!fields.length) throw Error('No changes')
    // save validates the entire patch, returning field errors without a
    // write. A separate check cannot reserve the state it validated.
    const result=await call<Form>(host,'chatSettings.save',{...queryFields,fields})
    await requireAccount(host,account)
    if (!!result.accountDefaults!==defaults || (result.chatId ?? (defaults ? '' : 'new'))!==chat) throw Error('Chat changed')
    const errors=[result.systemPrompt,...result.parameters ?? []].filter(f=>f.error).map(f=>({
      key:f.key,reason:f.error!,min:String(f.min ?? 0),max:String(f.max ?? ''),
    }))
    if (!result.saved && !errors.length) throw Error('Settings unavailable')
    const draft=result.saved && chat==='new' ? {account,model,params:JSON.stringify(result.params ?? {})} : null
    return {draft,errors}
  },
}
