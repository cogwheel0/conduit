import type { Sources } from './app.contract.d.ts'
import { call } from './protocol'

type Node = {
  id:string, parentId?:string, timestampMs:number, preview:string, role:string, model?:string,
  serverRows?:{title:string,body:string}[],
}
type Tree = {chatId:string, nodes:Node[], currentId?:string}

export const branches: Pick<Sources,'outline'> = {
  outline: async ([id], _store, _storage, host) => {
    if (!id || !host?.available) return []
    host.watch('thread')
    const tree = await call<Tree>(host,'chats.tree',{id})
    const byId = new Map(tree.nodes.map(node => [node.id,node]))
    const path = new Set<string>()
    let cursor = tree.currentId
    while (cursor && !path.has(cursor)) {
      path.add(cursor)
      cursor = byId.get(cursor)?.parentId
    }
    const children = new Map<string,Node[]>()
    for (const node of [...byId.values()].sort((a,b) => a.timestampMs - b.timestampMs)) {
      if (!node.id) continue
      const parent = node.parentId && byId.has(node.parentId) ? node.parentId : ''
      const group = children.get(parent) ?? []
      group.push(node)
      children.set(parent,group)
    }
    // Indent only forks, so a long linear chat still fits a phone screen.
    const stack: {node:Node, indent:number}[] = []
    function append(parent:string, depth:number) {
      const group = children.get(parent)
      if (!group) return
      const indent = Math.min(60,depth + (group.length > 1 ? 12 : 0))
      for (let i = group.length - 1; i >= 0; i--) stack.push({node:group[i],indent})
    }
    append('',0)
    const rows = []
    while (stack.length) {
      const {node,indent} = stack.pop()!
      const server = node.serverRows?.[0]
      rows.push({
        id:node.id, current:path.has(node.id), indent,
        mine:!server && node.role === 'user', author:server?.title || node.model || '',
        preview:server ? server.body || server.title : node.preview,
      })
      append(node.id,indent)
    }
    return rows
  },
}
