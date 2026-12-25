#!/usr/bin/env bun
// pack.ts: one packet per shipped sweep row not packed yet: row, attack verdict, diff, lead log. Prints the new units as JSON.
import {$} from 'bun'
import {existsSync,mkdirSync,readdirSync,writeFileSync,readFileSync,statSync} from 'node:fs'
$.throws(false)
const R='@ROOT@',S='@DIR@',O=S+'/out/ships'
const git=async(r:string,...a:string[])=>(await $`git -C ${R+'/'+r} ${a}`.quiet()).stdout.toString()
mkdirSync(O+'/packets',{recursive:true}); mkdirSync(O+'/read',{recursive:true}); mkdirSync(S+'/wt/ships',{recursive:true})
const attack=new Map<string,any[]>()
for(const d of ['ships','attack']) if(existsSync(S+'/out/'+d)) for(const f of readdirSync(S+'/out/'+d).filter(f=>f.endsWith('.json'))){
  try{const j=JSON.parse(readFileSync(S+'/out/'+d+'/'+f,'utf8')); for(const r of j.rows??[]) if(r?.key){const a=attack.get(r.key)??[];a.push({from:d+'/'+f,...r});attack.set(r.key,a)}}catch{}}
const units:any[]=[]
for(const r of readdirSync(R)){
  if(!existsSync(R+'/'+r+'/.git'))continue
  if(process.argv[2]!=='--no-fetch') await $`git -C ${R+'/'+r} fetch -q origin`.quiet()
  const files=(await git(r,'ls-tree','-r','--name-only','origin/HEAD','docs/plan')).split('\n').filter(f=>/\/@TAG@[^/]*\/done\/.*\.yaml$/.test(f))
  const fresh=files.filter(f=>!existsSync(O+'/packets/'+f.split('/').pop()!.replace('.yaml','')+'/diff.patch'))
  if(!fresh.length)continue
  if(process.argv[2]==='--count'){units.push(...fresh.map(f=>r+':'+f.split('/').pop()!.replace('.yaml','')));continue}
  const wt=S+'/wt/ships/'+r
  if(existsSync(wt)) await $`git -C ${wt} checkout -q --detach origin/HEAD`.quiet(); else await $`git -C ${R+'/'+r} worktree add -q --detach ${wt} origin/HEAD`.quiet()
  for(const f of fresh){
    const key=f.split('/').pop()!.replace('.yaml',''),p=O+'/packets/'+key
    mkdirSync(p,{recursive:true})
    const row=await git(r,'show','origin/HEAD:'+f), issue=row.match(/^issue: (\d+)/m)?.[1]??'', outcome=row.match(/^outcome: (\S+)/m)?.[1]??''
    const [mv,mt]=(await git(r,'log','origin/HEAD','--diff-filter=AR','-1','--format=%H %ct','--',f)).trim().split(' ')
    // the ship is the run of commits before the move with the same committer second (one rebase), the move commit itself when it holds code
    const line=(await git(r,'log',mv!,'-25','--first-parent','--format=%H %ct %s')).trim().split('\n').map(l=>{const [h,t,...s]=l.split(' ');return{h:h!,t:+t!,s:s.join(' ')}})
    const other=row.match(/^repo: (\S+)/m)?.[1], cr=other&&other!==r&&existsSync(R+'/'+other+'/.git')?other:r // the row may build in another repo than its plan's
    let tree=wt
    if(cr!==r){ await $`git -C ${R+'/'+cr} fetch -q origin`.quiet(); tree=S+'/wt/ships/'+cr; if(existsSync(tree)) await $`git -C ${tree} checkout -q --detach origin/HEAD`.quiet(); else await $`git -C ${R+'/'+cr} worktree add -q --detach ${tree} origin/HEAD`.quiet() }
    const ship:string[]=[]; let how=cr===r?'same-second':'GUESS: the row builds in '+cr+', find its commits there'
    if(cr===r&&(await git(r,'show','--format=','--name-only',mv!)).split('\n').some(x=>x&&!x.startsWith('docs/plan/'))) ship.push(mv!)
    if(cr===r) for(const c of line.slice(1)){ if(Math.abs(c.t-Number(mt))>3||/^docs: move row/.test(c.s)) break; ship.push(c.h)}
    const later=(await git(r,'log',mv+'..origin/HEAD','--reverse','--format=%H %ct %s')).trim().split('\n').filter(Boolean).map(l=>{const [h,t,...s]=l.split(' ');return{h:h!,t:+t!,s:s.join(' ')}})
    const after:string[]=[]; if(cr===r) for(const c of later){ if(Math.abs(c.t-Number(mt))>3||/^docs: move row/.test(c.s))break; after.push(c.h)}
    if(cr===r&&!ship.length&&!after.length&&line[1]){how='GUESS: parent of the move commit; check it';ship.push(line[1].h)}
    ship.reverse(); ship.push(...after)
    writeFileSync(p+'/row.yaml',row)
    writeFileSync(p+'/row-history.txt',await git(r,'log','origin/HEAD','--follow','--format=== %h %ci %s','-p','--',f))
    writeFileSync(p+'/commits.txt','found by: '+how+'\n'+(await Promise.all(ship.map(h=>git(r,'show','--stat=160','--format=%H %ci%n%B',h)))).join('\n'))
    const diff=(await Promise.all(ship.map(h=>git(r,'show','--format=commit %H%n%B','-U12',h)))).join('\n'); writeFileSync(p+'/diff.patch',diff)
    writeFileSync(p+'/attack.json',JSON.stringify(attack.get(key)??[],null,1))
    // the lead's log: its words, its commands and the ends of their output
    const dir='@HOME@/.claude/projects/'+(R+'/').replace(/[^a-zA-Z0-9]/g,'-')+cr.replace(/[^a-zA-Z0-9]/g,'-')+'--claude-worktrees-factory-'+issue+'-'
    let log=''
    const arch='@HOME@/.local/share/factory/archive/'+issue+'/'
    const src:[string,string][]=[]
    for(const n of ['1','2','3'])if(issue){ const got=existsSync(arch+n)?readdirSync(arch+n).filter(x=>x.includes('.jsonl')):[]
      if(got.length)for(const j of got)src.push([arch+n+'/'+j,j.endsWith('.zst')?(await $`zstd -dc ${arch+n+'/'+j}`.quiet()).stdout.toString():readFileSync(arch+n+'/'+j,'utf8')])
      else if(existsSync(dir+n))for(const j of readdirSync(dir+n).filter(x=>x.endsWith('.jsonl')))src.push([dir+n+'/'+j,readFileSync(dir+n+'/'+j,'utf8')])}
    for(const [name,body] of src){ log+='\n##### '+name+'\n'
      for(const l of body.split('\n')){ let e:any; try{e=JSON.parse(l)}catch{continue}
        const c=e.message?.content; if(!c)continue; const ts=(e.timestamp??'').slice(11,19)
        if(typeof c==='string'){log+=`\n[${ts} ${e.type}] ${c.slice(0,3000)}\n`;continue}
        for(const b of c){ if(b.type==='text')log+=`\n[${ts} ${e.type}] ${b.text.slice(0,3000)}\n`
          if(b.type==='tool_use')log+=`\n[${ts} call ${b.name}] ${JSON.stringify(b.input).slice(0,1500)}\n`
          if(b.type==='tool_result'){const t=typeof b.content==='string'?b.content:(b.content??[]).map((x:any)=>x.text??'').join('\n');log+=`[${ts} result] ${t.length>1800?t.slice(0,500)+'\n ...cut... \n'+t.slice(-1300):t}\n`}}}}
    if(how.startsWith('GUESS')){ // not rebased: the commits before the move whose hash the lead's own log names
      const began=Math.min(...src.map(([,b])=>Date.parse(b.match(/"timestamp":"([^"]+)"/)?.[1]??'')).filter(Number.isFinite))||0
      const cand=cr===r?line.slice(1):(await git(cr,'log','origin/HEAD','-80','--first-parent','--format=%H %ct %s')).trim().split('\n').map(l=>{const [h,t,...s]=l.split(' ');return{h:h!,t:+t!,s:s.join(' ')}})
      const own:string[]=[]; for(const c of cand){ if(/^docs: move row/.test(c.s))continue; if(!log.includes(c.h.slice(0,7))||c.t*1000<began)continue
        if((await git(cr,'show','--format=','--name-only',c.h)).split('\n').some(x=>x&&!x.startsWith('docs/plan/')))own.push(c.h)}
      if(own.length){how='named in the lead log';ship.splice(0,ship.length,...own.reverse())
        writeFileSync(p+'/commits.txt','found by: '+how+'\n'+(await Promise.all(ship.map(h=>git(cr,'show','--stat=160','--format=%H %ci%n%B',h)))).join('\n'))
        writeFileSync(p+'/diff.patch',(await Promise.all(ship.map(h=>git(cr,'show','--format=commit %H%n%B','-U12',h)))).join('\n'))}}
    writeFileSync(p+'/lead.log',log)
    units.push({key,repo:cr,issue,outcome,at:new Date(Number(mt)*1000).toISOString(),how,commits:ship.map(h=>h.slice(0,9)),diffLines:diff.split('\n').length,logKB:Math.round(log.length/1024),attacked:(attack.get(key)??[]).map(a=>a.verdict),tree})
  }
}
if(process.argv[2]==='--count'){console.log(JSON.stringify([...new Map(units.map((u:string)=>[u.split(':')[1],u])).values()]));process.exit(0)}
writeFileSync(O+'/last-units.json',JSON.stringify(units,null,1)); console.log(JSON.stringify(units,null,1))
