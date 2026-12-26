// Offline checks against the actual generated WASM, including JS error paths.
// Usage: node Runtime/kassee/tests/versioned-vaults.mjs [path/to/module.js]
import assert from "node:assert/strict";
import fs from "node:fs";
import { pathToFileURL } from "node:url";
import path from "node:path";

const modulePath = path.resolve(process.argv[2] ?? "KasSigner/Resources/Web/pkg/kassee_tx.js");
const runtime = await import(pathToFileURL(modulePath));
runtime.initSync({ module: fs.readFileSync(modulePath.replace(/\.js$/, "_bg.wasm")) });
// Published BIP39 test vector only. No user wallet or network connection.
const wallet = JSON.parse(runtime.restore_testnet10_wallet(
  "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
)).wallet;
// Derive real curve points: repeated arbitrary bytes are not always valid keys.
const address = index => runtime.encode_p2pk_address(
  runtime.derive_vault_signing_public_key(wallet.kpub, 0, index), "testnet-10");
const approved = [address(11)];
const recovery = address(31);
const destination = address(12);
const decode = wire => JSON.parse(Buffer.from(Buffer.from(wire, "hex").subarray(4).toString(), "hex").toString())[0];
const utxo = (redeem, amount = 10_100_000) => ({
  tx_id: "11".repeat(32), index: 0, amount,
  script_public_key: [...Buffer.from(`aa20${runtime.blake2b_hash(redeem)}87`, "hex")],
  block_daa_score: 1000, covenant_id: "22".repeat(32),
});

const vault = version => JSON.parse(runtime.derive_protected_vault_versioned(
  wallet.kpub, 0, JSON.stringify(approved), recovery, 600n, true, "testnet-10", version
));
const time = version => JSON.parse(runtime.derive_time_locked_destination_versioned(
  wallet.kpub, 0, destination, 10_000n, "testnet-10", "03".repeat(8), version
));
const oldVault = vault(2);
const newVault = vault(3);
assert.equal(oldVault.redeem_script_hex, JSON.parse(runtime.derive_protected_vault_with_recovery(
  wallet.kpub, 0, JSON.stringify(approved), recovery, 600n, true, "testnet-10"
)).redeem_script_hex);
assert.notEqual(oldVault.vault_address, newVault.vault_address);
assert.equal(time(1).redeem_script_hex, JSON.parse(runtime.derive_time_locked_destination(
  wallet.kpub, 0, destination, 10_000n, "testnet-10", "03".repeat(8)
)).redeem_script_hex);
assert.notEqual(time(1).vault_address, time(2).vault_address);

const spend = (descriptor, version, spendPath = "beginDelay") => runtime.create_protected_vault_versioned_spend_pskb(
  JSON.stringify(utxo(descriptor.redeem_script_hex)), descriptor.owner_public_key,
  JSON.stringify(approved), recovery, destination, 600n, true, spendPath, 500_000n, version
);
assert.throws(() => spend(oldVault, 2), /unspendable legacy pending/);
assert.throws(() => spend(oldVault, 3), /rules do not match/);
assert.throws(() => spend(newVault, 2), /rules do not match/);
const delayed = decode(spend(newVault, 3));
const pending = JSON.parse(runtime.derive_protected_vault_pending_versioned(
  newVault.owner_public_key, destination, recovery, 600n, 3
));
assert.equal(delayed.outputs[0].amount, 9_600_000);
assert.equal(delayed.outputs[0].scriptPublicKey,
  `0000aa20${runtime.blake2b_hash(pending.redeem_script_hex)}87`);
for (const spendPath of ["mature", "cancel"]) {
  const transaction = decode(runtime.create_protected_vault_versioned_pending_spend_pskb(
    JSON.stringify(utxo(pending.redeem_script_hex, 9_600_000)), newVault.owner_public_key,
    recovery, destination, 600n, spendPath, 500_000n, 3
  ));
  assert.equal(transaction.outputs[0].amount, 9_100_000);
  assert.equal(transaction.inputs[0].sequence, spendPath === "mature" ? 600 : 0);
}
const newTime = time(2);
assert.throws(() => runtime.create_time_locked_claim_pskb_versioned(
  JSON.stringify(utxo(newTime.redeem_script_hex)), newTime.owner_public_key, destination,
  10_000n, newTime.nonce_hex, 500_000n, 1
), /rules do not match/);
assert.equal(decode(runtime.create_time_locked_claim_pskb_versioned(
  JSON.stringify(utxo(newTime.redeem_script_hex, 5_000_000)), newTime.owner_public_key, destination,
  10_000n, newTime.nonce_hex, 500_000n, 2
)).outputs[0].amount, 4_500_000);

for (const version of [0, 1, 5, 99]) assert.throws(() => vault(version), /Unsupported/);
for (const version of [0, 4, 99]) assert.throws(() => time(version), /Unsupported/);
assert.throws(() => runtime.derive_protected_vault_versioned(wallet.kpub, 0,
  JSON.stringify(approved), recovery, 600n, false, "testnet-10", 3), /always includes/);
assert.throws(() => runtime.derive_protected_vault_versioned(wallet.kpub, 0,
  JSON.stringify(approved), recovery, 600n, true, "mainnet", 3), /network/);

const fundingInput = {
  tx_id: "33".repeat(32), index: 0, amount: 6_000_000,
  script_public_key: `20${JSON.parse(runtime.decode_address(wallet.receive_addresses[0])).payload}ac`,
  block_daa_score: 1, derivation_chain: "receive", derivation_index: 0,
};
const fund = descriptor => runtime.create_versioned_vault_funding_pskb_with_utxos(
  JSON.stringify(wallet), JSON.stringify(descriptor), 5_000_000n, 500_000n, JSON.stringify([fundingInput])
);
for (const descriptor of [newVault, newTime]) {
  const funding = decode(await fund(descriptor));
  assert.equal(funding.outputs[0].amount, 5_000_000);
  assert.equal(funding.outputs[0].covenantBinding.authorizingInput, 0);
  assert.equal(funding.outputs[1].amount, 500_000);
}
await assert.rejects(() => fund(oldVault), /at least 0.1 KAS/);
await assert.rejects(() => fund(time(1)), /at least 0.1 KAS/);
for (const mutation of [
  { ...newVault, script_version: 2 },
  { ...newVault, owner_public_key: "00".repeat(32) },
  { ...newVault, vault_address: oldVault.vault_address },
  { ...newVault, maximum_fee_sompi: 99 },
  { ...newVault, recovery_path: "cancelPendingWithdrawal" },
  { ...newTime, nonce_hex: "04".repeat(8) },
  { ...newTime, script_version: 99 },
  { ...newTime, network: "mainnet" },
]) await assert.rejects(() => fund(mutation));
// Policy is separate from script validity: a spendable script can still
// produce a transaction that cannot fit the network's mass limits.
const policy = (wire, enforce = false) => JSON.parse(runtime.vault_transaction_policy(wire, 100, enforce));
const delayedWire = spend(newVault, 3);
assert.ok(policy(delayedWire, true).minimum_relay_fee <= 500_000);
const hotSigned = runtime.sign_testnet10_vault_v2_pskb(delayedWire,
  "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about", 0, 0);
assert.deepEqual(policy(delayedWire), policy(hotSigned));
const tinyFunding = await fund(newVault);
assert.throws(() => policy(tinyFunding), /mass limits/);
const safeInput = {...fundingInput, amount: 100_000_000};
const safeFund = fee => runtime.create_versioned_vault_funding_pskb_with_utxos(
  JSON.stringify(wallet), JSON.stringify(newVault), 50_000_000n, fee, JSON.stringify([safeInput]));
const safeFunding = await safeFund(500_000n);
assert.equal(policy(safeFunding, true).storage_mass, 90202);
assert.equal(policy(safeFunding).minimum_relay_fee, 208300);
const taggedInputFunding = await runtime.create_versioned_vault_funding_pskb_with_utxos(
  JSON.stringify(wallet), JSON.stringify(newVault), 50_000_000n, 500_000n,
  JSON.stringify([{...safeInput, covenant_id: "44".repeat(32)}]));
assert.equal(decode(taggedInputFunding).inputs[0].utxoEntry.covenantId, "44".repeat(32));
assert.equal(policy(taggedInputFunding, true).storage_mass, 60202);

const underfundedFee = await safeFund(1n);
assert.equal(policy(underfundedFee).actual_fee, 1);
assert.throws(() => policy(underfundedFee, true), /Minimum relay fee/);
console.log("PASS: versioned vaults, policy, witness sizing, relay fees, mass limits, and legacy compatibility");
