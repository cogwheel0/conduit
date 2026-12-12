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

const sessions = new WeakMap<NativeModule, Promise<unknown>>()
export async function call<T>(host: Host, method: string, params: object = {}): Promise<T> {
  if (!host?.available) throw Error('Core unavailable')
  let ready = sessions.get(host)
  if (!ready) {
    ready = handshake(host)
    sessions.set(host, ready)
  }
  try {
    await ready
    return await request<T>(host, method, params)
  } catch (error) {
    if (sessions.get(host) === ready) sessions.delete(host)
    throw error
  }
}
