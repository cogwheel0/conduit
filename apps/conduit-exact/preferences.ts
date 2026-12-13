import type { Sources } from './app.contract.d.ts'
import { call } from './protocol'

type App = { themeMode:string }
type Settings = { advancedFeaturesEnabled:boolean, sendOnEnter:boolean, temporaryChatByDefault:boolean, showComposerNotesButton:boolean, defaultModel?:string, openRouterImageGenerationModel?:string }

type ActionSettings = {
  messageActions?:string[],inlineMessageActions?:string[],defaultInlineMessageActions?:string[],
}

function actionSettings(data:ActionSettings) {
  const offered=data.messageActions ?? []
  return {
    automatic:data.inlineMessageActions == null,
    offered,
    inline:data.inlineMessageActions ?? data.defaultInlineMessageActions ?? [],
  }
}

export const preferences: Pick<Sources,'actionSettings'|'setActions'|'preferences'|'theme'|'toggleSetting'|'connection'|'reconnect'|'defaultModel'|'setImageModel'> = {
  actionSettings:async ([open],_store,_storage,host)=>{
    if (!open || !host?.available) return actionSettings({})
    host.watch('settings')
    return actionSettings(await call<ActionSettings>(host,'settings.get'))
  },
  setActions:async ([prior,automatic,ids],_store,_storage,host)=>{
    const current=actionSettings(await call<ActionSettings>(host,'settings.get'))
    if (current.automatic!==prior.automatic || current.inline.length!==prior.inline.length ||
        current.inline.some((id,i)=>id!==prior.inline[i])) throw Error('Actions changed')
    const patch=automatic ? {clear:['inlineMessageActions']} : {inlineMessageActions:ids}
    return actionSettings(await call<ActionSettings>(host,'settings.set',patch))
  },
  connection: async (_, _store, _storage, host) => {
    if (!host?.available) return {available:false,connected:false}
    host.watch('connection')
    host.watch('accounts')
    const health = await call<{available:boolean,connected:boolean}>(host,'data.connection')
    return {available:health.available,connected:health.connected}
  },
  reconnect: async (_, _store, _storage, host) => {
    await call(host,'data.reconnect')
    return {id:''}
  },
  preferences: async (_, _store, _storage, host) => {
    if (!host?.available) return {mode:'system',advanced:false,enter:false,temporary:false,notesButton:true,notes:false,defaultId:'',imageModel:null}
    host.watch('settings')
    host.watch('accounts')
    const [app,settings,capabilities] = await Promise.all([
      call<App>(host,'settings.getApp'), call<Settings>(host,'settings.get'),
      call<{notes:boolean}>(host,'system.capabilities'),
    ])
    return {
      mode:app.themeMode, advanced:!!settings.advancedFeaturesEnabled, enter:settings.sendOnEnter, temporary:settings.temporaryChatByDefault,
      notesButton:settings.showComposerNotesButton, notes:capabilities.notes,
      imageModel:settings.openRouterImageGenerationModel ?? null,
      defaultId:settings.defaultModel ?? '',
    }
  },
  setImageModel: async ([original,value], _store, _storage, host) => {
    const [catalog,settings]=await Promise.all([
      call<{showImageGenerationModel?:boolean}>(host,'models.list'),
      call<Settings>(host,'settings.get'),
    ])
    if (!catalog.showImageGenerationModel || (settings.openRouterImageGenerationModel ?? '')!==original) {
      throw Error('Image model changed')
    }
    const id=value.trim()
    const saved=await call<Settings>(host,'settings.set',
      id ? {openRouterImageGenerationModel:id} : {clear:['openRouterImageGenerationModel']})
    if ((saved.openRouterImageGenerationModel ?? '')!==id) throw Error('Image model not saved')
    return {id}
  },
  defaultModel: async ([id], _store, _storage, host) => {
    await call(host,'settings.set',id ? {defaultModel:id} : {clear:['defaultModel']})
    return {id}
  },
  theme: async ([themeMode], _store, _storage, host) => {
    await call(host,'settings.setApp',{themeMode})
    return {id:themeMode}
  },
  toggleSetting: async ([key,value], _store, _storage, host) => {
    if (!['advancedFeaturesEnabled','sendOnEnter','temporaryChatByDefault','showComposerNotesButton'].includes(key)) {
      throw Error('Unknown preference')
    }
    await call(host,'settings.set',{[key]:value})
    return {id:key}
  },
}
