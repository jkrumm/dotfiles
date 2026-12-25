// bun land.ts <repo> <key>[:i,j skips edits i,j]... : applies edits of <unit>.json to the row files, on newest master, checks, commits, pushes
import {YAML} from 'bun'; import {readFileSync,writeFileSync,readdirSync,existsSync} from 'fs';
const A='@DIR@/out/attack/'; const [repo,...specs]=process.argv.slice(2); const w='@DIR@/wt/attack-land/'+repo;
const sh=(...c:string[])=>{const p=Bun.spawnSync(c,{cwd:w});return {rc:p.exitCode,out:p.stdout.toString()+p.stderr.toString()}};
const must=(...c:string[])=>{const r=sh(...c); if(r.rc){console.log('FAIL',c.join(' '),r.out);process.exit(1)} return r.out};
const V:any={}; for(const f of readdirSync(A).filter(f=>/^u-\d+\.json$/.test(f))) for(const r of JSON.parse(readFileSync(A+f,'utf8')).rows) V[r.key]=r;
const over:any=existsSync(A+'override.json')?JSON.parse(readFileSync(A+'override.json','utf8')):{};
if(sh('git','status','--porcelain').out.trim()){console.log('DIRTY',repo);process.exit(1)}
must('git','fetch','-q','origin'); must('git','checkout','-q','--detach','origin/HEAD');
const def=must('git','symbolic-ref','--short','refs/remotes/origin/HEAD').trim().replace('origin/','');
let n=0; for(const s of specs){const [k,sk]=s.split(':'); const skip=(sk||'').split(',').filter(Boolean).map(Number);
 const p=must('git','ls-files','docs/plan').split('\n').find(f=>f.endsWith('/'+k+'.yaml')&&!f.includes('/done/')); if(!p){console.log('GONE',k);continue}
 let t=readFileSync(w+'/'+p,'utf8'); let bad=false; const ed=over[k]??V[k].edits.filter((_:any,i:number)=>!skip.includes(i));
 ed.forEach((e:any,i:number)=>{const c=t.split(e.old).length-1; if(c!==1){console.log('ANCHOR',k,i,c,JSON.stringify(e.old.slice(0,80)));bad=true;return} t=t.replace(e.old,()=>e.new)});
 if(bad)continue; try{YAML.parse(t)}catch(e){console.log('YAML',k,String(e));continue} writeFileSync(w+'/'+p,t.endsWith('\n')?t:t+'\n'); n++;}
if(!n){console.log(repo,'nothing');process.exit(0)}
const c=sh('factory','plan','check'); console.log(c.rc?'CHECK RED':'check ok',c.rc?c.out.slice(-1500):''); if(c.rc)process.exit(1);
if(process.env.DRY){console.log(must('git','diff'));must('git','checkout','-q','.');process.exit(0)}
must('git','add','docs/plan'); const nm='@ROOT@/'+repo+'/node_modules'; const ln=existsSync(nm)&&!existsSync(w+'/node_modules'); if(ln) sh('ln','-s',nm,w+'/node_modules'); process.on('exit',()=>{if(ln)Bun.spawnSync(['rm',w+'/node_modules'])}); must('git','commit','-qm','docs: correct '+n+' sweep row'+(n>1?'s':'')+' after an attack on '+(n>1?'them':'it'));
let ok=false; for(let i=0;i<4&&!ok;i++){const r=sh('git','push','-q','origin','HEAD:'+def); ok=!r.rc; if(!ok){console.log(r.out.slice(-600)); must('git','fetch','-q','origin'); must('git','rebase','-q','origin/'+def)}}
console.log(repo,ok?'pushed':'NOT PUSHED',n,must('git','rev-parse','--short','HEAD').trim());
