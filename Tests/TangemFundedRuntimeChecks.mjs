// Synthetic fixtures only. No network requests, funding, card access, or broadcast.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import * as runtime from '../KasSigner/Resources/Web/pkg/kassee_tx.js';
const fixture = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
runtime.initSync({module: fs.readFileSync(new URL('../KasSigner/Resources/Web/pkg/kassee_tx_bg.wasm', import.meta.url))});
const {plan, signatures} = fixture;
let checks = 0;
const prepare = (keys=plan.public_keys, inputs=plan.inputs, rate=plan.fee_rate) => JSON.parse(runtime.tangem_test_prepare(JSON.stringify(keys), JSON.stringify(inputs), rate));
assert.deepEqual(prepare(), plan); checks++;
assert.equal(runtime.tangem_test_verify(JSON.stringify(plan), JSON.stringify(signatures)), true); checks++;
for (const key of ['fee', 'output_amount', 'destination', 'network', 'transaction_id', 'hashes']) {
  const changed=structuredClone(plan);
  changed[key] = ['fee','output_amount'].includes(key) ? 1 : key === 'hashes' ? ['00'.repeat(32),'00'.repeat(32)] : 'mainnet';
  assert.throws(() => runtime.tangem_test_verify(JSON.stringify(changed), JSON.stringify(signatures))); checks++;
}
assert.throws(() => runtime.tangem_test_verify(JSON.stringify(plan), JSON.stringify([...signatures].reverse()))); checks++;
assert.throws(() => runtime.tangem_test_verify(JSON.stringify(plan), JSON.stringify([signatures[0]]))); checks++;
assert.throws(() => runtime.tangem_test_verify(JSON.stringify(plan), JSON.stringify(['00'.repeat(64),signatures[1]]))); checks++;
const duplicate = structuredClone(plan.inputs); duplicate[1].tx_id=duplicate[0].tx_id;duplicate[1].index=duplicate[0].index;
assert.throws(() => prepare(plan.public_keys,duplicate)); checks++;
const wrongScript=structuredClone(plan.inputs);wrongScript[0].script_public_key[34]=0xac;
assert.throws(() => prepare(plan.public_keys,wrongScript)); checks++;
assert.throws(() => prepare(plan.public_keys,plan.inputs,100000)); checks++;
assert.throws(() => prepare(plan.public_keys,[plan.inputs[0]])); checks++;
const excessive = structuredClone(plan.inputs); excessive[0].amount=Number.MAX_SAFE_INTEGER;
assert.throws(() => prepare(plan.public_keys,excessive)); checks++;
console.log(`Passed ${checks} bundled WASM funded-test checks`);
