import { expect, test } from 'bun:test'
import { sections } from '../blocks'

test('the core orders the answer, disclosures and source numbers', () => {
  const parts = sections([
    {kind:'reasoning',title:'thoughtFor',durationSeconds:0,body:'Group leaves'},
    {kind:'text',markdown:'A birch.'},
    {kind:'toolCalls',calls:[{name:'read',result:'Birch'},{name:'save',isError:true}]},
    {kind:'codeExecution',name:'Count',code:'1+1',output:'2'},
    {kind:'sources',sources:[{label:'Field guide'},{label:'Journal',snippet:'White bark'}]},
    {kind:'followUps',followUps:['More?']},
    {kind:'embeds'},
  ])
  expect(parts.map(p => p.kind)).toEqual(['reasoning','text','toolCalls','toolCalls','codeExecution','sources'])
  expect(parts[0].seconds).toBe('0')
  expect(new Set(parts.map(p => p.id)).size).toBe(parts.length)
  expect(parts[2].output).toBe('Birch')
  expect(parts[3].failed).toBe(true)
  expect(parts[4].body).toBe('1+1')
  expect(parts[5].sources[1]).toMatchObject({position:2,snippet:'White bark'})
})
