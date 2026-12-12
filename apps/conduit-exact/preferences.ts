import type { Sources } from './app.contract.d.ts'
import { call } from './protocol'

type App = { themeMode:string }
type Settings = { advancedFeaturesEnabled:boolean, sendOnEnter:boolean, temporaryChatByDefault:boolean, showComposerNotesButton:boolean, defaultModel?:string }

export const preferences: Pick<Sources,'preferences'|'theme'|'toggleSetting'|'connection'|'reconnect'|'defaultModel'> = {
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
    if (!host?.available) return {mode:'system',advanced:false,enter:false,temporary:false,notesButton:true,notes:false,defaultId:''}
    host.watch('settings')
    host.watch('accounts')
    const [app,settings,capabilities] = await Promise.all([
      call<App>(host,'settings.getApp'), call<Settings>(host,'settings.get'),
      call<{notes:boolean}>(host,'system.capabilities'),
    ])
    return {
      mode:app.themeMode, advanced:!!settings.advancedFeaturesEnabled, enter:settings.sendOnEnter, temporary:settings.temporaryChatByDefault,
      notesButton:settings.showComposerNotesButton, notes:capabilities.notes,
      defaultId:settings.defaultModel ?? '',
    }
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
