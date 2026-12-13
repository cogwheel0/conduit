import { buttons } from './quick-actions'
import type { NativeModule, Sources } from './app.contract.d.ts'
import { requireAccount } from './folders'
import { call, CoreFailure } from './protocol'

const routes: Record<string,string> = {
  device: '/direct-files', hermes: '/hermes-files', openWebUi: '/upload', libreChat: '/librechat-files',
}

type Options = {
  quickPills?:Parameters<typeof buttons>[0]
  filters?:{id:string}[]
  filterDefaults?:string[]
  compareModels?:boolean
  attachments: {files:boolean,images?:boolean,serverFiles?:boolean}
  attachmentRoute?: {destination:string}
  directLimits?: {
    images:boolean, pdf:boolean, maxImages:number, maxDocuments:number, maxDocumentBytes:number,
    maxImageBytesTotal:number, maxPdfBytesTotal:number, documentExtensions?:string[],
  }
}
export type FileInfo = { id: string, name: string, size: number, contentType?: string }

export function fileHeaders(name:string,type:string) {
  const headers: Record<string,string> = {'x-conduit-filename':encodeURIComponent(name)}
  if (type && /^[a-zA-Z0-9.+-]+\/[a-zA-Z0-9.+-]+$/.test(type)) headers['content-type'] = type
  return headers
}

export async function composerTarget(host: NativeModule, chat: string, modelId: string, folderId = '') {
  const options = await call<Options>(host,'composer.options',{
    chatId: chat === 'new' ? undefined : chat, modelId, folderId:folderId || undefined,
  })
  const backend = options.attachmentRoute?.destination ?? ''
  const supported = Object.hasOwn(routes,backend)
  const files = supported && !!options.attachments?.files
  const images = supported && !!options.attachments?.images
  const id = files || images ? backend : ''
  const filters = new Set(options.filters?.map(f=>f.id))
  const filterDefaults = options.filterDefaults?.filter(id=>filters.has(id)) ?? []
  const limits = id === 'device' ? options.directLimits : undefined
  return {
    pills:backend==='openWebUi' ? buttons(options.quickPills,filterDefaults) : [],
    filterDefaults,
    backend,id,files,images,compare:backend === 'openWebUi' && !!options.compareModels,
    limits: limits ? {
      maxImages:limits.maxImages,maxDocuments:limits.maxDocuments,
      imageTotal:images && limits.images ? fileSize(limits.maxImageBytesTotal) : '',
      documentSize:files ? fileSize(limits.maxDocumentBytes) : '',
      pdfTotal:files && limits.pdf ? fileSize(limits.maxPdfBytesTotal) : '',
      extensions:files ? (limits.documentExtensions ?? []).join(', ') : '',
    } : null,
    serverFiles:files && id === 'openWebUi' && !!options.attachments?.serverFiles,
  }
}

type ServerFile = Omit<FileInfo,'size'> & {size?:number,updatedAtMs?:number}

function fileSize(size:number) {
  const units = ['B','KiB','MiB','GiB']
  let unit = 0
  while (size >= 1024 && unit < units.length-1) { size /= 1024; unit++ }
  return size.toLocaleString(undefined,{maximumFractionDigits:1})+' '+units[unit]
}

function describeFile(file:ServerFile) {
  const parts:string[] = []
  if (file.size != null && file.size >= 0) parts.push(fileSize(file.size))
  if (file.updatedAtMs) {
    const date = new Date(file.updatedAtMs)
    if (Number.isFinite(date.getTime())) {
      try {
        const today = date.toDateString() === new Date().toDateString()
        parts.push(new Intl.DateTimeFormat(undefined,today
          ? {timeStyle:'short'} : {dateStyle:'medium'}).format(file.updatedAtMs))
      } catch {
        parts.push(date.toLocaleDateString())
      }
    }
  }
  return parts.join(' · ')
}

export const attachmentSources: Pick<Sources,'attachmentTarget'|'serverFileList'|'uploadFiles'|'releaseFiles'> = {
  attachmentTarget: async ([chat,model,folderId], _store, _storage, host) => {
    if (!host?.available || !chat || !model) return {pills:[],id:'',backend:'',files:false,images:false,compare:false,serverFiles:false,limits:null}
    host.watch('settings')
    const {filterDefaults:_,...display} = await composerTarget(host,chat,model,folderId)
    return display
  },
  serverFileList: async ([owner,chat,model,folder,query,tray], _store, _storage, host) => {
    if (!owner || !host?.available) return []
    await requireAccount(host,owner)
    const target = await composerTarget(host,chat,model,folder)
    if (!target.serverFiles) throw Error('Server files unavailable')
    await requireAccount(host,owner)
    const {items} = await call<{items:ServerFile[]}>(host,'files.list',{query:query.trim()})
    await requireAccount(host,owner)
    const selected = new Set(tray)
    const seen = new Set<string>()
    return items.flatMap(f => {
      if (!f.id || seen.has(f.id)) return []
      seen.add(f.id)
      return [{
        selected:selected.has(f.id),detail:describeFile(f),
        file:{preview:'',id:f.id,name:f.name,size:f.size ?? 0,image:!!f.contentType?.startsWith('image/'),
          model,chat,target:target.id,owner},
      }]
    })
  },
  uploadFiles: async ([chat,model,target,picks,tray,owner,folder], _store, _storage, host) => {
    const added:typeof tray = []
    // Only a successful prefix leaves the picker queue. Each Direct upload
    // needs the actual sizes returned for the files accepted before it.
    for (const {path:picked,name,type} of picks) {
      try {
        if (!host?.available || !Object.hasOwn(routes,target) || !/^app:\/tmp\/picked\/[a-z0-9_-]+(?:\.[a-z0-9_-]+)*$/i.test(picked)) {
          throw Error('No attachment route')
        }
        const current = await composerTarget(host,chat,model,folder)
        if (target !== current.id || !(type.startsWith('image/') ? current.images : current.files)) {
          throw Error('Attachment destination changed')
        }
        if (target === 'openWebUi') await requireAccount(host,owner)
        const headers = fileHeaders(name,type)
        if (target === 'device' || target === 'libreChat') headers['x-conduit-model'] = encodeURIComponent(model)
        if (target === 'device') {
          if (chat !== 'new') headers['x-conduit-chat'] = encodeURIComponent(chat)
          headers['x-conduit-tray'] = tray.concat(added).map(f =>
            [encodeURIComponent(f.name),f.size,f.image ? 'image' : 'file'].join(':')).join(',')
        }
        const file = await call<FileInfo>(host,'upload',{route:routes[target],picked,headers})
        if (target === 'openWebUi') await requireAccount(host,owner)
        const preview = /^image\/(png|jpeg|gif|webp|bmp)$/i.test(type) ? picked : ''
        added.push({
          owner:target === 'openWebUi' ? owner : '',id:file.id, name:file.name, size:file.size,
          image:(file.contentType || type).startsWith('image/'), model, chat, target, preview,
        })
      } catch (error) {
        if (target === 'device' && error instanceof CoreFailure && error.code === 'rpc.invalidParams') {
          return {items:added,reason:error.reason}
        }
        if (!added.length) throw error
        break
      }
    }
    return {items:added,reason:''}
  },
  releaseFiles: async ([ids], _store, _storage, host) => {
    await call(host, 'files.releaseHeld', {ids})
    return {id:''}
  },
}
