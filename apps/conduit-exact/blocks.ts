type Tool = {name?:string,arguments?:string,result?:string,pending?:boolean,isError?:boolean}
type Source = {label:string,snippet?:string,type?:string}
export type Block = {
  kind:string, markdown?:string, body?:string, title?:string, summary?:string,
  type?:string, durationSeconds?:number, pending?:boolean, isError?:boolean,
  error?:string, code?:string, language?:string, name?:string, output?:string,
  followUps?:string[], calls?:Tool[], sources?:Source[],
}

export function sections(blocks:Block[] = []) {
  const parts = []
  for (const [index,b] of blocks.entries()) {
    const kind = b.kind
    const base = {
      id:String(index),kind,title:'',label:'',body:'',output:'',error:'',
      seconds:'', pending:!!b.pending,failed:!!b.isError, count:0,
      sources:[] as {position:number,label:string,snippet:string}[],
    }
    switch (kind) {
      case 'text':
      case 'alert':
        if (b.markdown) parts.push({...base,body:b.markdown,title:b.type ?? ''})
        break
      case 'reasoning':
      case 'details':
        parts.push({...base,title:b.title ?? '',label:b.summary ?? '',body:b.body ?? '',
          seconds:b.durationSeconds == null ? '' : String(b.durationSeconds)})
        break
      case 'toolCalls':
        for (const [i,tool] of (b.calls ?? []).entries()) {
          parts.push({...base,id:index+'-'+i,label:tool.name ?? '',body:tool.arguments ?? '',
            output:tool.result ?? '',failed:!!tool.isError,pending:!!tool.pending})
        }
        break
      case 'codeExecution':
      case 'codeInterpreter':
        parts.push({...base,label:b.name || b.language || '',body:b.code ?? '',
          output:b.output ?? '',error:b.error ?? ''})
        break
      case 'sources': {
        const sources = (b.sources ?? []).map((s,i) => ({
          position:i+1,label:s.label,snippet:s.snippet ?? '',
        }))
        if (sources.length) parts.push({...base,count:sources.length,sources})
        break
      }
      case 'error':
        if (b.error) parts.push({...base,body:b.error,failed:true})
        break
    }
  }
  return parts
}
