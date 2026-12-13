import type { NativeModule, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call } from './protocol'

type Queue = {
  offer:boolean, stop:boolean, held:boolean, sendNowOffered:boolean, admissionFailed:boolean,
  refusal?:string,
  phase:string, drafts:{id:string,text:string,frozen:boolean,attachments:{name?:string}[]}[],
}
const noQueue = {
  offer:false, stop:false, held:false, sendNow:false, refused:false, refusal:'', pending:false, rows:[],
}
const writes = new WeakMap<NativeModule,Promise<unknown>>()
function scope(id:string) {
  return id === 'new' ? {} : {chatId:id}
}

export const composer: Pick<Sources,'draftFor'|'storeDraft'|'queueFor'|'enqueue'|'updateQueue'> = {
  draftFor: async ([id,temporary], _store, _storage, host) => {
    if (!host?.available || !id || temporary) return {id,text:''}
    await writes.get(host)
    const saved = await call<{text:string}>(host,'drafts.get',scope(id))
    return {id,text:saved.text}
  },
  storeDraft: async ([id,text], _store, _storage, host) => {
    if (!host?.available || !id) throw Error('No draft destination')
    // A late keystroke save must never put a sent message back into the composer.
    const before = writes.get(host) ?? Promise.resolve()
    const write = before.then(() => call(host,'drafts.save',{...scope(id),text}))
    writes.set(host,write.catch(() => undefined))
    await write
    return {id}
  },
  queueFor: async ([id], _store, _storage, host) => {
    if (!host?.available || !id || id === 'new') return noQueue
    host.watch('queue')
    const queue = await call<Queue>(host,'queue.get',{id})
    return {
      offer:queue.offer, stop:queue.stop, held:queue.held, sendNow:queue.sendNowOffered,
      refused:queue.admissionFailed, refusal:queue.refusal ?? '', pending:queue.phase !== 'idle',
      rows:queue.drafts.map(d => ({
        id:d.id,text:d.text,frozen:d.frozen,files:d.attachments.map(f => f.name).filter(Boolean).join(', '),
      })),
    }
  },
  enqueue: async ([chatId,text,fileIds,owner], _store, _storage, host) => {
    if (owner) await requireAccount(host,owner)
    const queue = await call<{firstInSession:boolean}>(host,'queue.add',{chatId,text,fileIds})
    return {id:chatId,first:queue.firstInSession}
  },
  updateQueue: async ([action,chatId,draftId,text], _store, _storage, host) => {
    if (action === 'retry') await call(host,'queue.retry',{id:chatId})
    else if (action === 'edit') await call(host,'queue.edit',{chatId,draftId,text})
    else if (['remove','sendNow','restore'].includes(action)) await call(host,'queue.'+action,{chatId,draftId})
    else throw Error('Unknown queue action')
    return {id:chatId}
  },
}
