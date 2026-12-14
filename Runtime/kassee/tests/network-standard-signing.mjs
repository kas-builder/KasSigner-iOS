// Offline SDK-to-firmware round trips using published BIP39 test vectors only.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {spawnSync} from 'node:child_process';
const file=path.resolve('KasSigner/Resources/Web/pkg/kassee_tx.js');
const r=await import(pathToFileURL(file));
r.initSync({module:fs.readFileSync(file.replace(/\.js$/,'_bg.wasm'))});
const initialWallet=JSON.parse(r.restore_testnet10_wallet('abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about')).wallet;
const wallet=JSON.parse(r.extend_addresses(JSON.stringify(initialWallet),493,493,'testnet-10'));
const decode=w=>JSON.parse(Buffer.from(Buffer.from(w,'hex').subarray(4).toString(),'hex').toString())[0];
const encode=o=>Buffer.concat([Buffer.from('PSKB'),Buffer.from(Buffer.from(JSON.stringify([o])).toString('hex'))]).toString('hex');
const cases=[], originals=new Map();let rejected=0;
for(const chain of [0,1]) for(const index of [0,19,20,511,512,65535,0x7fffffff]) for(const max of [false,true]) {
 const key=r.derive_vault_signing_public_key(wallet.kpub,chain,index);
 const utxo={tx_id:'33'.repeat(32),index:0,amount:100_000_000,script_public_key:`20${key}ac`,block_daa_score:1000,derivation_chain:chain?'change':'receive',derivation_index:index};
 const builderInput=index<=512?utxo:{...utxo,script_public_key:`20${r.derive_vault_signing_public_key(wallet.kpub,chain,0)}ac`,derivation_index:0};
 let initial=await r.create_send_pskb_with_utxos(JSON.stringify(wallet),'standard',JSON.stringify([{address:wallet.receive_addresses[9],amount_sompi:50_000_000}]),0n,100,max,'[]',JSON.stringify([builderInput]));
 if(index>512){const o=decode(initial);o.inputs[0].utxoEntry.scriptPublicKey=`000020${key}ac`;o.inputs[0].proprietaries.kasSignerDerivation.index=index;initial=encode(o);}
 const original=r.pskt_prepare_network_signing(initial,JSON.stringify(wallet),1);
 const a=decode(initial), b=decode(original);const metadata=b.global.proprietaries; b.global.proprietaries=a.global.proprietaries;assert.deepEqual(b,a,'Preparation changes metadata only');
 const relay=r.pskt_relay_to_kspt_v2(original); assert.equal(Buffer.from(relay,'hex')[4],7);assert.equal(Buffer.from(relay,'hex')[6],1);
 assert.deepEqual(metadata.networkSigningPaths[0],[chain+1,index]);
 const id=`${chain}-${index}-${max}`;cases.push({id,relay,active:0});originals.set(id,{original,relay});
 if(index==20&&!max&&chain==0) {
  for(const active of [1,null])cases.push({id:`wrong-active-${active}`,relay,active});
  for(const api of ['raw','response'])cases.push({id:`raw-${api}`,relay,active:0,api});
  // One input and two outputs: path block is the final 15 bytes.
  for(const [name,mutate] of [
   ['wrong-input-path',b=>{b.writeUInt32LE(21,b.length-14);}],
   ['wrong-change-path',b=>{b.writeUInt32LE(21,b.length-4);}],
   ['invalid-input-chain',b=>{b[b.length-15]=0;}],
   ['receive-output-chain',b=>{b[b.length-5]=1;}],
   ['hardened-index',b=>{b.writeUInt32LE(0x80000000,b.length-14);}],
   ['network',b=>{b[6]=2;}],['flags',b=>{b[5]=2;}],
   ['trailing',b=>Buffer.concat([b,Buffer.from([0])])],['truncated',b=>b.subarray(0,b.length-1)]
  ]) {let b=Buffer.from(relay,'hex');b=mutate(b)??b;cases.push({id:name,relay:b.toString('hex'),active:0});}
  for(const mutate of [o=>o.inputs[0].proprietaries.kasSignerDerivation.index++,o=>o.outputs[1].proprietaries.kasSignerDerivation.index++,o=>o.global.proprietaries.fundingNetwork=0]) {
   const o=decode(original);mutate(o);assert.throws(()=>r.pskt_prepare_network_signing(encode(o),JSON.stringify(wallet),1));rejected++;
  }
 }
}
// Full eight-input transaction with mixed chains and a change index above v4's range.
{
 const w={...wallet,next_change_index:512};
 const inputs=Array.from({length:8},(_,i)=>({tx_id:(i+10).toString(16).padStart(2,'0').repeat(32),index:0,amount:100_000_000,script_public_key:`20${r.derive_vault_signing_public_key(w.kpub,i%2,20+i)}ac`,block_daa_score:1000,derivation_chain:i%2?'change':'receive',derivation_index:20+i}));
 const initial=await r.create_send_pskb_with_utxos(JSON.stringify(w),'standard',JSON.stringify([{address:w.receive_addresses[9],amount_sompi:50_000_000}]),0n,100,false,'[]',JSON.stringify(inputs));
 const original=r.pskt_prepare_network_signing(initial,JSON.stringify(w),1),relay=r.pskt_relay_to_kspt_v2(original);
 assert.deepEqual(decode(original).global.proprietaries.networkSigningPaths.at(-1),[2,512]);
 cases.push({id:'eight-inputs',relay,active:0});originals.set('eight-inputs',{original,relay});
 const b=Buffer.from(relay,'hex');b.writeUInt32LE(28,b.length-14);cases.push({id:'wrong-last-input',relay:b.toString('hex'),active:0});
}
// Funding uses the same standard-input path verification, including high indices.
for(const kind of ['time','protected'])for(const index of [20,512]) {
 const descriptor=JSON.parse(kind==='time'?r.derive_time_locked_destination_versioned(wallet.kpub,0,wallet.receive_addresses[2],10000n,'testnet-10','03'.repeat(8),2):r.derive_protected_vault_versioned(wallet.kpub,0,JSON.stringify([wallet.receive_addresses[2]]),wallet.receive_addresses[1],600n,true,'testnet-10',3));
 const key=r.derive_vault_signing_public_key(wallet.kpub,0,index);
 const utxo={tx_id:'44'.repeat(32),index:0,amount:100_000_000,script_public_key:`20${key}ac`,block_daa_score:1000,derivation_chain:'receive',derivation_index:index};
 const initial=await r.create_versioned_vault_funding_pskb_with_utxos(JSON.stringify(wallet),JSON.stringify(descriptor),50_000_000n,500_000n,JSON.stringify([utxo]));
 const original=r.pskt_prepare_network_signing(initial,JSON.stringify(wallet),1), relay=r.pskt_relay_to_kspt_v2(original), id=`${kind}-${index}`;
 cases.push({id,relay,active:0});originals.set(id,{original,relay});
}
const driver=process.env.KASSIGNER_HOST_SIGNER??path.resolve('tmp/covenants-mainnet-migration/m5-host-target/debug/vault-host-signer');
const result=spawnSync(driver,[],{input:JSON.stringify(cases),encoding:'utf8'});assert.equal(result.status,0,result.stderr);
let accepted=0;
for(const response of JSON.parse(result.stdout)) {
 const request=originals.get(response.id);
 if(!request){assert.ok(response.error,JSON.stringify(response));rejected++;continue;}
 assert.ok(response.signed,JSON.stringify(response)); assert.equal(response.review.network,1);
 const summary=JSON.parse(r.pskt_summary(request.original,'testnet-10'));
 assert.deepEqual(response.review.destinations,summary.outputs.map(o=>o.address));
 const merged=r.pskt_verify_and_merge_signed_kspt(response.signed,request.relay,request.original);assert.equal(r.pskt_verify_standard_signatures(merged),true);
 for(const mutate of [b=>{b[6]=0;},b=>{b[b.length-14]^=1;},b=>{b[4]=6;}]) {
  const b=Buffer.from(response.signed,'hex');mutate(b);assert.throws(()=>r.pskt_verify_and_merge_signed_kspt(b.toString('hex'),request.relay,request.original));rejected++;
 }
 accepted++;
}
console.log(`PASS: ${accepted} Testnet ordinary/Max/funding firmware rounds; ${rejected} invalid paths, active seeds, networks, mutations or downgrades rejected.`);
