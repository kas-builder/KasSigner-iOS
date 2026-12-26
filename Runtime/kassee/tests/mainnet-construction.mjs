// Offline: published vectors, synthetic UTXOs, no network or device access.
import assert from 'node:assert/strict';import fs from 'node:fs';import path from 'node:path';import {pathToFileURL} from 'node:url';import {spawnSync} from 'node:child_process';
const file=path.resolve('KasSigner/Resources/Web/pkg/kassee_tx.js');const r=await import(pathToFileURL(file));r.initSync({module:fs.readFileSync(file.replace(/\.js$/,'_bg.wasm'))});
const phrase='abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';const recoveryPhrase='legal winner thank year wave sausage worth useful legal winner thank yellow';
const owner=JSON.parse(r.restore_testnet10_wallet(phrase)).wallet,recovery=JSON.parse(r.restore_testnet10_wallet(recoveryPhrase)).wallet;
const key=(w,i)=>r.derive_vault_signing_public_key(w.kpub,0,i);const addr=(w,i,n)=>r.encode_p2pk_address(key(w,i),n);
const utxo=(script,amount=10_000_000_000)=>({tx_id:'11'.repeat(32),index:0,amount,script_public_key:[...Buffer.from(`aa20${r.blake2b_hash(script)}87`,'hex')],block_daa_score:1000,covenant_id:'22'.repeat(32)});
const cases=[],originals=new Map();let rejected=0;
function add(id,original,chain,index,network,active){
 const prepared=r.pskt_prepare_vault_signing(original,chain,index,network,active?recovery.kpub:owner.kpub),relay=r.pskt_relay_to_kspt_v2(prepared);
 cases.push({id,relay,active});originals.set(id,{prepared,relay,network});
 if(id.endsWith('-1000000000')) {
  const obj=JSON.parse(Buffer.from(Buffer.from(prepared,'hex').subarray(4).toString(),'hex').toString())[0];obj.outputs[0].amount--;
  const wire=Buffer.concat([Buffer.from('PSKB'),Buffer.from(Buffer.from(JSON.stringify([obj])).toString('hex'))]).toString('hex');
  cases.push({id:id+'-excessive',relay:r.pskt_relay_to_kspt_v2(wire),active});
 }
}
for(const network of ['mainnet','testnet-10']) {
 const approved=addr(recovery,2,network),rec=addr(recovery,1,network),other=addr(owner,3,network),approvedJSON=JSON.stringify([approved]);
 const d=JSON.parse(r.derive_protected_vault_versioned(owner.kpub,0,approvedJSON,rec,600n,true,network,4));assert.equal(d.maximum_fee_sompi,1_000_000_000);
 const pending=JSON.parse(r.derive_protected_vault_pending_versioned(d.owner_public_key,other,rec,600n,4));
 for(const descriptor of [d,pending]) {
  const address=descriptor.vault_address??descriptor.pending_address;
  assert.equal(r.vault_live_output_script(descriptor.redeem_script_hex,address,network),Buffer.from(utxo(descriptor.redeem_script_hex).script_public_key).toString('hex'));
  assert.throws(()=>r.vault_live_output_script(descriptor.redeem_script_hex,address,network==='mainnet'?'testnet-10':'mainnet'),/network/);
  assert.throws(()=>r.vault_live_output_script(descriptor.redeem_script_hex,approved,network),/policy/);
 }

 for(const fee of [500_000,1_000_000_000])for(const mode of ['approved','beginDelay','emergency']) {
  const target=mode==='approved'?approved:mode==='emergency'?rec:other;
  const build=f=>r.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(d.redeem_script_hex)),d.owner_public_key,approvedJSON,rec,target,600n,true,mode,BigInt(f),4);
  add(`${network}-${mode}-${fee}`,build(fee),0,mode==='emergency'?1:0,network,mode==='emergency'?1:0);
  assert.throws(()=>build(1_000_000_001),/fee/);rejected++;
 }
 for(const fee of [500_000,1_000_000_000])for(const mode of ['mature','cancel']) {
  const build=f=>r.create_protected_vault_versioned_pending_spend_pskb(JSON.stringify(utxo(pending.redeem_script_hex)),d.owner_public_key,rec,other,600n,mode,BigInt(f),4);
  add(`${network}-${mode}-${fee}`,build(fee),0,mode==='cancel'?1:0,network,mode==='cancel'?1:0);
  assert.throws(()=>build(1_000_000_001),/fee/);rejected++;
 }
 const time=JSON.parse(r.derive_time_locked_destination_versioned(owner.kpub,0,approved,10000n,network,'03'.repeat(8),3));assert.equal(time.maximum_claim_fee_sompi,1_000_000_000);
 assert.equal(r.vault_live_output_script(time.redeem_script_hex,time.vault_address,network),Buffer.from(utxo(time.redeem_script_hex).script_public_key).toString('hex'));
 for(const fee of [500_000,1_000_000_000]) {
  const build=f=>r.create_time_locked_claim_pskb_versioned(JSON.stringify(utxo(time.redeem_script_hex)),time.owner_public_key,approved,10000n,time.nonce_hex,BigInt(f),3);
  add(`${network}-time-${fee}`,build(fee),0,0,network,0);assert.throws(()=>build(1_000_000_001),/fee/);rejected++;
 }
 const w={...owner,receive_addresses:owner.receive_addresses.map((_,i)=>addr(owner,i,network)),change_addresses:owner.change_addresses.map((_,i)=>r.encode_p2pk_address(r.derive_vault_signing_public_key(owner.kpub,1,i),network))};
 const fundingInput={tx_id:'33'.repeat(32),index:0,amount:10_000_000_000,script_public_key:`20${key(owner,0)}ac`,block_daa_score:1000,derivation_chain:'receive',derivation_index:0};
 for(const descriptor of [d,time]) {
  const raw=await r.create_versioned_vault_funding_pskb_with_utxos(JSON.stringify(w),JSON.stringify(descriptor),5_000_000_000n,500_000n,JSON.stringify([fundingInput]));
  const prepared=r.pskt_prepare_network_signing(raw,JSON.stringify(w),network==='mainnet'?0:1),relay=r.pskt_relay_to_kspt_v2(prepared),id=`${network}-fund-${descriptor.contract_type}`;
  assert.equal(Buffer.from(relay,'hex')[4],7);assert.equal(Buffer.from(relay,'hex')[6],network==='mainnet'?0:1);cases.push({id,relay,active:0});originals.set(id,{prepared,relay,network});
 }
 assert.throws(()=>r.derive_protected_vault_versioned(owner.kpub,0,approvedJSON,addr(recovery,1,network==='mainnet'?'testnet-10':'mainnet'),600n,true,network,4),/network/);rejected++;
}
const result=spawnSync(path.resolve(process.env.KASSIGNER_HOST_SIGNER??'tmp/covenants-mainnet-migration/m5-host-target/debug/vault-host-signer'),[],{input:JSON.stringify(cases),encoding:'utf8'});assert.equal(result.status,0,result.stderr);
const historyCases=[];
let accepted=0;for(const response of JSON.parse(result.stdout)) {
 if(response.id.endsWith("-excessive")){assert.ok(response.error,JSON.stringify(response));rejected++;continue;}
 assert.ok(response.signed,JSON.stringify(response));const o=originals.get(response.id);const merged=r.pskt_verify_and_merge_signed_kspt(response.signed,o.relay,o.prepared);
 if(response.id.includes('-fund-'))assert.equal(r.pskt_verify_standard_signatures(merged),true);else assert.equal(r.pskt_verify_protected_vault_approved_signature(merged),true);
 const history=JSON.parse(r.vault_finalized_history_body(merged));
 const canonical=r.verify_vault_history_body(JSON.stringify(history.body),history.transactionID);
 assert.equal(r.verify_vault_history_body(canonical,history.transactionID),canonical);
 const forged=structuredClone(history.body);forged.outputs[0].amount=String(BigInt(forged.outputs[0].amount)+1n);
 assert.throws(()=>r.verify_vault_history_body(JSON.stringify(forged),history.transactionID),/mismatch/);
 historyCases.push({id:response.id,wire:merged,history});
 assert.equal(response.review.network,o.network==='mainnet'?0:1);accepted++;
}
console.log(`PASS: ${accepted} mainnet/Testnet funding and all-path firmware rounds, including exact 10-KAS fees; ${rejected} excessive fees/mixed networks rejected.`);

if(process.env.KASSIGNER_HISTORY_CASES)fs.writeFileSync(process.env.KASSIGNER_HISTORY_CASES,JSON.stringify(historyCases));
