import type { Sources } from './app.contract.d.ts'
import { call } from './protocol'

type Summary = {
  id:string, title:string, pinned:boolean, archived:boolean, readOnly:boolean,
  answering:boolean, onDevice:boolean, unread:boolean,
  folderId?:string, menu?:{markUnread?:boolean,generateTitle?:boolean,duplicate?:boolean,move?:boolean},
}
type Sidebar = {chats:Summary[], hasMore:boolean, archivedCount:number, archivedVisible:boolean, foldersEnabled?:boolean}
type Result = {chatId:string, title:string, snippet?:string, summary?:Summary}
type Session = {
  chatId:string, listTitle?:string, pinned?:boolean, archived?:boolean, unread?:boolean,
}
const empty = {rows:[],complete:true,more:false,archived:0,expanded:false,folders:false,folderName:'',folderWritable:false}
function row(id:string, title:string, info?:Summary, snippet = '') {
  const editable = !!info && !info.readOnly && !info.answering
  return {
    id, title, snippet:snippet ?? '', pinned:!!info?.pinned, archived:!!info?.archived,
    local:!!info?.onDevice, unread:!!info?.unread,
    editable, move:editable && !!info.menu?.move, folder:info?.folderId ?? '',
    markUnread:!!info?.menu?.markUnread, generateTitle:!!info?.menu?.generateTitle,
    duplicate:!!info?.menu?.duplicate,
  }
}

export const history: Pick<Sources,'chats'|'gatewaySessions'|'showChat'|'changeChat'|'pageChats'> = {
  gatewaySessions: async ([connection,query,expanded], _store, _storage, host) => {
    const initial = { rows:[], archived:0, archivedFailed:false, titlesOnly:'' }
    if (!connection || !host?.available) return initial
    if (query) {
      const result = await call<{hits:(Result & {archived:boolean})[],titlesOnly?:string}>(
        host,'hermes.sessions.search',{query,matchTitles:true},
      )
      return {
        ...initial, titlesOnly:result.titlesOnly ?? '',
        rows:result.hits.map(h => ({...row(h.chatId,h.title,undefined,h.snippet),archived:!!h.archived})),
      }
    }
    const list = await call<{sessions:Session[],archived:Session[],archivedFailed?:boolean}>(host,'hermes.sessions')
    const sessions = expanded ? [...list.sessions,...list.archived] : list.sessions
    return {
      ...initial, archived:list.archived.length, archivedFailed:!!list.archivedFailed,
      rows:sessions.map(s => ({
        ...row(s.chatId,s.listTitle ?? ''),
        pinned:!!s.pinned, archived:!!s.archived, unread:!!s.unread,
      })),
    }
  },
  showChat: async ([id], _store, _storage, host) => {
    if (host?.available) {
      await call(host,'chats.setShown',{view:'main',chatId:id && id !== 'new' ? id : null})
    }
    return {id}
  },
  chats: async ([query,folderId], _store, _storage, host) => {
    if (!host?.available) return empty
    host.watch('history')
    if (query) {
      const result = await call<{hits:Result[],complete:boolean}>(host,'chats.search',{query})
      return {
        ...empty, complete:result.complete,
        rows:result.hits.map(h => row(h.chatId,h.title,h.summary,h.snippet)),
      }
    }
    if (folderId) {
      const {folder,chats} = await call<{folder:{id:string,name:string,icon?:string,canWrite:boolean},chats:Summary[]}>(
        host,'chats.folder',{folderId},
      )
      if (folder.id !== folderId) throw Error('Folder changed')
      return {...empty,folders:true,folderName:folder.icon ? folder.icon+' '+folder.name : folder.name,folderWritable:!!folder.canWrite,rows:chats.map(c => row(c.id,c.title,c))}
    }
    const list = await call<Sidebar>(host, 'chats.list')
    return {
      folders:!!list.foldersEnabled, folderName:'',folderWritable:false,
      rows:list.chats.map(c => row(c.id,c.title,c)), complete:true, more:list.hasMore,
      archived:list.archivedCount, expanded:list.archivedVisible,
    }
  },
  changeChat: async ([kind,id,title,value], _store, _storage, host) => {
    switch (kind) {
      case 'unread':
        await call(host,'chats.markUnread',{chatId:id,unread:value,explicit:!value})
        break
      case 'duplicate': {
        const copy = await call<{chatId:string}>(host,'chats.clone',{id})
        return {id,copy:copy.chatId,noTitle:false}
      }
      case 'generate': {
        const result = await call<{outcome:string}>(host,'chats.generateTitle',{id})
        return {id,copy:'',noTitle:result.outcome === 'none'}
      }
      case 'rename': await call(host,'chats.rename',{id,title}); break
      case 'archive': await call(host,'chats.setArchived',{id,value}); break
      case 'pin': await call(host,'chats.setPinned',{id,value}); break
      case 'delete': await call(host,'chats.delete',{id}); break
      default: throw Error('Unknown conversation action')
    }
    return {id,copy:'',noTitle:false}
  },
  pageChats: async ([kind,visible], _store, _storage, host) => {
    switch (kind) {
      case 'archive': await call(host,'chats.setArchivedVisible',{visible}); break
      case 'more': await call(host,'chats.loadMore'); break
      case 'older': await call(host,'chats.loadMoreArchived'); break
      case 'refresh': await call(host,'chats.refresh'); break
      default: throw Error('Unknown history request')
    }
    return {id:''}
  },
}
