import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {fileURLToPath} from 'node:url';
import {execFileSync} from 'node:child_process';
export const root = fileURLToPath(new URL('../', import.meta.url));
export const versions = JSON.parse(fs.readFileSync(path.join(root, 'Runtime/kassee/toolchain-versions.json')));
const version = (file, args=['--version']) => execFileSync(file, args, {encoding:'utf8', stdio:['ignore','pipe','pipe']}).trim();
export function bindgenPath() {
  const cached = path.join(os.homedir(), process.platform === 'darwin' ? 'Library/Caches/.wasm-pack' : '.cache/.wasm-pack', `wasm-bindgen-cargo-install-${versions.wasmBindgen}`, 'wasm-bindgen');
  const candidates = process.env.KASSIGNER_WASM_BINDGEN ? [process.env.KASSIGNER_WASM_BINDGEN] : ['wasm-bindgen', cached];
  for (const candidate of candidates) {
    try { if (version(candidate) === `wasm-bindgen ${versions.wasmBindgen}`) return candidate; } catch {}
  }
  throw Error(`wasm-bindgen ${versions.wasmBindgen} is required. Install/configure it manually or set KASSIGNER_WASM_BINDGEN; this build installs nothing.`);
}
export function checkTools({ios=false}={}) {
  const actual = {node:process.versions.node, rustc:version('rustc'), cargo:version('cargo'), wasmPack:version('wasm-pack'), wasmBindgen:version(bindgenPath()), wasmOpt:version('wasm-opt')};
  const requireVersion = (ok, name, expected) => { if (!ok) throw Error(`${name} must match ${expected}; found ${actual[name]}. See Runtime/README.md. No tools were installed.`); };
  requireVersion(actual.node === versions.node,'node',versions.node);
  requireVersion(actual.rustc.startsWith(`rustc ${versions.rustc} `),'rustc',versions.rustc);
  requireVersion(actual.cargo.startsWith(`cargo ${versions.cargo} `),'cargo',versions.cargo);
  requireVersion(actual.wasmPack === `wasm-pack ${versions.wasmPack}`,'wasmPack',versions.wasmPack);
  requireVersion(actual.wasmOpt === `wasm-opt version ${versions.wasmOpt}`,'wasmOpt',versions.wasmOpt);
  if (!version('rustup',['target','list','--installed']).split('\n').includes('wasm32-unknown-unknown')) throw Error('Install the wasm32-unknown-unknown target manually before building.');
  if (ios) {
    actual.xcode = version('xcodebuild',['-version']);
    requireVersion(actual.xcode === `Xcode ${versions.xcode}\nBuild version ${versions.xcodeBuild}`,'xcode',`${versions.xcode} (${versions.xcodeBuild})`);
  }
  return actual;
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { console.log(process.argv.includes('--bindgen') ? bindgenPath() : JSON.stringify(checkTools({ios:process.argv.includes('--ios')}),null,2)); }
  catch (error) { console.error(error.message); process.exitCode=1; }
}
