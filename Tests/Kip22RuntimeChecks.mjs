// Independent public vectors and synthetic transactions only. No network or broadcast.
import fs from 'node:fs';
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
