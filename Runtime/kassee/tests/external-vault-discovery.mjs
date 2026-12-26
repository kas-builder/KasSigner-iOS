// Historical bodies are public native fixtures, not user transactions. No RPC,
// signing, wallet-store mutation, node acceptance claim or broadcast occurs.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
const file=path.resolve('KasSigner/Resources/Web/pkg/kassee_tx.js');
const r=await import(pathToFileURL(file));
r.initSync({module:fs.readFileSync(file.replace(/\.js$/,'_bg.wasm'))});
const fixtures=JSON.parse(fs.readFileSync(process.env.KASSIGNER_DISCOVERY_FIXTURES??'tmp/covenants-mainnet-migration/discovery-body-fixtures.json'));
assert.equal(fixtures.length,3);
let rejected=0;
for(const f of fixtures) {
 const verify=(parent,spend,id=f.id)=>JSON.parse(r.verify_external_vault_pending(f.root,JSON.stringify(parent),JSON.stringify(spend),id));
 const candidate=verify(f.parent,f.spend);
 assert.deepEqual(candidate,f.expected);
 const historical=JSON.parse(r.inspect_external_vault_pending(f.root,JSON.stringify(f.parent),JSON.stringify(f.spend),f.id));
 assert.deepEqual(historical,candidate);
 for(const network of ['mainnet','testnet-10']) {
  const encoded=JSON.parse(r.inspect_external_vault_pending_for_network(f.root,JSON.stringify(f.parent),JSON.stringify(f.spend),f.id,network));
  const prefix=network==='mainnet'?'kaspa:':'kaspatest:';
  assert.ok(encoded.pending_address.startsWith(prefix));assert.ok(encoded.destination_address.startsWith(prefix));
  assert.equal(encoded.transaction_id,candidate.transaction_id);assert.equal(encoded.source_outpoint,candidate.source_outpoint);
  assert.equal(JSON.parse(r.decode_address(encoded.pending_address)).payload,JSON.parse(r.decode_address(candidate.pending_address)).payload);
  assert.equal(encoded.pending_block_daa_score,undefined);
 }
 assert.throws(()=>r.inspect_external_vault_pending_for_network(f.root,JSON.stringify(f.parent),JSON.stringify(f.spend),f.id,'testnet-11'),/network/);rejected++;
 assert.equal(historical.pending_block_daa_score,undefined,'Historical proof must not invent live-node evidence');
 assert.equal(candidate.pending_block_daa_score,undefined,'Body verification alone cannot claim node verification');
 assert.ok(candidate.destination_address.startsWith('kaspatest:'));
 assert.ok(candidate.pending_address.startsWith('kaspatest:'));
 for(const mutate of [
  t=>{delete t.lockTime;},t=>{delete t.inputs[0].sequence;},t=>{delete t.payload;},t=>{delete t.subnetworkId;},
  t=>{t.outputs[0].amount--;},t=>{t.inputs[0].previousOutpoint.index++;},
  t=>{delete t.outputs[0].covenant;},t=>{t.outputs[0].covenant.covenantId='00'.repeat(32);},
  t=>{t.inputs[0].signatureScript='00';},t=>{t.version=2;},
 ]) {const body=structuredClone(f.spend);mutate(body);assert.throws(()=>verify(f.parent,body));rejected++;}
 const wrongParent=structuredClone(f.parent);wrongParent.outputs[0].amount++;
 assert.throws(()=>verify(wrongParent,f.spend),/source transaction ID mismatch/);rejected++;
 assert.throws(()=>verify(f.parent,f.spend,'00'.repeat(32)),/transaction ID mismatch/);rejected++;
}
assert.equal(typeof r.verify_external_vault_pending_on_node,'function');
assert.equal(typeof r.verify_external_vault_pending_on_node_for_network,'function');
console.log(`PASS: ${fixtures.length} source/transition proofs match pinned native fixtures; ${rejected} incomplete or forged candidates rejected. Live-node gate tested natively with controlled UTXOs, not a live network.`);
