import type { NativeModule, Sources } from './app.contract.d.ts'
import { call } from './protocol'

const routes: Record<string,string> = {
  device: '/direct-files', hermes: '/hermes-files', openWebUi: '/upload', libreChat: '/librechat-files',
}

type Options = { compareModels?:boolean, attachments: {files:boolean}, attachmentRoute?: {destination:string} }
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
  return {backend,compare:backend === 'openWebUi' && !!options.compareModels,id:options.attachments?.files && Object.hasOwn(routes,backend) ? backend : ''}
}

export const attachmentSources: Pick<Sources,'attachmentTarget'|'uploadFile'|'releaseFiles'> = {
  attachmentTarget: async ([chat,model,folderId], _store, _storage, host) => {
    if (!host?.available || !chat || !model) return {id:'',backend:'',compare:false}
    host.watch('settings')
    return composerTarget(host,chat,model,folderId)
  },
  uploadFile: async ([chat,model,target,picked,name,type,tray], _store, _storage, host) => {
    if (!host?.available || !Object.hasOwn(routes,target) || !picked.startsWith('app:/tmp/picked/')) {
      throw Error('No attachment route')
    }
    if (target !== (await composerTarget(host,chat,model)).id) throw Error('Attachment destination changed')
    const headers = fileHeaders(name,type)
    if (target === 'device' || target === 'libreChat') headers['x-conduit-model'] = encodeURIComponent(model)
    if (target === 'device') {
      if (chat !== 'new') headers['x-conduit-chat'] = encodeURIComponent(chat)
      headers['x-conduit-tray'] = tray.map(f =>
        [encodeURIComponent(f.name),f.size,f.image ? 'image' : 'file'].join(':')).join(',')
    }
    const file = await call<FileInfo>(host,'upload',{route:routes[target],picked,headers})
    return {
      id:file.id, name:file.name, size:file.size,
      image:(file.contentType || type).startsWith('image/'), model, chat, target,
    }
  },
  releaseFiles: async ([ids], _store, _storage, host) => {
    await call(host, 'files.releaseHeld', {ids})
    return {id:''}
  },
}
