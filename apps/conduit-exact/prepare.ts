import { mkdir } from 'node:fs/promises'
import { join } from 'node:path'

const root = join(import.meta.dir, '../..')
const source = await Bun.file(join(import.meta.dir, 'app.contract')).text()
const keys = ['cameraChatPurpose', 'saveChatPhotoPurpose', ...new Set([...source.matchAll(/\bt\("([^"]+)"/g)].map(match => match[1]))].sort()
const directory = join(import.meta.dir, 'strings')
await mkdir(directory, { recursive: true })
for await (const file of new Bun.Glob('app_*.arb').scan(join(root, 'lib/l10n'))) {
  const arb = await Bun.file(join(root,'lib/l10n',file)).json()
  const desktop = await Bun.file(join(root,'lib/l10n/desktop',file.replace('app_', 'desktop_'))).json()
  const locale = file.slice(4,-4).replaceAll('_','-')
  const table = Object.fromEntries(keys.map(key => {
    // Exact takes simple placeholders. These existing ARB plurals can
    // name only the one or two models refused by a comparison.
    const refusal = /^(chatCompareError\w+)(Single|Pair)$/.exec(key)
    let value = key.startsWith('desktop') ? desktop[key] : arb[key]
    if (refusal) {
      const category = new Intl.PluralRules(locale).select(refusal[2] === 'Single' ? 1 : 2)
      const forms = new Map([...arb[refusal[1]].matchAll(/(\w+)\{([^{}]*\{models\}[^{}]*)\}/g)]
        .map(m => [m[1],m[2]]))
      value = forms.get(category) ?? forms.get('other')
    }
    if (typeof value !== 'string') throw Error(file+' lacks '+key)
    return [key,value]
  }))
  await Bun.write(join(directory,locale+'.json'),JSON.stringify(table,null,2)+'\n')
}
const protocol = await Bun.file(join(root,'packages/conduit_protocol/lib/src/protocol_version.dart')).text()
const version = protocol.match(/const String kConduitProtocolVersion = '([^']+)'/)?.[1]
if (!version) throw Error('Missing protocol version')
await Bun.write(join(import.meta.dir,'version.ts'), 'export const protocolVersion = '+JSON.stringify(version)+'\n')

// Exact packages modules from inside the app directory and rejects source symlinks.
const engine = await Bun.file(join(root,'desktop/crates/app/apple/ConduitAppleModels.swift')).text()
async function stage(path:string,source:string) {
  const local = Bun.file(join(import.meta.dir,path))
  if (!await local.exists() || await local.text() !== source) await Bun.write(local,source)
}
await stage('macos/modules/ConduitAppleModels.swift',engine)
// A macOS-only #available condition would be unconditionally true on iOS.
const mobile = engine.replace(/available\(macOS (\d+\.\d+), \*\)/g,'available(macOS $1, iOS $1, *)')
if (mobile === engine || /available\(macOS [^,)]+, \*\)/.test(mobile)) throw Error('Check Apple availability guards')
await stage('ios/modules/ConduitAppleModels.swift',mobile)
await stage('ios/modules/AppleSession.swift',await Bun.file(join(import.meta.dir,'macos/modules/AppleSession.swift')).text())
