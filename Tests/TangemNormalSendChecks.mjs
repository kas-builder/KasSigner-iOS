// Public synthetic fixtures only. No network calls, card access, or broadcast.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import * as r from '../KasSigner/Resources/Web/pkg/kassee_tx.js';
r.initSync({module:fs.readFileSync(new URL('../KasSigner/Resources/Web/pkg/kassee_tx_bg.wasm',import.meta.url))});
const fixture=JSON.parse(fs.readFileSync(new URL('Fixtures/TangemNormalSend.json',import.meta.url)));
const {plan,signatures}=fixture;
const prepare=(wire=plan.wire,wallet=plan.wallet)=>JSON.parse(r.tangem_send_prepare(wire,JSON.stringify(wallet)));
assert.deepEqual(prepare(),plan);
assert.equal(r.tangem_send_verify(JSON.stringify(plan),JSON.stringify(signatures)),true);
assert.deepEqual(JSON.parse(r.tangem_send_finalize(JSON.stringify(plan),JSON.stringify(signatures))),fixture.finalized);
assert.throws(()=>r.pskt_prepare_network_signing(plan.wire,JSON.stringify(plan.wallet),1)); // M5 remains Schnorr-input-only.
for(const field of ['fee','network','transaction_id','paths','outputs']) {
 const changed=structuredClone(plan);
 if(field==='fee') changed[field]=1;
 else if(field==='paths') changed.paths[0].index++;
 else if(field==='outputs') changed.outputs[0].amount++;
 else changed[field]='mainnet';
 assert.throws(()=>r.tangem_send_verify(JSON.stringify(changed),JSON.stringify(signatures)));
}
assert.throws(()=>r.tangem_send_verify(JSON.stringify(plan),JSON.stringify([...signatures].reverse())));
assert.throws(()=>r.tangem_send_verify(JSON.stringify(plan),JSON.stringify([signatures[0]])));
const summary=JSON.parse(r.pskt_summary(plan.wire,'testnet-10'));
assert.equal(summary.fee_sompi,plan.fee);
assert.equal(summary.outputs[1].address,plan.wallet.change_addresses[0]);
assert.equal(summary.outputs[1].script_kind,'p2pk-ecdsa');
const recipients=summary.outputs.slice(0,1).map(o=>({address:o.address,amount_sompi:o.amount_sompi}));
const changes=[{address:plan.wallet.change_addresses[0],amount_sompi:summary.outputs[1].amount_sompi}];
const rebuilt=await r.create_send_pskb_with_utxos(JSON.stringify(plan.wallet),'standard',JSON.stringify(recipients),0n,150,false,JSON.stringify(changes),JSON.stringify(plan.inputs));
assert.deepEqual(prepare(rebuilt),plan);
console.log('Passed bundled Tangem normal-send construction, review, signature/finalization, tamper rejection and M5 isolation checks');
