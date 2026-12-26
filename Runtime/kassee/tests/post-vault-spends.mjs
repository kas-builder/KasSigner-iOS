// Offline normal-send integration from actual firmware-produced terminal outputs.
// Outpoints here are synthetic; linked parent/child transactions execute in the
// native pinned-consensus suite. No node, live account, device or broadcast.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {pathToFileURL} from 'node:url';
import {spawnSync} from 'node:child_process';
const file=path.resolve('KasSigner/Resources/Web/pkg/kassee_tx.js');
const r=await import(pathToFileURL(file));
r.initSync({module:fs.readFileSync(file.replace(/\.js$/,'_bg.wasm'))});
const phrases=['abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about',
 'legal winner thank year wave sausage worth useful legal winner thank yellow'];
const wallets=phrases.map(p=>JSON.parse(r.restore_testnet10_wallet(p)).wallet);
const decode=w=>JSON.parse(Buffer.from(Buffer.from(w,'hex').subarray(4).toString(),'hex').toString())[0];
const fixtures=JSON.parse(fs.readFileSync(process.env.KASSIGNER_HARDWARE_CONTEXT_RESULTS??'tmp/covenants-mainnet-migration/hardware-vault-context-results.json'));
let cases=0;
const hardware=[], originals=new Map();
for(const fixture of fixtures.filter(f=>/^(v[23]-i0-(approved|emergency|mature|cancel)|time[12]-i0)$/.test(f.id))) {
 const parent=decode(fixture.merged),out=parent.outputs[0];
 const summary=JSON.parse(r.pskt_summary(fixture.merged,'testnet-10'));
 const address=summary.outputs[0].address;
 const slot=wallets.findIndex(w=>w.receive_addresses.includes(address));
 assert.ok(slot>=0,fixture.id);
 const wallet=wallets[slot],index=wallet.receive_addresses.indexOf(address);
 const utxo={tx_id:'77'.repeat(32),index:0,amount:out.amount,script_public_key:out.scriptPublicKey.slice(4),
   block_daa_score:1000,covenant_id:out.covenantBinding?.covenantId??null,derivation_chain:'receive',derivation_index:index};
 for(const max of [false,true]) {
  const wire=await r.create_send_pskb_with_utxos(JSON.stringify(wallet),'standard',
    JSON.stringify([{address:wallet.receive_addresses[9],amount_sompi:50_000_000}]),0n,100,max,'[]',JSON.stringify([utxo]));
  const obj=decode(wire);
  assert.equal(obj.inputs[0].utxoEntry.covenantId??null,utxo.covenant_id);
  assert.ok(obj.outputs.every(o=>o.covenantBinding==null));
  const reviewed=JSON.parse(r.pskt_summary(wire,'testnet-10'));
  assert.ok(reviewed.fee_sompi>0&&reviewed.fee_sompi<10_000_000);
  if(max) {assert.equal(obj.outputs.length,1);assert.equal(obj.outputs[0].amount+reviewed.fee_sompi,utxo.amount);}
  const signed=r.sign_testnet10_funding_pskb(wire,phrases[slot]);
  assert.equal(r.pskt_verify_standard_signatures(signed),true);
  const relay=r.pskt_relay_to_kspt_v2(wire);
  assert.equal(Buffer.from(relay,'hex')[4],4,'Ordinary M5 v4 path remains in use');
  const id=`${fixture.id}-${max}`;
  hardware.push({id,relay,active:slot});originals.set(id,{wire,relay});
  cases++;
 }
 for(const invalid of ['', 'bad',true,'00'.repeat(31)]) {
  await assert.rejects(()=>r.create_send_pskb_with_utxos(JSON.stringify(wallet),'standard',
   JSON.stringify([{address:wallet.receive_addresses[9],amount_sompi:50_000_000}]),0n,100,false,'[]',
   JSON.stringify([{...utxo,covenant_id:invalid}])));
 }
}
assert.equal(cases,20);
console.log(`PASS: ${cases} normal/Send Max spends from all terminal vault paths; invalid input IDs rejected; ordinary v4 relay retained.`);

const host=spawnSync(path.resolve(process.env.KASSIGNER_HOST_SIGNER??'tmp/covenants-mainnet-migration/m5-host-target/debug/vault-host-signer'),[],
 {input:JSON.stringify(hardware),encoding:'utf8'});
assert.equal(host.status,0,host.stderr);
for(const returned of JSON.parse(host.stdout)) {
 assert.ok(returned.signed,JSON.stringify(returned));
 const {wire,relay}=originals.get(returned.id);
 const signed=r.pskt_verify_and_merge_signed_kspt(returned.signed,relay,wire);
 assert.equal(r.pskt_verify_standard_signatures(signed),true);
 assert.equal(decode(signed).inputs[0].utxoEntry.covenantId??null,decode(wire).inputs[0].utxoEntry.covenantId??null);
}
console.log('PASS: all 20 ordinary follow-up spends also sign through actual firmware host v4 and merge with input metadata intact.');
