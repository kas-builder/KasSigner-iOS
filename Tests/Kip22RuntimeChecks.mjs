// Independent public vectors and synthetic transactions only. No network or broadcast.
import fs from 'node:fs';
import { execFileSync } from 'node:child_process';
import assert from 'node:assert/strict';
import * as r from '../KasSigner/Resources/Web/pkg/kassee_tx.js';
r.initSync({module:fs.readFileSync(new URL('../KasSigner/Resources/Web/pkg/kassee_tx_bg.wasm',import.meta.url))});
const fixture=JSON.parse(fs.readFileSync(new URL('Fixtures/Kip22Account.json',import.meta.url)));
const imported=JSON.parse(r.kip22_hot_wallet(fixture.mnemonic)),wallet=imported.wallet;
assert.equal(imported.addressFormat,'kip22');assert.equal(wallet.kpub,fixture.ktub);
const legacy=JSON.parse(r.restore_testnet10_wallet(fixture.mnemonic)).wallet;
assert.notEqual(wallet.kpub,legacy.kpub);
const mainnet=JSON.parse(r.kip22_extend_addresses(JSON.stringify({...wallet,kpub:fixture.kpub,receive_addresses:[],change_addresses:[]}),20,20,'mainnet'));
for(const v of fixture.vectors)assert.equal((v.chain?mainnet.change_addresses:mainnet.receive_addresses)[v.index],v.mainnet);
for (const [network, key, expected, prefix] of [
 ['mainnet', fixture.kpub, mainnet, 'kaspa:'],
 ['testnet-10', fixture.ktub, wallet, 'kaspatest:'],
]) {
 const pastedKip22 = JSON.parse(r.kip22_public_wallet(key, network));
 assert.deepEqual(pastedKip22.receive_addresses, expected.receive_addresses);
 assert.deepEqual(pastedKip22.change_addresses, expected.change_addresses);
 const pastedP2PK = JSON.parse(r.import_kpub(key, network));
 assert.throws(() => r.import_kpub(key.slice(0, -1), network));
 assert.throws(() => r.import_kpub(key + '0', network));
 for (const branch of ['receive_addresses', 'change_addresses']) {
  assert.equal(pastedP2PK[branch].length, 20);
  pastedP2PK[branch].forEach((address, index) => {
   assert.ok(address.startsWith(prefix + 'q'));
   assert.equal(JSON.parse(r.decode_address(address)).version, 0);
   assert.notEqual(address, pastedKip22[branch][index]);
  });
 }
 if (network === 'testnet-10') {
  assert.deepEqual(JSON.parse(r.import_kpub(legacy.kpub, network)), legacy);
 }
 for (const [addressFormat, imported] of [['standard', pastedP2PK], ['kip22', pastedKip22]]) {
  const saved = JSON.parse(JSON.stringify({ addressFormat, wallet: imported }));
  const wireWallet = JSON.stringify(saved.wallet);
  const kip22 = saved.addressFormat === 'kip22';
  const expanded = JSON.parse(kip22
   ? r.kip22_extend_addresses(wireWallet, 1, 1, network)
   : r.extend_addresses(wireWallet, 1, 1, network));
  for (const chain of ['receive_addresses', 'change_addresses']) {
   assert.deepEqual(expanded[chain].slice(0, 20), imported[chain]);
   assert.equal(JSON.parse(r.decode_address(expanded[chain][20])).version, kip22 ? 8 : 0);
  }
  const payload = JSON.parse(r.decode_address(expanded.receive_addresses[20])).payload;
  const input = {tx_id: '31'.repeat(32), index: 0, amount: 1_000_000_000,
   script_public_key: kip22 ? 'aa20' + payload + '87' : '20' + payload + 'ac',
   block_daa_score: 1, derivation_chain: 'receive', derivation_index: 20};
  const extendedWallet = JSON.stringify(expanded);
  const recipients = JSON.stringify([{address: expanded.receive_addresses[0], amount_sompi: 100_000_000}]);
  const wire = await r.create_send_pskb_with_utxos(extendedWallet, 'standard', recipients,
   0n, 150, false, '[]', JSON.stringify([input]));
  const prepared = kip22 ? r.kip22_prepare(wire, extendedWallet, network) : wire;
  const summary = JSON.parse(r.pskt_summary(prepared, network));
  assert.equal(summary.input_count, 1);
  assert.equal(summary.output_count, 2);
 }
}
console.log('PASS: raw public account import for P2PK and KIP-22 on Mainnet and Testnet 10');
// Restore from the public key encoded in each labeled M5 export. Compare
// against independently derived, checked-in addresses rather than another
// runtime result so a future path change cannot move both sides of the test.
for (const [network, tag, key, vectorField] of [
 ['mainnet', 'kip22m:', fixture.kpub, 'mainnet'],
 ['testnet-10', 'kip22:', fixture.ktub, 'testnet'],
]) {
 const exportCode = tag + key;
 const recovered = JSON.parse(r.kip22_public_wallet(exportCode.slice(tag.length), network));
 assert.equal(recovered.kpub, key);
 for (const {chain, index, [vectorField]: expected} of fixture.vectors) {
  assert.equal(recovered[chain === 0 ? 'receive_addresses' : 'change_addresses'][index], expected);
 }
 console.log(`PASS: ${network} purpose-22 public recovery matches fixed receive and change addresses`);
}

const generated=JSON.parse(r.kip22_hot_wallet());assert.equal(generated.addressFormat,'kip22');
assert.equal(JSON.parse(r.kip22_hot_wallet(generated.mnemonic)).wallet.kpub,generated.wallet.kpub);

for(const v of fixture.vectors) assert.equal((v.chain?wallet.change_addresses:wallet.receive_addresses)[v.index],v.testnet);
const extended=JSON.parse(r.kip22_extend_addresses(JSON.stringify(wallet),492,492,'testnet-10'));
assert.equal(extended.receive_addresses.length,512);assert.equal(extended.change_addresses.length,512);
assert.deepEqual(extended.receive_addresses.slice(0,20),wallet.receive_addresses);
const corrupted=structuredClone(wallet);corrupted.change_addresses[0]=legacy.change_addresses[0];
assert.throws(()=>r.kip22_extend_addresses(JSON.stringify(corrupted),1,1,'testnet-10'));
assert.throws(()=>r.kip22_extend_addresses(JSON.stringify(wallet),1,1,'mainnet'));
const script=address=>'aa20'+JSON.parse(r.decode_address(address)).payload+'87';
const inputs=[{tx_id:'11'.repeat(32),index:0,amount:1_000_000_000,script_public_key:script(wallet.receive_addresses[1]),block_daa_score:1,derivation_chain:'receive',derivation_index:1},
 {tx_id:'22'.repeat(32),index:0,amount:1_000_000_000,script_public_key:script(wallet.change_addresses[2]),block_daa_score:1,derivation_chain:'change',derivation_index:2}];
const decode=wire=>JSON.parse(Buffer.from(Buffer.from(wire,'hex').subarray(4).toString(),'hex').toString())[0];
const encode=o=>Buffer.concat([Buffer.from('PSKB'),Buffer.from(Buffer.from(JSON.stringify([o])).toString('hex'))]).toString('hex');
let checks=0;
for(const [mode,max,count] of [['standard',false,1],['privacyFocused',false,1],['decoy',false,1],['standard',true,1],['standard',false,4]]) {
 const recipients=Array.from({length:count},(_,i)=>({address:legacy.receive_addresses[i],amount_sompi:100_000_000}));
 let changes=max?[]:Array.from({length:mode==='decoy'?4:mode==='privacyFocused'?2:1},(_,i)=>({address:wallet.change_addresses[i],amount_sompi:mode==='decoy'&&i===0?100_000_000:200_000_000}));
 let fee=0n;
 if(!max){const quote=JSON.parse(r.plan_send_change_outputs_with_utxos(JSON.stringify(wallet),mode,JSON.stringify(recipients),0n,150,JSON.stringify(changes),JSON.stringify(inputs)));fee=BigInt(quote.fee_sompi);changes=changes.map((c,i)=>({...c,amount_sompi:quote.amounts_sompi[i]}));}
 const plain=await r.create_send_pskb_with_utxos(JSON.stringify(wallet),mode,JSON.stringify(recipients),fee,150,max,JSON.stringify(changes),JSON.stringify(inputs));
 const prepared=r.kip22_prepare(plain,JSON.stringify(wallet),'testnet-10');
 const signed=r.kip22_sign(prepared,fixture.mnemonic);assert.equal(r.kip22_verify(signed),true);assert.equal(r.pskt_verify_standard_signatures(signed),true);
 const summary=JSON.parse(r.pskt_summary(signed,'testnet-10'));assert.equal(summary.finalize_ready,true);assert.equal(summary.input_count,2);
 const finalized=JSON.parse(r.kip22_finalize(signed));assert.equal(finalized.body.inputs.length,2);
 finalized.body.inputs.forEach(v=>assert.equal(v.signatureScript.length,202));
 const changed=decode(signed);changed.outputs[0].amount++;assert.throws(()=>r.kip22_verify(encode(changed)));
 assert.throws(()=>r.kip22_sign(prepared,'legal winner thank year wave sausage worth useful legal winner thank yellow'));
 const wrongNetwork=decode(prepared);wrongNetwork.global.proprietaries.kip22.network='mainnet';assert.throws(()=>r.kip22_sign(encode(wrongNetwork),fixture.mnemonic));
 if(mode==='standard'&&!max&&count===1)fs.writeFileSync('/private/tmp/kassigner-kip22-summary.json',JSON.stringify(summary));
 checks++;
}
const request=r.kip22_utxo_subscribe_request(wallet.receive_addresses[0],1n);
assert.equal(request.length,59);assert.equal(request[request.length-37],8);
assert.throws(()=>r.kip22_utxo_subscribe_request(legacy.receive_addresses[0],1n));
console.log(`PASS: independent purpose-22/address vectors, 1,024-address discovery pool, ${checks} payment/Max/multi-destination cases, consensus witnesses, tamper/network/seed rejection and P2SH subscription framing`);

if (process.env.KIP22_M5_HOST_SIGNER) {
 assert.deepEqual(JSON.parse(r.kip22_public_wallet(fixture.ktub, "testnet-10")),wallet);
 const mainPublic = JSON.parse(r.kip22_public_wallet(fixture.kpub, "mainnet"));
 assert.deepEqual(mainPublic, mainnet);
 assert.throws(() => r.kip22_public_wallet(fixture.kpub, "testnet-10"));
 assert.throws(() => r.kip22_public_wallet(fixture.ktub, "mainnet"));
 const mainExtended = JSON.parse(r.kip22_extend_addresses(JSON.stringify(mainPublic), 0, 493, "mainnet"));
 const scenarios = [
  {network:"testnet-10", account:wallet, destination:legacy.receive_addresses[0], changeIndex:4, inputs},
  {network:"mainnet", account:mainExtended, destination:mainnet.receive_addresses[9], changeIndex:512, inputs}
 ];
 for (const {network, account, destination, changeIndex, inputs} of scenarios) {
 for (const input of inputs) {
  const recipients=JSON.stringify([{address:destination,amount_sompi:100_000_000}]);
  const selected=JSON.stringify([input]);
  const change=[{address:account.change_addresses[changeIndex],amount_sompi:500_000_000}];
  const quote=JSON.parse(r.plan_send_change_outputs_with_utxos(JSON.stringify(account),'standard',recipients,0n,150,JSON.stringify(change),selected));
  change[0].amount_sompi=quote.amounts_sompi[0];
  const plain=await r.create_send_pskb_with_utxos(JSON.stringify(account),'standard',recipients,BigInt(quote.fee_sompi),150,false,JSON.stringify(change),selected);
  const prepared=r.kip22_prepare(plain,JSON.stringify(account),network);
  const relay=r.kip22_hardware_request(prepared);
  assert.equal(Buffer.from(relay,'hex')[6],network === 'mainnet' ? 0 : 1);
  const altered=(offset,value)=>{const buf=Buffer.from(relay,'hex');buf[offset]=value;return buf.toString('hex');};
  const last=Buffer.from(relay,'hex').length;
  const results=JSON.parse(execFileSync(process.env.KIP22_M5_HOST_SIGNER,[],{input:JSON.stringify([
   {id:'valid',relay,active:0},
   {id:'wrong-seed',relay,active:1},
   {id:'unsupported-network',relay:altered(6,2),active:0},
   {id:'extra-input',relay:altered(9,2),active:0},
   {id:'wrong-input-path',relay:altered(last-15,0),active:0},
   {id:'wrong-change',relay:altered(last-4,9),active:0},
   {id:'trailing',relay:relay+'00',active:0},
   {id:'raw',relay,active:0,api:'raw'}
  ])}));
  const good=results[0];
  assert.ok(good.signed,good.error);
  for(const result of results.slice(1))assert.ok(result.error,result.id);
  const signed=r.kip22_merge_hardware(prepared,good.signed);
  assert.equal(r.kip22_verify(signed),true);
  const wrongNetwork = Buffer.from(good.signed, 'hex');
  wrongNetwork[6] ^= 1;
  assert.throws(() => r.kip22_merge_hardware(prepared, wrongNetwork.toString('hex')));
  await assert.rejects(r.kip22_broadcast(signed, "invalid-node-url",
      network === "mainnet" ? "testnet-10" : "mainnet"), /selected node network differ/);
  assert.equal(JSON.parse(r.kip22_finalize(signed)).body.inputs.length,1);
  const tampered=Buffer.from(good.signed,'hex');tampered[tampered.length-1]^=1;
  assert.throws(()=>r.kip22_merge_hardware(prepared,tampered.toString('hex')));
  const invalidSignature=Buffer.from(good.signed,'hex');
  const offset=49+32+4+8+8+1+2+1+35;
  assert.equal(invalidSignature[offset],1);
  invalidSignature[offset+3]^=1;
  assert.throws(()=>r.kip22_merge_hardware(prepared,invalidSignature.toString('hex')));
 }
 }
 const mainInput = JSON.stringify([inputs[0]]);
 const recipient = JSON.stringify([{address:mainnet.receive_addresses[9],amount_sompi:100_000_000}]);
 const maxWire = await r.create_send_pskb_with_utxos(JSON.stringify(mainPublic), 'standard',
     recipient, 0n, 150, true, '[]', mainInput);
 const maxDraft = r.kip22_prepare(maxWire, JSON.stringify(mainPublic), 'mainnet');
 const maxRelay = r.kip22_hardware_request(maxDraft);
 const [maxResult] = JSON.parse(execFileSync(process.env.KIP22_M5_HOST_SIGNER, [], {
     input:JSON.stringify([{id:'mainnet-no-change',relay:maxRelay,active:0}])
 }));
 assert.ok(maxResult.signed, maxResult.error);
 assert.equal(JSON.parse(r.kip22_finalize(r.kip22_merge_hardware(maxDraft,maxResult.signed))).body.outputs.length,1);
 for (const { network, account } of scenarios) {
  // Re-import the public account and model the cursor recovered from prior activity.
  const restored = JSON.parse(r.kip22_public_wallet(account.kpub, network));
  restored.next_change_index = 10;
  for (const [mode, recipientCount, changeCount, sendMax, automaticChange] of [
   ['standard', 1, 1, false, true],
   ['standard', 4, 1, false],
   ['standard', 1, 0, true],
   ['privacyFocused', 4, 4, false],
   ['privacyFocused', 1, 2, false],
   ['decoy', 1, 4, false],
  ]) {
   const selected = Array.from({length: 8}, (_, i) => {
    const input = inputs[i % inputs.length];
    const pool = input.derivation_chain === 'change' ? restored.change_addresses : restored.receive_addresses;
    return {...input, tx_id: (i + 1).toString(16).padStart(2, '0').repeat(32),
     derivation_index: i + 1, script_public_key: script(pool[i + 1])};
   });
   const recipients = Array.from({length: recipientCount}, (_, i) => ({
    address: restored.receive_addresses[10 + i], amount_sompi: 100_000_000,
   }));
   if (recipientCount === 4) {
    recipients[1].address = r.encode_p2pk_address('79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798', network);
    if (network === 'mainnet') {
     recipients[2].address = 'kaspa:qyp0r5mcq4rd5grj3652ra09u5dcgwqq9ntuswp247nama5quyj40eq03sc2dkx';
    }
   }
   const change = Array.from({length: automaticChange ? 0 : changeCount}, (_, i) => ({
    address: restored.change_addresses[restored.next_change_index + i], amount_sompi: mode === 'decoy' ? 0 : 200_000_000,
   }));
   let fee = 0n;
   if (change.length) {
    const quote = JSON.parse(r.plan_send_change_outputs_with_utxos(JSON.stringify(restored),
     mode, JSON.stringify(recipients), 0n, 150, JSON.stringify(change), JSON.stringify(selected)));
    fee = BigInt(quote.fee_sompi);
    change.forEach((output, i) => { output.amount_sompi = quote.amounts_sompi[i]; });
   }
   const plain = await r.create_send_pskb_with_utxos(JSON.stringify(restored), mode,
    JSON.stringify(recipients), fee, 150, sendMax, JSON.stringify(change), JSON.stringify(selected));
   const prepared = r.kip22_prepare(plain, JSON.stringify(restored), network);
   const actualChange = decode(prepared).outputs
    .filter(output => output.proprietaries.kasSignerDerivation)
    .map(output => output.proprietaries.kasSignerDerivation.index).sort((a, b) => a - b);
   assert.deepEqual(actualChange,
    Array.from({length: changeCount}, (_, i) => restored.next_change_index + i));
   const relay = r.kip22_hardware_request(prepared);
   const unsignedBytes = Buffer.from(relay, 'hex');
   const frames = JSON.parse(r.generate_qr_frames(relay));
   assert.equal(frames.length, Math.ceil(unsignedBytes.length / 96));
   const inputSize = 128;
   const inputStart = 49;
   const pathStart = unsignedBytes.length - 5 * (selected.length + recipientCount + changeCount);
   const duplicate = Buffer.from(unsignedBytes);
   duplicate.copy(duplicate, inputStart + inputSize, inputStart, inputStart + 36);
   const badLastPath = Buffer.from(unsignedBytes);
   badLastPath[pathStart + 5 * (selected.length - 1)] ^= 3;
   const mutations = [
    {id:'duplicate outpoint', relay:duplicate.toString('hex'), active:0},
    {id:'last input ownership mismatch', relay:badLastPath.toString('hex'), active:0},
   ];
   if (changeCount) {
    const badChange = Buffer.from(unsignedBytes);
    const paths = Array.from({length: recipientCount + changeCount}, (_, i) =>
     pathStart + 5 * (selected.length + i));
    const lastChange = paths.filter(offset => unsignedBytes[offset] === 2).at(-1);
    badChange[lastChange + 1] ^= 1;
    mutations.push({id:'last change ownership mismatch', relay:badChange.toString('hex'), active:0});
   }
   const results = JSON.parse(execFileSync(process.env.KIP22_M5_HOST_SIGNER, [], {input:
    JSON.stringify([{id:mode, relay, active:0}, ...mutations])}));
   assert.ok(results[0].signed, results[0].error);
   for (const rejected of results.slice(1)) assert.ok(rejected.error, rejected.id);
   const signedLength = results[0].signed.length / 2;
   assert.ok(signedLength <= 4096);
   assert.ok(Math.ceil(signedLength / 96) <= 64);
   const signed = r.kip22_merge_hardware(prepared, results[0].signed);
   assert.equal(r.kip22_verify(signed), true);
   const finalized = JSON.parse(r.kip22_finalize(signed)).body;
   assert.equal(finalized.inputs.length, 8);
   assert.equal(finalized.outputs.length, recipientCount + changeCount);
   assert.ok(finalized.inputs.every(input => input.signatureScript.length === 202));
   if (mode === 'decoy') {
    assert.equal(finalized.outputs.filter(output => output.amount === '100000000').length, 2);
   }
   const changedResponse = Buffer.from(results[0].signed, 'hex');
   const signatureOffset = inputStart + (inputSize + 66) * 7 + 91;
   assert.equal(changedResponse[signatureOffset], 1);
   changedResponse[signatureOffset + 3] ^= 1;
   assert.throws(() => r.kip22_merge_hardware(prepared, changedResponse.toString('hex')));
   assert.throws(() => r.kip22_merge_hardware(prepared, results[0].signed.slice(0, -2)));
   console.log(`PASS: ${network} ${mode} ${selected.length} inputs, ${recipientCount} recipients, ${changeCount} change outputs`);
  }
 }
 console.log('PASS: Mainnet and Testnet 10 KIP-22 M5 network, ownership, and tamper checks');
}
