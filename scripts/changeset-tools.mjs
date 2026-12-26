import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {execFileSync,spawnSync} from 'node:child_process';
export const sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
export const git = (repo,args) => execFileSync('git',args,{cwd:repo,maxBuffer:256*1024*1024});
const split = buffer => buffer.toString().split('\0').filter(Boolean);
export function files(repo) {
  return [...new Set([...split(git(repo,['ls-files','-z'])),...split(git(repo,['ls-files','--others','--exclude-standard','-z']))])].sort();
}
export function patch(repo,base,allow=()=>true) {
  const changed=split(git(repo,['diff','--name-only','-z',base]));
  const added=split(git(repo,['ls-files','--others','--exclude-standard','-z']));
  const unexpected=[...changed,...added].filter(f=>!allow(f));
  if(unexpected.length) throw Error(`Review unexpected changes before preparing a patch: ${unexpected.join(', ')}`);
  const chunks=[git(repo,['diff','--binary','--full-index',base,'--',...changed])];
  for(const file of added) {
    const result=spawnSync('git',['diff','--no-index','--binary','--full-index','--','/dev/null',file],{cwd:repo,maxBuffer:64*1024*1024});
    if(result.status!==1 && result.status!==0) throw Error(result.stderr.toString());
    chunks.push(result.stdout);
  }
  return Buffer.concat(chunks);
}
export function hashes(repo,names) {
  return Object.fromEntries(names.filter(f=>fs.existsSync(path.join(repo,f))).map(f=>{
    if(!fs.lstatSync(path.join(repo,f)).isFile()) throw Error(`Only regular source files are supported: ${f}`);
    return [f,sha(fs.readFileSync(path.join(repo,f)))];
  }));
}
export function verifyHashes(repo,expected) {
  for(const [file,hash] of Object.entries(expected)) {
    if(path.isAbsolute(file)||file.split('/').includes('..')) throw Error(`Unsafe manifest path: ${file}`);
    if(sha(fs.readFileSync(path.join(repo,file)))!==hash) throw Error(`Source input differs from the prepared changeset: ${file}`);
  }
}
