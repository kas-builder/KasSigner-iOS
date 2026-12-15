import fs from 'node:fs';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {root,versions} from './toolchain.mjs';
import {git,files,patch,hashes,sha,verifyHashes} from './changeset-tools.mjs';
const args=process.argv.slice(2);
const value=flag=>args.includes(flag)?args[args.indexOf(flag)+1]:undefined;
const m5=value('--m5-source');
if(!m5) throw Error('Usage: node scripts/prepare-changeset.mjs --m5-source /path/to/firmware-checkout');
const firmware=path.resolve(m5);
const base=git(root,['rev-parse','main']).toString().trim();
const stamp=new Date().toISOString().replace(/[:.]/g,'-');
fs.mkdirSync(path.join(root,'output'),{recursive:true});
const out=path.join(root,'output',`covenant-candidate-${stamp}-${process.pid}`);
fs.mkdirSync(out);
const provenance=JSON.parse(fs.readFileSync(path.join(root,'Runtime/kassee/tests/firmware-source.json')));
verifyHashes(firmware,provenance.files);
const iosAllow=f=>f==='.gitignore'||f==='README.md'||/^(KasSigner(?:Tests|\.xcodeproj)?|Runtime|scripts|docs|Tests)\//.test(f);
const firmwareAllow=f=>/^(bootloader\/src\/|tests\/host-wallet\/|docs\/(?:COVENANT_CHANGE_RECORD|BUILD_FLASH_GUIDE)\.md$)/.test(f)&&/\.(rs|toml|lock|md)$/.test(f);
const iosPatch=patch(root,base,iosAllow);
const firmwarePatch=patch(firmware,provenance.baseRevision,firmwareAllow);
fs.writeFileSync(path.join(out,'ios-changes.patch'),iosPatch);
fs.writeFileSync(path.join(out,'m5-companion.patch'),firmwarePatch);
const source=path.join(out,'source');fs.mkdirSync(source);
const archive=path.join(out,'main-source.tar');
git(root,['archive','--format=tar','--output',archive,base]);
execFileSync('tar',['-xf',archive,'-C',source]);
// Stop Git discovering the real checkout above this source-only snapshot.
const env={...process.env,GIT_CEILING_DIRECTORIES:out};delete env.GIT_DIR;delete env.GIT_WORK_TREE;
execFileSync('git',['apply','--check',path.join(out,'ios-changes.patch')],{cwd:source,env});
execFileSync('git',['apply',path.join(out,'ios-changes.patch')],{cwd:source,env});
const expected=hashes(root,files(root));
verifyHashes(source,expected);
const host=path.join(out,'firmware-host-source');
for(const file of Object.keys(provenance.files)) {
  const target=path.join(host,file);fs.mkdirSync(path.dirname(target),{recursive:true});
  fs.copyFileSync(path.join(firmware,file),target);
}
verifyHashes(host,provenance.files);
const manifest={version:1,createdAt:new Date().toISOString(),status:'awaiting validation and on-device checks',
  ios:{baseRevision:base,patchSHA256:sha(iosPatch),files:expected,sourceSHA256:sha(JSON.stringify(expected))},
  firmware:{baseRevision:provenance.baseRevision,patchSHA256:sha(firmwarePatch),files:provenance.files,
    note:'Minimal public host-test source snapshot; not a flashable firmware build.'},toolchain:versions,
  manualDeviceValidation:'pending'};
fs.writeFileSync(path.join(out,'changeset.json'),JSON.stringify(manifest,null,2)+'\n');
console.log(`Prepared ${Object.keys(expected).length} app source inputs, both patches, and matching firmware host sources in:\n${out}`);
console.log('No Git index, branch, commit, or remote was changed. The clean main archive plus patch matches every prepared source hash.');
