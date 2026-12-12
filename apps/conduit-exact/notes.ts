import type { NativeModule, Sources } from './app.contract.d.ts'
import { call, CoreFailure } from './protocol'

type Summary = {
  id:string, title:string, preview:string, pinned:boolean, canEdit:boolean, conflictCopy:boolean
}
type Page = {id:string, title:string, path:string, depth:number}
type Detail = {summary:Summary, pageId:string, markdown:string, ops:object[], pages?:Page[], recoveredFrom?:string}
type Accounts = { activeAccountId?:string }

async function activeAccount(host: NativeModule | null | undefined) {
  return (await call<Accounts>(host,'accounts.list')).activeAccountId ?? ''
}

export const notes: Pick<Sources,'listNotes'|'openNote'|'saveNote'|'deleteNote'|'pinNote'> = {
  listNotes: async ([visible,query], _store, _storage, host) => {
    if (!visible || !host?.available) return []
    host.watch('notes')
    const {notes} = await call<{notes:Summary[]}>(host,'notes.list',{query})
    return notes.map(({id,title,preview,pinned,canEdit,conflictCopy}) =>
      ({id,title,preview,pinned,canEdit,conflictCopy}))
  },
  openNote: async ([id,initial,page,expected], _store, _storage, host) => {
    const account = await activeAccount(host)
    if (page && account !== expected) throw Error('Account changed')
    if (!id) return {id:'',title:'',body:initial,base:'[]',page:'main',editable:true,account,pages:[],removed:false}
    const {note} = await call<{note:Detail|null}>(host,'notes.get',{id,pageId:page || undefined})
    if (!note || await activeAccount(host) !== account) throw Error('Note unavailable')
    return {
      id:note.summary.id, title:note.summary.title, body:note.markdown, page:note.pageId,
      base:JSON.stringify(note.ops), editable:note.summary.canEdit, account,
      pages:note.pages ?? [], removed:!!page && page !== note.pageId,
    }
  },
  saveNote: async ([id,title,markdown,pageId,base,account], _store, _storage, host) => {
    const refused = (issue:string) => ({id,issue,recovered:false})
    if (await activeAccount(host) !== account) return refused('account')
    try {
      const note = await call<Detail>(host,'notes.save',{
        id:id || undefined,title,markdown,pageId,accountId:account || undefined,
        baseOps:id ? JSON.parse(base) : undefined,
      })
      return {id:note.summary.id,issue:'',recovered:!!note.recoveredFrom}
    } catch (error) {
      if (error instanceof CoreFailure) {
        if (error.code === 'resource.notFound' && error.reason === 'page') return refused('page')
        if (error.code === 'resource.conflict' && error.reason === 'readOnly') return refused('readOnly')
        if (error.code === 'auth.sessionExpired' && error.reason === 'account') return refused('account')
      }
      throw error
    }
  },
  deleteNote: async ([id], _store, _storage, host) => {
    await call(host,'notes.delete',{id})
    return {id}
  },
  pinNote: async ([id,pinned], _store, _storage, host) => {
    await call(host,'notes.setPinned',{id,pinned})
    return {id}
  },
}
