// Actual firmware host signing; public test seed only. No device or node access.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import {pathToFileURL} from 'node:url';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
const file=path.resolve('KasSigner/Resources/Web/pkg/kassee_tx.js');
const r=await import(pathToFileURL(file));
r.initSync({module:fs.readFileSync(file.replace(/\.js$/,'_bg.wasm'))});
const wallet=JSON.parse(r.restore_testnet10_wallet('abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about')).wallet;
const decode=w=>JSON.parse(Buffer.from(Buffer.from(w,'hex').subarray(4).toString(),'hex').toString())[0];
const encode=o=>Buffer.concat([Buffer.from('PSKB'),Buffer.from(Buffer.from(JSON.stringify([o])).toString('hex'))]).toString('hex');
const input={tx_id:'33'.repeat(32),index:0,amount:100_000_000,script_public_key:`20${JSON.parse(r.decode_address(wallet.receive_addresses[0])).payload}ac`,block_daa_score:1000,derivation_chain:'receive',derivation_index:0};
const cases=[], originals=new Map();
for(const kind of ['time1','time2','protected2','protected3']) {
 const d=JSON.parse(kind.startsWith('time') ? r.derive_time_locked_destination_versioned(wallet.kpub,0,wallet.receive_addresses[2],10000n,'testnet-10','03'.repeat(8),Number(kind.at(-1))) : r.derive_protected_vault_versioned(wallet.kpub,0,JSON.stringify([wallet.receive_addresses[2]]),wallet.receive_addresses[1],600n,true,'testnet-10',Number(kind.at(-1))));
 const wire=await r.create_versioned_vault_funding_pskb_with_utxos(JSON.stringify(wallet),JSON.stringify(d),50_000_000n,500_000n,JSON.stringify([input]));
 assert.equal(decode(wire).global.proprietaries.fundingNetwork,1);
 for(const network of [0,1]) {
  const obj=decode(wire);obj.global.proprietaries.fundingNetwork=network;
  const original=encode(obj), relay=r.pskt_relay_to_kspt_v2(original),id=`${kind}-${network}`;
  assert.equal(Buffer.from(relay,'hex')[4],6);assert.equal(Buffer.from(relay,'hex')[6],network);
  cases.push({id,relay,active:0,api:'multiaddr'});originals.set(id,{original,relay});
 }
 const bad=decode(wire);bad.global.proprietaries.fundingNetwork=2;
 assert.throws(()=>r.pskt_relay_to_kspt_v2(encode(bad)),/Invalid funding/);
}
const baseline=decode(originals.get('time2-1').original);
for(const [id,change] of [
 ['p2sh-input',o=>{o.inputs[0].utxoEntry.scriptPublicKey=o.outputs[0].scriptPublicKey;}],
 ['redeem-input',o=>{o.inputs[0].redeemScript='51';}],
 ['nonstandard-output',o=>{o.outputs[0].scriptPublicKey='000051';}],
 ['versioned-output',o=>{o.outputs[0].scriptPublicKey='0001'+o.outputs[0].scriptPublicKey.slice(4);}],
 ['payload',o=>{o.global.txPayload='01';}]
]) {const obj=structuredClone(baseline);change(obj);cases.push({id,relay:r.pskt_relay_to_kspt_v2(encode(obj)),active:0});}
for(const invalid of [null,true,'1',-1,2]) {
 const obj=structuredClone(baseline);obj.global.proprietaries.fundingNetwork=invalid;
 assert.throws(()=>r.pskt_relay_to_kspt_v2(encode(obj)),/Invalid funding/);
}
const v4=structuredClone(baseline);v4.global.proprietaries.kasSignerKSPTV4=true;
assert.throws(()=>r.pskt_relay_to_kspt_v2(encode(v4)),/requires KSPT v6/);
const reference=cases[1];
for(const [id,mutate] of [
 ['invalid-network',b=>{b[6]=2;}],['invalid-flags',b=>{b[5]=2;}],
 ['trailing-byte',b=>Buffer.concat([b,Buffer.from([0])])],
 ['truncated',b=>b.subarray(0,b.length-1)]
]) {let b=Buffer.from(reference.relay,'hex');b=mutate(b)??b;cases.push({id,relay:b.toString('hex'),active:0});}
const result=spawnSync(path.resolve(process.env.KASSIGNER_HOST_SIGNER??'tmp/covenants-mainnet-migration/m5-host-target/debug/vault-host-signer'),[],{input:JSON.stringify(cases),encoding:'utf8'});
assert.equal(result.status,0,result.stderr);
let accepted=0,rejected=0;
for(const response of JSON.parse(result.stdout)) {
 const original=originals.get(response.id);
 if(!original){assert.ok(response.error,response.id);rejected++;continue;}
 assert.ok(response.signed,JSON.stringify(response));
 const expected=decode(original.original),network=expected.global.proprietaries.fundingNetwork;
 assert.equal(response.review.network,network);
 const summary=JSON.parse(r.pskt_summary(original.original,network===1?'testnet-10':'mainnet'));
 // The SDK summary uses the pinned Rusty-compatible address codec as the oracle.
 assert.deepEqual(response.review.destinations,summary.outputs.map(o=>o.address));
 const merged=r.pskt_verify_and_merge_signed_kspt(response.signed,original.relay,original.original);
 assert.equal(r.pskt_verify_standard_signatures(merged),true);
 const changed=Buffer.from(response.signed,'hex');changed[6]^=1;
 assert.throws(()=>r.pskt_verify_and_merge_signed_kspt(changed.toString('hex'),original.relay,original.original),/does not match/);rejected++;
 const stripped=Buffer.from(response.signed,'hex');stripped[4]=3;
 const old=Buffer.concat([stripped.subarray(0,6),stripped.subarray(7)]);
 assert.throws(()=>r.pskt_verify_and_merge_signed_kspt(old.toString('hex'),original.relay,original.original),/does not match/);rejected++;
 accepted++;
}
console.log(`PASS: ${accepted} actual-firmware funding rounds/address comparisons; ${rejected} invalid or downgraded requests/returns rejected.`);
