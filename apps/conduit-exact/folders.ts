import type { NativeModule, Sources } from './app.contract.d.ts'
import { call } from './protocol'

type Folder = {
  id:string, name:string, icon?:string, parentId?:string, canWrite:boolean, shared:boolean, ownerName?:string
}

export async function requireAccount(host:NativeModule | null | undefined, expected:string) {
  const {primary,activeAccountId} = await call<{primary:string,activeAccountId?:string}>(host,'accounts.list')
  if (!expected || primary !== 'openWebUi' || activeAccountId !== expected) throw Error('Account changed')
}

export const folders: Pick<Sources,'folderOptions'|'changeFolder'> = {
  folderOptions: async ([account], _store, _storage, host) => {
    if (!account || !host?.available) return []
    host.watch('history')
    await requireAccount(host,account)
    const {folders,foldersEnabled} = await call<{folders:Folder[],foldersEnabled:boolean}>(host,'chats.list')
    await requireAccount(host,account)
    if (!foldersEnabled) throw Error('Folders unavailable')
    const byId = new Map(folders.map(f => [f.id,f]))
    return folders.map(f => {
      const names = [f.icon ? f.icon+' '+f.name : f.name]
      const ancestors:string[] = []
      // A shared child can arrive before its parent, or without one.
      let parent = f.parentId
      while (parent && parent !== f.id && !ancestors.includes(parent)) {
        const ancestor = byId.get(parent)
        if (!ancestor) break
        ancestors.push(parent)
        names.unshift(ancestor.name)
        parent = ancestor.parentId
      }
      return {
        id:f.id,name:f.name,path:names.join(' / '),parent:f.parentId ?? '',ancestors,
        writable:!!f.canWrite,shared:!!f.shared,owner:f.ownerName ?? '',
      }
    }).sort((a,b) => a.path.localeCompare(b.path))
  },
  changeFolder: async ([account,kind,id,target,name], _store, _storage, host) => {
    await requireAccount(host,account)
    switch (kind) {
      case 'create':
      case 'createMove': {
        const {folder} = await call<{folder:Folder}>(host,'folders.create',{name,parentId:target || null})
        if (!folder.id) throw Error('Missing folder')
        if (kind === 'createMove') {
          await requireAccount(host,account)
          // Creation already committed. Offer the new folder again if the move failed.
          try {
            await call(host,'chats.move',{chatId:id,folderId:folder.id})
          } catch {
            return {id:folder.id,moveFailed:true}
          }
        }
        return {id:folder.id,moveFailed:false}
      }
      case 'move': await call(host,'chats.move',{chatId:id,folderId:target || null}); break
      case 'rename': await call(host,'folders.rename',{id,name}); break
      case 'relocate': await call(host,'folders.move',{id,parentId:target || null}); break
      case 'delete': await call(host,'folders.delete',{folderId:id}); break
      default: throw Error('Unknown folder action')
    }
    return {id,moveFailed:false}
  },
}
