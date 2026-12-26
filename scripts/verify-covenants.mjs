import fs from 'node:fs';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {root,checkTools} from './toolchain.mjs';
import {sha,verifyHashes} from './changeset-tools.mjs';
const args=process.argv.slice(2), value=flag=>args.includes(flag)?args[args.indexOf(flag)+1]:undefined;
const manifestPath=value('--source-manifest'), m5=value('--m5-source'), destination=value('--ios-destination');
const runtimeOnly=args.includes('--runtime-only');
if(!manifestPath||!m5||(!runtimeOnly&&!destination)) throw Error('Usage: node scripts/verify-covenants.mjs --source-manifest ../changeset.json --m5-source ../firmware-host-source --ios-destination "platform=iOS Simulator,id=..." [--runtime-only]');
const manifest=JSON.parse(fs.readFileSync(path.resolve(manifestPath)));
const firmware=path.resolve(m5), stamp=new Date().toISOString().replace(/[:.]/g,'-');
fs.mkdirSync(path.join(root,'tmp'),{recursive:true});
const out=path.join(root,'tmp',`covenant-validation-${stamp}-${process.pid}`);fs.mkdirSync(out);
const report={startedAt:new Date().toISOString(),scope:runtimeOnly?'runtime and firmware host only':'full automated gate',status:'running',
  sourceSHA256:manifest.ios.sourceSHA256,manualDeviceValidation:'pending',steps:[],artifacts:out};
const reportFile=path.join(out,'report.json');
const save=()=>fs.writeFileSync(reportFile,JSON.stringify(report,null,2)+'\n');
const env={...process.env,WASM_PACK_NO_CHECK_FOR_UPDATES:'1',CARGO_NET_OFFLINE:'true',CARGO_INCREMENTAL:'0',CARGO_TARGET_DIR:path.join(out,'rust-target'),
  KASSIGNER_HOST_SIGNER:path.join(out,'m5-target/debug/vault-host-signer'),
  KASSIGNER_HARDWARE_CONTEXT_RESULTS:path.join(out,'hardware-context.json'),
  KASSIGNER_DISCOVERY_FIXTURES:path.join(out,'discovery-fixtures.json'),
  KASSIGNER_HISTORY_CASES:path.join(out,'mainnet-history.json')};
delete env.RUSTFLAGS;delete env.CARGO_ENCODED_RUSTFLAGS;delete env.RUSTC_WRAPPER;delete env.RUSTC_WORKSPACE_WRAPPER;
function run(name,cmd,argv) {
  const log=path.join(out,`${String(report.steps.length+1).padStart(2,'0')}-${name}.log`);
  const step={name,command:[cmd,...argv],log,status:'running',startedAt:new Date().toISOString()};report.steps.push(step);save();
  console.log(`RUN ${name} (${log})`);
  const fd=fs.openSync(log,'wx');
  let result;try { result=spawnSync(cmd,argv,{cwd:root,env,stdio:['ignore',fd,fd]}); } finally { fs.closeSync(fd); }
  step.finishedAt=new Date().toISOString();step.status=result.status===0?'passed':'failed';
  step.summary=fs.readFileSync(log,'utf8').split('\n').filter(line=>/PASS:|test result:|Executed \d+ tests|\*\*.*SUCCEEDED/.test(line));save();
  if(result.status!==0) { console.error(fs.readFileSync(log,'utf8').split('\n').slice(-25).join('\n'));throw Error(`${name} failed. See ${log}${result.error?`: ${result.error.message}`:''}`); }
  console.log(`PASS ${name}`);
}
try {
  report.tools=checkTools({ios:!runtimeOnly});
  verifyHashes(root,manifest.ios.files);
  const pinned=JSON.parse(fs.readFileSync(path.join(root,'Runtime/kassee/tests/firmware-source.json')));
  if(JSON.stringify(pinned.files)!==JSON.stringify(manifest.firmware.files)) throw Error('Prepared firmware provenance does not match the application manifest.');
  verifyHashes(firmware,pinned.files);
  // Xcode copies Web as a folder: reject local backups or unexpected resources.
  const web=path.join(root,'KasSigner/Resources/Web');
  for(const entry of fs.readdirSync(web,{recursive:true,withFileTypes:true})) if(entry.isFile()) {
    const relative=path.relative(root,path.join(entry.parentPath,entry.name)).split(path.sep).join('/');
    if(!Object.hasOwn(manifest.ios.files,relative)) throw Error(`Unexpected bundled Web resource: ${relative}. Use the prepared clean source snapshot.`);
  }
  report.runtimeSHA256=sha(fs.readFileSync(path.join(web,'pkg/kassee_tx_bg.wasm')));save();
  run('runtime-source-rebuild','bash',['Runtime/kassee/build.sh','release','--check']);
  run('runtime-native','cargo',['test','--offline','--locked','--manifest-path','Runtime/kassee/Cargo.toml']);
  const hostManifest=path.join(firmware,'tests/host-wallet/Cargo.toml');
  const hostTarget=path.join(out,'m5-target');
  run('firmware-host-tests','cargo',['test','--offline','--locked','--manifest-path',hostManifest,'--target-dir',hostTarget]);
  run('firmware-host-build','cargo',['build','--offline','--locked','--manifest-path',hostManifest,'--bin','vault-host-signer','--target-dir',hostTarget]);
  run('firmware-context','node',['Runtime/kassee/tests/hardware-vault-context.mjs',env.KASSIGNER_HOST_SIGNER,env.KASSIGNER_HARDWARE_CONTEXT_RESULTS]);
  run('pinned-consensus','cargo',['test','--offline','--locked','--manifest-path','Runtime/kassee/consensus-tests/Cargo.toml','--','--include-ignored']);
  for(const name of ['versioned-vaults','funding-policy-validation','hardware-funding-network','network-standard-signing','mainnet-construction','external-vault-discovery','vault-spend-verifier','post-vault-spends'])
    run(name,'node',[`Runtime/kassee/tests/${name}.mjs`]);
  run('hardware-transport','node',['Runtime/kassee/tests/hardware-vault-transport.mjs','KasSigner/Resources/Web/pkg/kassee_tx.js',env.KASSIGNER_HOST_SIGNER]);
  run('bundle-bridge-integrity','node',['scripts/verify-runtime.mjs']);
  if(!runtimeOnly) {
    run('ios-regressions','xcodebuild',['test','-project','KasSigner.xcodeproj','-scheme','KasSigner','-destination',destination,
      '-derivedDataPath',path.join(out,'ios-tests'),'-parallel-testing-enabled','NO','CODE_SIGNING_ALLOWED=YES','CODE_SIGN_IDENTITY=-']);
    run('ios-release','xcodebuild',['build','-project','KasSigner.xcodeproj','-scheme','KasSigner','-configuration','Release',
      '-destination','generic/platform=iOS Simulator','-derivedDataPath',path.join(out,'ios-release'),'CODE_SIGNING_ALLOWED=NO']);
  }
  verifyHashes(root,manifest.ios.files);verifyHashes(firmware,pinned.files);
  report.status='passed';report.finishedAt=new Date().toISOString();save();
  console.log(`PASS: ${report.scope}. Report: ${reportFile}\nPhysical-device and live-node checks remain manual; no transaction was broadcast.`);
} catch(error) {
  report.status='failed';report.error=error.message;report.finishedAt=new Date().toISOString();save();
  console.error(error.message);process.exitCode=1;
}
