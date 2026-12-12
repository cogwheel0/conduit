import type { NativeModule, Sources } from './app.contract.d.ts'
import { call } from './protocol'

type Host = NativeModule | null | undefined
type User = { name: string }
type Account = { id: string, user?: User, hasSession: boolean, isActive: boolean }
type Accounts = {
  accounts: (Account & { connection: { name: string } })[]
  libreChatAccounts: (Account & { title: string })[]
  primary: string
  addingAccount: boolean
}
type Hermes = {
  enabled: boolean
  connections: { id: string, name: string, active: boolean, mode: string }[]
}
type Change = { outcome: string, accounts: Accounts }
type SignIn = { outcome: string, flowId?: string }
type Auth = { isAuthenticated: boolean, twoStep?: { stage: string } }

async function cancelAddition(host: Host) {
  await call(host,'auth.twoStep.cancel')
  await call(host,'accounts.cancelAdd')
}

function libreResult(result: SignIn) {
  if (result.outcome === 'signedIn') return { id: '' }
  if (result.outcome === 'twoFactorRequired' && result.flowId) return { id: result.flowId }
  throw Error('Sign-in failed')
}

export const accountSources: Pick<Sources, 'accounts' | 'signIn' | 'verify' | 'changeAccount'> = {
  accounts: async (_, _store, _storage, host) => {
    if (!host?.available) return { rows: [], adding: false, hermesEnabled: false, gateway:'' }
    host.watch('accounts')
    const [saved, hermes] = await Promise.all([
      call<Accounts>(host, 'accounts.list'),
      call<Hermes>(host, 'hermes.connections.list'),
    ])
    const row = (a: Account, kind: string, server: string) => ({
      id: a.id, kind, name: a.user?.name ? a.user.name + ' · ' + server : server,
      active: saved.primary === kind && a.isActive, signedIn: a.hasSession,
    })
    return {
      adding: saved.addingAccount, hermesEnabled: hermes.enabled,
      gateway: hermes.enabled ? hermes.connections.find(c => c.active && c.mode === 'desktop')?.id ?? '' : '',
      rows: [
        ...saved.accounts.map(a => row(a,'openWebUi',a.connection.name)),
        ...saved.libreChatAccounts.map(a => row(a,'libreChat',a.title)),
        ...hermes.connections.map(c => ({
          id: c.id, name: c.name, kind: 'hermes', active: hermes.enabled && c.active, signedIn: true,
        })),
      ],
    }
  },
  signIn: async ([kind, name, url, username, secret], _store, _storage, host) => {
    if (kind === 'hermes' || kind === 'hermesDesktop') {
      const auth = kind === 'hermesDesktop'
        ? { mode:'desktop', desktopAuthKind:'legacyToken', legacyToken:secret }
        : { mode:'responses', apiKey:secret }
      await call(host, 'hermes.connections.save', {name,baseUrl:url,...auth})
      await call(host, 'hermes.connections.setEnabled', {enabled:true})
      return { id: '' }
    }
    if (kind === 'libreChat') {
      const probe = await call<{server?: {baseUrl: string, passwordSignIn: boolean}}>(host,'librechat.probe',{url})
      if (!probe.server?.passwordSignIn) throw Error('Password sign-in unavailable')
      return libreResult(await call<SignIn>(host,'librechat.signIn',{
        url:probe.server.baseUrl,email:username,password:secret,
      }))
    }
    const added = await call<Change>(host, 'accounts.add', { server:{ name, url } })
    if (added.outcome !== 'needsSignIn') throw Error('Account change refused')
    try {
      const result = kind === 'apiKey'
        ? await call<Auth>(host,'auth.loginWithApiKey',{apiKey:secret})
        : await call<Auth>(host,kind === 'ldap' ? 'auth.loginWithLdap' : 'auth.loginWithPassword',{username,password:secret})
      if (result.isAuthenticated) return {id:''}
      if (result.twoStep?.stage === 'verify') return {id:'openWebUi'}
      throw Error('Sign-in failed')
    } catch (error) {
      await cancelAddition(host)
      throw error
    }
  },
  verify: async ([flow,code,recovery], _store, _storage, host) => {
    if (flow !== 'openWebUi') {
      return libreResult(await call<SignIn>(host,'librechat.verify',{flowId:flow,code,backupCode:recovery}))
    }
    const result = await call<Auth>(host,'auth.twoStep.verify',{code,recovery})
    if (!result.isAuthenticated) throw Error('Verification failed')
    return {id:''}
  },
  changeAccount: async ([action,kind,id], _store, _storage, host) => {
    if (action === 'cancel') {
      await cancelAddition(host)
    } else if (kind === 'hermes') {
      if (action === 'disable') {
        await call(host,'hermes.connections.setEnabled',{enabled:false})
      } else if (action === 'remove') {
        await call(host,'hermes.connections.delete',{id})
      } else {
        await call(host,'hermes.connections.activate',{id})
        await call(host,'hermes.connections.setEnabled',{enabled:true})
      }
    } else {
      const result = await call<Change>(host,action === 'remove' ? 'accounts.remove' : 'accounts.switch',{accountId:id})
      if (result.outcome === 'blockedByActiveReply') throw Error('Active reply')
    }
    return {id:''}
  },
}
