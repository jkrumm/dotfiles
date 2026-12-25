#!/usr/bin/env bun
// report.ts: report.md from packets/, read/*.json, faults.json (what was done about each fault) and notes.md
import {readdirSync,readFileSync,existsSync,writeFileSync} from 'node:fs'
const O='@DIR@/out/ships', J=(f:string)=>JSON.parse(readFileSync(f,'utf8'))
const done=(existsSync(O+'/faults.json')?J(O+'/faults.json'):{}), keys=readdirSync(O+'/packets').sort(), read=keys.filter(k=>existsSync(O+'/read/'+k+'.json'))
const c=(s:any,n=170)=>{const t=String(s??'').replace(/\|/g,'/').replace(/\s+/g,' ');return t.length>n?t.slice(0,n)+' …':t}
const fid=(f:any)=>f.id.startsWith(f.key)?f.id:f.key+"#"+f.id
const fs:any[]=[]; let raised=0,refuted=0
const rows=read.map(k=>{const r=J(O+'/read/'+k+'.json'), jf=O+'/read/'+k+'.judge.json', j=existsSync(jf)?J(jf).judged:[]
  raised+=r.faults.length; for(const f of r.faults){const v=j.find((x:any)=>x.id===f.id); if(v?.verdict==='refuted')refuted++; else fs.push({key:k,...f,severity:v?.severity??f.severity,verdict:v?.verdict??'not judged'})}
  return '| '+[k,r.whole,r.acceptance,fs.filter(f=>f.key===k).length,c(r.gain_promised),c(r.gain_measured)].join(' | ')+' |'})
const cl:Record<string,number>={}; for(const f of fs)cl[f.class]=(cl[f.class]??0)+1
writeFileSync(O+'/report.md',['# Shipped sweep changes, read a second time','',new Date().toLocaleString('sv')+'. Shipped '+keys.length+', read '+read.length+(keys.length>read.length?' (waiting: '+keys.filter(k=>!read.includes(k)).join(', ')+')':'')+'. Faults raised '+raised+', refuted '+refuted+', standing '+fs.length+' in '+new Set(fs.map(f=>f.key)).size+' changes ('+['high','medium','low'].map(s=>s+' '+fs.filter(f=>f.severity===s).length).join(', ')+').','',
existsSync(O+'/notes.md')?readFileSync(O+'/notes.md','utf8'):'','## Faults','','| Change | Severity | Verdict | Class | Fault | What was done |','|-|-|-|-|-|-|',...fs.map(f=>'| '+[f.key,f.severity,f.verdict,c(f.class),c(f.title),done[fid(f)]??'OPEN: not handled yet'].join(' | ')+' |'),'','Classes: '+Object.entries(cl).sort((a,b)=>b[1]-a[1]).map(([k,n])=>k+' '+n).join(', '),'',
'## Changes','','| Change | Row done | Acceptance | Faults | Gain promised | Gain measured |','|-|-|-|-|-|-|',...rows,''].join('\n'))
console.log(keys.length,read.length,fs.length, fs.filter(f=>!done[fid(f)]).map(fid).join(' '))
