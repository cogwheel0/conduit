import type { NativeModule, Sources } from './app.contract.d.ts'
import { fileHeaders, type FileInfo } from './attachments'
import { call, CoreFailure } from './protocol'

type Summary = {
  id:string, title:string, preview:string, pinned:boolean, canEdit:boolean, conflictCopy:boolean
}
type Page = {id:string, title:string, path:string, depth:number}
type Detail = {summary:Summary, pageId:string, markdown:string, ops:object[], pages?:Page[], recoveredFrom?:string, files?:{id:string,name:string}[]}
type Accounts = { activeAccountId?:string }

async function activeAccount(host: NativeModule | null | undefined) {
  return (await call<Accounts>(host,'accounts.list')).activeAccountId ?? ''
}

function editor(note:Detail,account:string,page:string) {
  return {
    id:note.summary.id, title:note.summary.title, body:note.markdown, page:note.pageId,
    base:JSON.stringify(note.ops), editable:note.summary.canEdit, account,
    pages:note.pages ?? [], removed:!!page && page !== note.pageId,
    files:(note.files ?? []).map(({id,name}) => ({id,name})),
  }
}

async function writablePage(host: NativeModule, id:string, page:string, account:string) {
  if (!account || await activeAccount(host) !== account) throw Error('Account changed')
  const {note} = await call<{note:Detail|null}>(host,'notes.get',{id,pageId:page})
  if (!note?.summary.canEdit || note.pageId !== page || await activeAccount(host) !== account) {
    throw Error('Note page unavailable')
  }
  return note.summary.id
}

export const notes: Pick<Sources,'listNotes'|'openNote'|'saveNote'|'deleteNote'|'pinNote'|'noteFile'> = {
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
    if (!id) return {id:'',title:'',body:initial,base:'[]',page:'main',editable:true,account,pages:[],files:[],removed:false}
    const {note} = await call<{note:Detail|null}>(host,'notes.get',{id,pageId:page || undefined})
    if (!note || await activeAccount(host) !== account) throw Error('Note unavailable')
    return editor(note,account,page)
  },
  noteFile: async ([id,pageId,account,fileId,picked,name,type], _store, _storage, host) => {
    if (!host?.available || !id || !pageId) throw Error('No note')
    const noteId = await writablePage(host,id,pageId,account)
    let updated:Detail
    if (fileId) {
      updated = await call<Detail>(host,'notes.detach',{noteId,pageId,fileId})
    } else {
      if (!picked.startsWith('app:/tmp/picked/')) throw Error('Invalid selection')
      const file = await call<FileInfo>(host,'upload',{
        route:'/upload',picked,headers:fileHeaders(name,type),
      })
      const current = await writablePage(host,noteId,pageId,account)
      updated = await call<Detail>(host,'notes.attach',{noteId:current,pageId,file})
    }
    if (await activeAccount(host) !== account) throw Error('Account changed')
    return editor(updated,account,pageId)
  },
  saveNote: async ([id,title,markdown,pageId,base,account], _store, _storage, host) => {
    const refused = (issue:string) => ({id,issue,recovered:false,snapshot:null})
    if (await activeAccount(host) !== account) return refused('account')
    try {
      const note = await call<Detail>(host,'notes.save',{
        id:id || undefined,title,markdown,pageId,accountId:account || undefined,
        baseOps:id ? JSON.parse(base) : undefined,
      })
      return {id:note.summary.id,issue:'',recovered:!!note.recoveredFrom,snapshot:editor(note,account,pageId)}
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
