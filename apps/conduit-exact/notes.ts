import type { Sources } from './app.contract.d.ts'
import { call } from './protocol'

type Summary = {
  id:string, title:string, preview:string, pinned:boolean, canEdit:boolean, conflictCopy:boolean
}
type Detail = {summary:Summary, pageId:string, markdown:string, ops:object[]}
type Accounts = { activeAccountId?:string }

export const notes: Pick<Sources,'listNotes'|'openNote'|'saveNote'|'deleteNote'|'pinNote'> = {
  listNotes: async ([visible,query], _store, _storage, host) => {
    if (!visible || !host?.available) return []
    host.watch('notes')
    const {notes} = await call<{notes:Summary[]}>(host,'notes.list',{query})
    return notes.map(({id,title,preview,pinned,canEdit,conflictCopy}) =>
      ({id,title,preview,pinned,canEdit,conflictCopy}))
  },
  openNote: async ([id,initial], _store, _storage, host) => {
    const {activeAccountId} = await call<Accounts>(host,'accounts.list')
    const account = activeAccountId ?? ''
    if (!id) return {id:'',title:'',body:initial,base:'[]',page:'main',editable:true,account}
    const {note} = await call<{note:Detail|null}>(host,'notes.get',{id})
    if (!note) throw Error('Missing note')
    return {
      id:note.summary.id, title:note.summary.title, body:note.markdown, page:note.pageId,
      base:JSON.stringify(note.ops), editable:note.summary.canEdit, account,
    }
  },
  saveNote: async ([id,title,markdown,pageId,base,account], _store, _storage, host) => {
    const {activeAccountId} = await call<Accounts>(host,'accounts.list')
    if ((activeAccountId ?? '') !== account) throw Error('Account changed')
    const note = await call<Detail>(host,'notes.save',{
      id:id || undefined,title,markdown,pageId,accountId:account || undefined,
      baseOps:id ? JSON.parse(base) : undefined,
    })
    return {id:note.summary.id}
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
