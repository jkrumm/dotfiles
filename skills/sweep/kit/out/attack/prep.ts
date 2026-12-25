// prep.ts: writes every open @TAG@ row to rows/ and open.json, and refreshes one read tree per repo
import {YAML} from 'bun'; import {mkdirSync,writeFileSync,existsSync,readFileSync,readdirSync} from 'fs';
const A='@DIR@/out/attack/', R='@ROOT@/', W='@DIR@/wt/attack-land/';
const g=(d:string,...a:string[])=>{const p=Bun.spawnSync(['git','-C',d,...a]);return {ok:p.exitCode===0,out:p.stdout.toString(),err:p.stderr.toString()}};
const repos=readdirSync(R).filter(r=>existsSync(R+r+'/.git'));
mkdirSync(W,{recursive:true}); mkdirSync(A+'rows',{recursive:true}); const rows:any={};
for(const r of repos){ const f=g(R+r,'fetch','-q','origin'); if(!f.ok) console.log('FETCH',r,f.err);
 const w=W+r; if(!existsSync(w)){const x=g(R+r,'worktree','add','-q','--detach',w,'origin/HEAD'); if(!x.ok) console.log('WT',r,x.err)} else {const x=g(w,'checkout','-q','--detach','origin/HEAD'); if(!x.ok)console.log('CO',r,x.err)}
 for(const p of g(w,'ls-files','docs/plan').out.split('\n').filter(f=>f.endsWith('.yaml')&&!f.includes('/done/'))){ const k=p.split('/').pop()!.replace('.yaml',''); if(!k.startsWith('@TAG@-'))continue; const t=readFileSync(w+'/'+p,'utf8'); let y:any={}; try{y=YAML.parse(t)}catch(e){console.log('YAML',r,p)} writeFileSync(A+'rows/'+k+'.yaml',t);
  const files=[...new Set([...t.matchAll(/[\w@.\/-]+\/[\w@.-]+\.(?:tsx?|m?js|swift|go|sh|py|css|ya?ml|json|md|astro|sql|toml)|Makefile/g)].map(m=>m[0]))].filter(f=>!/AGENTS|changes/.test(f));
  rows[k]={repo:r,path:p,prio:y.prio??0,seat:JSON.stringify(y.seat??y.lead??y.model??null),after:y.after||[],title:y.title,files}; } }
writeFileSync(A+'open.json',JSON.stringify(rows,null,1)); console.log(Object.keys(rows).length);
