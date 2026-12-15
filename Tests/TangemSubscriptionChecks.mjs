// Offline checks of the actual bridge method and bundled runtimes. Public fixtures only.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import * as legacy from '../KasSigner/Resources/Web/pkg/kassee_web.js';
import * as current from '../KasSigner/Resources/Web/pkg/kassee_tx.js';
legacy.initSync({module:fs.readFileSync(new URL('../KasSigner/Resources/Web/pkg/kassee_web_bg.wasm',import.meta.url))});
current.initSync({module:fs.readFileSync(new URL('../KasSigner/Resources/Web/pkg/kassee_tx_bg.wasm',import.meta.url))});
const bridge=fs.readFileSync(new URL('../KasSigner/Resources/Web/bridge.html',import.meta.url),'utf8');
const method=bridge.match(/buildUTXOSubscriptionRequest\(address, requestID, tangem = false\) \{[\s\S]*?\n      \}/)?.[0];
assert.ok(method,'subscription bridge method exists');
const api=new Function('module','transactionModule',`return ({${method}})`)(legacy,current);
const fixture=JSON.parse(fs.readFileSync(new URL('Fixtures/TangemNormalSend.json',import.meta.url)));
const addresses=[fixture.plan.wallet.receive_addresses[0],fixture.plan.wallet.change_addresses[0],
 'kaspa:qyp0r5mcq4rd5grj3652ra09u5dcgwqq9ntuswp247nama5quyj40eq03sc2dkx'];
for(const address of addresses){
 const key=Buffer.from(JSON.parse(current.decode_address(address)).payload,'hex');
 assert.equal(key.length,33);
 const routed=Buffer.from(api.buildUTXOSubscriptionRequest(address,7n,true));
 assert.deepEqual(routed,Buffer.from(current.tangem_utxo_subscribe_request(address,7n)));
 assert.ok(routed.includes(key),'all 33 key bytes are retained');
 assert.equal(routed.length,60);
 assert.equal(routed.readBigUInt64LE(1),7n);
 assert.equal(routed[9],3); // Subscribe operation.
 assert.equal(routed.readUInt32LE(10),46); // Serialized scope length.
 assert.deepEqual([...routed.subarray(14,17)],[1,0,4]); // Scope v1, one-byte UtxosChanged enum.
 assert.equal(routed.readUInt32LE(17),1); // One address; no nested serialization wrapper.
 assert.equal(routed[21],address.startsWith('kaspatest:')?1:0);
 assert.equal(routed[22],1); // ECDSA address version.
 assert.equal(routed.readUInt32LE(23),33);
 assert.deepEqual(routed.subarray(27),key);
 assert.ok(!Buffer.from(legacy.build_utxo_subscribe_request(address,7n)).includes(key),'fixture reproduces the old truncation');
}
const words='abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about';
const wallet=JSON.parse(current.restore_testnet10_wallet(words)).wallet;
const mainnet=JSON.parse(current.import_kpub(wallet.kpub,'mainnet'));
for(const address of [wallet.receive_addresses[0],wallet.change_addresses[0],mainnet.receive_addresses[0]]){
 const expected=Buffer.from(legacy.build_utxo_subscribe_request(address,9n));
 assert.deepEqual(Buffer.from(api.buildUTXOSubscriptionRequest(address,9n)),expected);
 assert.deepEqual(Buffer.from(api.buildUTXOSubscriptionRequest(address,9n,false)),expected);
}
console.log('PASS: Tangem receive/change subscriptions preserve 33-byte keys; future Mainnet encoding works; M5/Hot Wallet default requests are unchanged');
