// Public synthetic fixtures only; no network calls or broadcasting.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import * as r from '../KasSigner/Resources/Web/pkg/kassee_tx.js';
r.initSync({module:fs.readFileSync(new URL('../KasSigner/Resources/Web/pkg/kassee_tx_bg.wasm',import.meta.url))});
const mnemonic='abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
const wallet=JSON.parse(r.restore_testnet10_wallet(mnemonic)).wallet;
const fixture=JSON.parse(fs.readFileSync(process.argv[2],'utf8'));
const ecdsa=fixture.plan.destination;
const key=JSON.parse(r.decode_address(ecdsa));
assert.equal(key.version,1);
const inputAddress=wallet.receive_addresses[0];
const decoded=JSON.parse(r.decode_address(inputAddress));
const inputScript='20'+decoded.payload+'ac';
const utxos=[{tx_id:'11'.repeat(32),index:0,amount:10000000000,script_public_key:inputScript,block_daa_score:1,derivation_chain:'receive',derivation_index:0}];
for(const address of [ecdsa,'kaspa:qyp0r5mcq4rd5grj3652ra09u5dcgwqq9ntuswp247nama5quyj40eq03sc2dkx']) assert.equal(JSON.parse(r.validate_kaspa_address(address)).valid,true);
assert.equal(JSON.parse(r.validate_kaspa_address(ecdsa.slice(0,-1)+'!')).valid,false);
for(const destinations of [[ecdsa],[ecdsa,wallet.receive_addresses[1],ecdsa,wallet.receive_addresses[2]]]) {
 const recipients=destinations.map(address=>({address,amount_sompi:100000000}));
 const changes=[{address:wallet.change_addresses[0],amount_sompi:9000000000}];
 const plan=JSON.parse(r.plan_send_change_outputs_with_utxos(JSON.stringify(wallet),'standard',JSON.stringify(recipients),0n,150,JSON.stringify(changes),JSON.stringify(utxos)));
 changes[0].amount_sompi=plan.amounts_sompi[0];
 const wire=await r.create_send_pskb_with_utxos(JSON.stringify(wallet),'standard',JSON.stringify(recipients),BigInt(plan.fee_sompi),150,false,JSON.stringify(changes),JSON.stringify(utxos));
 const review=JSON.parse(r.pskt_summary(wire,'testnet-10'));
 assert.equal(review.output_count,destinations.length+1);
 destinations.forEach((a,i)=>{assert.equal(review.outputs[i].address,a);assert.equal(review.outputs[i].amount_sompi,100000000);});
 assert.equal(review.outputs[0].script_kind,'p2pk-ecdsa');
 assert.equal(review.outputs[0].script_hex.length,70); // 35-byte ECDSA script
 const prepared=r.pskt_prepare_network_signing(wire,JSON.stringify(wallet),1);
 const signed=r.sign_testnet10_funding_pskb(prepared,mnemonic);
 assert.equal(r.pskt_verify_standard_signatures(signed),true);
 assert.equal(JSON.parse(r.pskt_summary(signed,'testnet-10')).finalize_ready,true);
 const final=r.pskt_finalize_to_kspt(signed);
 assert.ok(final.length>0);
 if(destinations.length===1) fs.writeFileSync('/private/tmp/kassigner-standard-ecdsa-fixture.json',JSON.stringify({wire,signed,inputScript,inputAmount:utxos[0].amount,ecdsa}));
}
console.log('Passed ECDSA validation, single/mixed four-destination construction, review, network preparation, Testnet signatures and finalization');
