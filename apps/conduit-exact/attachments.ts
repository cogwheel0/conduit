import type { NativeModule, Sources } from './app.contract.d.ts'
import { call } from './protocol'

const routes: Record<string,string> = {
  device: '/direct-files', hermes: '/hermes-files', openWebUi: '/upload', libreChat: '/librechat-files',
}

type Options = { attachments: {files:boolean}, attachmentRoute?: {destination:string} }
export type FileInfo = { id: string, name: string, size: number, contentType?: string }

export function fileHeaders(name:string,type:string) {
  const headers: Record<string,string> = {'x-conduit-filename':encodeURIComponent(name)}
  if (type && /^[a-zA-Z0-9.+-]+\/[a-zA-Z0-9.+-]+$/.test(type)) headers['content-type'] = type
  return headers
}

async function destination(host: NativeModule, chat: string, modelId: string) {
  const options = await call<Options>(host,'composer.options',{
    chatId: chat === 'new' ? undefined : chat, modelId,
  })
  return options.attachments.files ? options.attachmentRoute?.destination ?? '' : ''
}

export const attachmentSources: Pick<Sources,'attachmentTarget'|'uploadFile'|'releaseFiles'> = {
  attachmentTarget: async ([chat,model], _store, _storage, host) => {
    if (!host?.available || !chat || !model) return {id:''}
    const target = await destination(host,chat,model)
    return {id: Object.hasOwn(routes,target) ? target : ''}
  },
  uploadFile: async ([chat,model,target,picked,name,type,tray], _store, _storage, host) => {
    if (!host?.available || !Object.hasOwn(routes,target) || !picked.startsWith('app:/tmp/picked/')) {
      throw Error('No attachment route')
    }
    if (target !== await destination(host,chat,model)) throw Error('Attachment destination changed')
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
