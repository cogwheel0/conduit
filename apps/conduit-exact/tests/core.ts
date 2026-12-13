import { randomBytes } from 'node:crypto'
import { mkdtemp, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { once } from 'node:events'
import { createInterface } from 'node:readline'
import { spawn } from 'node:child_process'
import { WebSocket } from 'ws'

export async function withCore(run: (rpc: Rpc, base: string) => Promise<void>) {
  // Use the same bundle as desktop. Dart's native assets, including SQLite,
  // have to stay beside the daemon for the whole test.
  const platform = process.platform === 'darwin' ? 'macos' : process.platform
  const binary = process.env.CONDUITD ? resolve(process.env.CONDUITD) : join(
    import.meta.dir, '../../daemon/build/cli', platform+'_'+process.arch, 'bundle/bin/conduitd',
  )
  if (!await Bun.file(binary).exists()) throw Error('Build the test daemon with (cd ../daemon && dart build cli)')
  const dir = await mkdtemp(join(tmpdir(), 'conduit-exact-'))
  const endpoint = Bun.serve({
    hostname: '127.0.0.1', port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname
      if (path === '/v1/models') return Response.json({ object:'list', data: [
        { id: 'willow', object: 'model' }, { id: 'elm', object: 'model' }
      ] })
      if (path !== '/v1/chat/completions') return new Response(null, {status: 404})
      if (req.method === "HEAD") return new Response(null, {status: 405})
      const {model, stream} = await req.json() as { model: string, stream: boolean }
      if (!stream) return Response.json({choices:[{message:{role:'assistant',content:'Garden'}}]})
      const data = ['A ', 'green ', 'leaf.'].map(content =>
        'data: '+JSON.stringify({id:'garden',object:'chat.completion.chunk',created:1234,model,choices:[{index:0,delta:{content},finish_reason:null}]})+'\n\n'
      ).join('') + 'data: [DONE]\n\n'
      return new Response(data, {headers: {'Content-Type':'text/event-stream'}})
    }
  })
  const daemon = spawn(binary, [], {
    cwd: join(import.meta.dir,'../../daemon'), stdio:['pipe','pipe','ignore']
  })
  const exited = once(daemon,'exit')
  const secret = randomBytes(32).toString('base64url')
  daemon.stdin.write(JSON.stringify({sessionToken:secret, masterKey:randomBytes(32).toString('base64'), userDataDir:dir, logLevel:'error'})+'\n')
  let socket: WebSocket | undefined
  try {
    const reader = createInterface({input:daemon.stdout})
    const [line] = await Promise.race([once(reader,'line'),exited.then(() => {throw Error('Core did not start')})])
    const {port} = JSON.parse(line)
    socket = new WebSocket('ws://127.0.0.1:'+port+'/rpc',['conduit.v1','tk.'+Buffer.from(secret).toString('base64url')],{headers:{Origin:'app://conduit'}})
    await once(socket,'open')
    const rpc = new Rpc(socket, async ({route,headers},body) => {
      if (route !== '/direct-files') throw Error('Unexpected destination')
      const response = await fetch('http://127.0.0.1:'+port+route,{
        method:'POST', body, headers:{...headers, Authorization:'Bearer '+secret, Origin:'app://conduit'},
      })
      if (!response.ok) throw Error('Upload failed: '+response.status)
      return response.json()
    })
    await run(rpc, 'http://127.0.0.1:'+endpoint.port+'/v1')
  } finally {
    socket?.close()
    daemon.stdin.end()
    await exited
    endpoint.stop(true)
    await rm(dir,{recursive:true,force:true})
  }
}

export class Rpc {
  private next = 0
  private pending = new Map<number, ReturnType<typeof Promise.withResolvers<any>>>()
  notify = (_event: string, _payload: any) => {}
  constructor(private socket:WebSocket, readonly upload: (
    params: {route:string, headers:Record<string,string>}, body:string
  ) => Promise<unknown>) {
    socket.on('message', data => {
      const {id,method,params,error,result} = JSON.parse(data.toString())
      if (method) return this.notify(params.event, params.payload)
      const slot = this.pending.get(id)
      this.pending.delete(id)
      if (error) slot?.reject(Error('RPC error '+error.code+' '+error.message))
      else slot?.resolve(result)
    })
    socket.on('close', () => {
      for (const slot of this.pending.values()) slot.reject(Error('Core closed'))
      this.pending.clear()
    })
  }
  call(method:string, params:object = {}) {
    const id = ++this.next
    const slot = Promise.withResolvers<any>()
    this.pending.set(id,slot)
    this.socket.send(JSON.stringify({jsonrpc:'2.0',id,method,params}))
    return slot.promise
  }
}
