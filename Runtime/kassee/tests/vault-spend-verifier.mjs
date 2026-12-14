// Exercise the exact verifier called by the app after local or M5 signing.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
const file=path.resolve('KasSigner/Resources/Web/pkg/kassee_tx.js');
const r=await import(pathToFileURL(file));
r.initSync({module:fs.readFileSync(file.replace(/\.js$/,'_bg.wasm'))});
const decode=w=>JSON.parse(Buffer.from(Buffer.from(w,'hex').subarray(4).toString(),'hex').toString())[0];
const encode=o=>Buffer.concat([Buffer.from('PSKB'),Buffer.from(Buffer.from(JSON.stringify([o])).toString('hex'))]).toString('hex');
const fixtures=JSON.parse(fs.readFileSync(process.env.KASSIGNER_HARDWARE_CONTEXT_RESULTS??'tmp/covenants-mainnet-migration/hardware-vault-context-results.json'));
assert.equal(fixtures.length,123);
let valid=0,rejected=0;
for(const fixture of fixtures) {
 assert.equal(r.pskt_verify_protected_vault_approved_signature(fixture.merged),true,fixture.id);
 valid++;
 for(const mutate of [
  o=>{o.inputs[0].utxoEntry.scriptPublicKey='0000aa20'+'00'.repeat(32)+'87';},
  o=>{o.inputs[0].sequence=(o.inputs[0].sequence??0)+1;},
  o=>{o.global.fallbackLockTime=(o.global.fallbackLockTime??0)+1;},
  o=>{o.outputs[0].amount--;},
  o=>{o.outputs[0].scriptPublicKey='000020'+'00'.repeat(32)+'ac';},
  o=>{o.inputs[0].proprietaries.timeLockedClaim=false;o.inputs[0].proprietaries.protectedVaultV2Path='unsupported';},
  o=>{const sig=Object.values(o.inputs[0].partialSigs)[0];sig.schnorr=(sig.schnorr[0]==='0'?'1':'0')+sig.schnorr.slice(1);}
 ]) {const obj=decode(fixture.merged);mutate(obj);assert.throws(()=>r.pskt_verify_protected_vault_approved_signature(encode(obj)),fixture.id);rejected++;}
 const obj=decode(fixture.merged);
 if(obj.inputs[0].proprietaries.protectedVaultV2Path) {
  obj.inputs[0].proprietaries.protectedVaultV2Signer='00'.repeat(32);
  assert.throws(()=>r.pskt_verify_protected_vault_approved_signature(encode(obj)),/signer/);rejected++;
 }
}
console.log(`PASS: app broadcast verifier accepts ${valid} actual-firmware vault signatures; rejects ${rejected} changed scripts, paths, destinations, amounts or signatures.`);
