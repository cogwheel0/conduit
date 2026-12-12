import type { NativeModule } from './app.contract.d.ts'
import { protocolVersion } from './version'

type Host = NativeModule | null | undefined

export class CoreFailure extends Error {
  readonly code: string
  readonly reason: string
  readonly source: string
  readonly models: string[]
  constructor(error: unknown) {
    super('Core request failed')
    const data = (error as {data?:{code?:string,args?:{reason?:string,source?:string,models?:string}}})?.data
    this.code = data?.code ?? ''
    this.reason = data?.args?.reason ?? ''
    this.source = data?.args?.source ?? ''
    this.models = data?.args?.models?.split(',') ?? []
  }
}

async function request<T>(host: Host, method: string, params: object = {}): Promise<T> {
  if (!host?.available) throw Error('Core unavailable')
  const response = await host.later({ method, params })
  if (response.error) throw new CoreFailure(response.error)
  if (!('result' in response)) throw Error('Core request failed')
  return response.result as T
}

export function handshake(host: Host) {
  return request<{needsOnboarding?:boolean}>(host, 'system.handshake', {
    protocolVersion, clientName:'conduit-exact', clientVersion:'1',
    windowKind:'main', locale:Intl.DateTimeFormat().resolvedOptions().locale,
  })
}

type Session = {
  ready:Promise<unknown>
  subscription?:{chatId:string|undefined, ready:Promise<unknown>}
}

const sessions = new WeakMap<NativeModule, Session>()
function sessionFor(host:NativeModule):Session {
  let session = sessions.get(host)
  if (!session) {
    session = {ready:handshake(host)}
    sessions.set(host, session)
  }
  return session
}

// Subscribing replays completed companions while the main answer is running.
// A refresh caused by that completion must not subscribe to the same chat again.
export function followChat(host:NativeModule, events:string[], chatId?:string) {
  const session = sessionFor(host)
  if (!session.subscription || session.subscription.chatId !== chatId) {
    session.subscription = {
      chatId,ready:call(host,'events.subscribe',{events,scopes:chatId ? [chatId] : []}),
    }
  }
  return session.subscription.ready
}

export async function call<T>(host: Host, method: string, params: object = {}): Promise<T> {
  if (!host?.available) throw Error('Core unavailable')
  const session = sessionFor(host)
  try {
    await session.ready
    return await request<T>(host, method, params)
  } catch (error) {
    if (sessions.get(host) === session) sessions.delete(host)
    throw error
  }
}
