// Offline wire-boundary checks using published BIP39 test vectors only.
// The response encoder models the verified KSPT v3 firmware layout; it does
// not execute firmware or replace physical M5 signing tests.
import assert from "node:assert/strict";
import fs from "node:fs";
import { pathToFileURL } from "node:url";
import path from "node:path";
import { spawnSync } from "node:child_process";
const file = path.resolve(process.argv[2] ?? "KasSigner/Resources/Web/pkg/kassee_tx.js");
const runtime = await import(pathToFileURL(file));
runtime.initSync({module: fs.readFileSync(file.replace(/\.js$/, "_bg.wasm"))});
const mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
const wallet = JSON.parse(runtime.restore_testnet10_wallet(mnemonic)).wallet;
const approved = wallet.receive_addresses[2], recovery = wallet.receive_addresses[1];
const destination = wallet.receive_addresses[3];
const decode = wire => JSON.parse(Buffer.from(Buffer.from(wire, "hex").subarray(4).toString(), "hex").toString())[0];
const encode = object => Buffer.concat([Buffer.from("PSKB"), Buffer.from(Buffer.from(JSON.stringify([object])).toString("hex"))]).toString("hex");
const utxo = (redeem, amount = 100_000_000) => ({tx_id:"11".repeat(32), index:0, amount,
  script_public_key:[...Buffer.from(`aa20${runtime.blake2b_hash(redeem)}87`, "hex")],
  block_daa_score:1000, covenant_id:"22".repeat(32)});

function response(relay, signed, preserveBindings = true) {
  const data = Buffer.from(relay, "hex");
  let offset = 0;
  const take = n => { assert.ok(offset + n <= data.length); const b = data.subarray(offset, offset + n); offset += n; return b; };
  assert.equal(take(4).toString(), "KSPT");
  assert.equal(take(1)[0], 3);
  assert.equal(take(1)[0], 0);
  take(2);
  const inputs = take(1)[0], outputs = take(1)[0];
  take(8 + 20 + 8);
  const payloadLength = take(2).readUInt16LE(); take(payloadLength);
  const header = Buffer.from(data.subarray(0, offset)); header[5] = 1;
  const parts = [header];
  for (let i = 0; i < inputs; i++) {
    const start = offset;
    take(32 + 4 + 8 + 8 + 1 + 2);
    const scriptLength = take(1)[0]; assert.ok(scriptLength < 0xfd); take(scriptLength);
    parts.push(data.subarray(start, offset));
    assert.equal(take(1)[0], 0, "request must be unsigned");
    const redeemStart = offset;
    const redeemLength = take(2).readUInt16LE(); take(redeemLength);
    const signatures = Object.values(decode(signed).inputs[i].partialSigs);
    assert.equal(signatures.length, 1);
    parts.push(Buffer.from([1, 0, 1]), Buffer.from(signatures[0].schnorr, "hex"), data.subarray(redeemStart, offset));
  }
  for (let i = 0; i < outputs; i++) {
    const start = offset; take(8 + 2);
    const scriptLength = take(1)[0]; assert.ok(scriptLength < 0xfd); take(scriptLength);
    parts.push(data.subarray(start, offset));
  }
  const trailer = take(data.length - offset);
  if (preserveBindings) parts.push(trailer);
  return Buffer.concat(parts).toString("hex");
}
function merge(signed, relay, original) {
  return runtime.pskt_verify_and_merge_signed_kspt(signed, relay, original);
}
let positive = 0, rejected = 0;
const firmwareCases = [];
function checkOwner(wire, signed, hasBinding) {
  const relay = runtime.pskt_relay_to_kspt_v2(wire);
  firmwareCases.push({id:`legacy-${firmwareCases.length}`,relay,active:0,original:wire,requiresVault:!!decode(wire).inputs[0].redeemScript});
  const returned = response(relay, signed);
  assert.deepEqual(decode(merge(returned, relay, wire)), decode(signed));
  assert.deepEqual(decode(merge(returned, relay.toUpperCase(), wire)), decode(signed));
  positive++;
  const other = decode(wire); other.outputs[0].amount--;
  assert.throws(() => merge(returned, relay, encode(other)), /relay does not match the PSKB/); rejected++;
  const changed = Buffer.from(returned, "hex"); changed[10] ^= 1;
  assert.throws(() => merge(changed.toString("hex"), relay, wire), /does not match/); rejected++;
  if (hasBinding) {
    // The baseline serialize_signed_pskt_v2 omitted this binding trailer.
    assert.throws(() => merge(response(relay, signed, false), relay, wire), /does not match/); rejected++;
  }
}
for (const version of [2, 3]) {
  const descriptor = JSON.parse(runtime.derive_protected_vault_versioned(wallet.kpub, 0,
    JSON.stringify([approved]), recovery, 600n, true, "testnet-10", version));
  const pending = JSON.parse(runtime.derive_protected_vault_pending_versioned(
    descriptor.owner_public_key, destination, recovery, 600n, version));
  for (const spendPath of ["approved", "beginDelay"]) {
    const target = spendPath === "approved" ? approved : destination;
    const wire = runtime.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(descriptor.redeem_script_hex)),
      descriptor.owner_public_key, JSON.stringify([approved]), recovery, target, 600n, true, spendPath, 500_000n, version);
    checkOwner(wire, runtime.sign_testnet10_vault_v2_pskb(wire, mnemonic, 0, 0), true);
  }
  const mature = runtime.create_protected_vault_versioned_pending_spend_pskb(JSON.stringify(utxo(pending.redeem_script_hex)),
    descriptor.owner_public_key, recovery, destination, 600n, "mature", 500_000n, version);
  checkOwner(mature, runtime.sign_testnet10_vault_v2_pskb(mature, mnemonic, 0, 0), true);
  for (const recoveryPath of ["emergency", "cancel"]) {
    const wire = recoveryPath === "emergency"
      ? runtime.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(descriptor.redeem_script_hex)),
        descriptor.owner_public_key, JSON.stringify([approved]), recovery, recovery, 600n, true, recoveryPath, 500_000n, version)
      : runtime.create_protected_vault_versioned_pending_spend_pskb(JSON.stringify(utxo(pending.redeem_script_hex)),
        descriptor.owner_public_key, recovery, destination, 600n, recoveryPath, 500_000n, version);
    const signed = runtime.sign_testnet10_vault_v2_pskb(wire, mnemonic, 0, 1);
    const relay = runtime.pskt_relay_to_kspt_v2(wire);
    // Recovery keys embedded in a 36-byte versioned address-script push do not have
    // a position in the current standalone-pubkey transport convention.
    assert.throws(() => merge(response(relay, signed), relay, wire), /invalid signature|no matching public key/); rejected++;
  }
}
for (const version of [1, 2]) {
  const descriptor = JSON.parse(runtime.derive_time_locked_destination_versioned(wallet.kpub, 0,
    destination, 10_000n, "testnet-10", "03".repeat(8), version));
  const wire = runtime.create_time_locked_claim_pskb_versioned(JSON.stringify(utxo(descriptor.redeem_script_hex)),
    descriptor.owner_public_key, destination, 10_000n, descriptor.nonce_hex, 500_000n, version);
  checkOwner(wire, runtime.sign_testnet10_time_locked_claim_pskb(wire, mnemonic, 0), false);
}
const descriptor = JSON.parse(runtime.derive_protected_vault_versioned(wallet.kpub, 0,
  JSON.stringify([approved]), recovery, 600n, true, "testnet-10", 3));
const input = {tx_id:"33".repeat(32), index:0, amount:100_000_000,
  script_public_key:`20${JSON.parse(runtime.decode_address(wallet.receive_addresses[0])).payload}ac`,
  block_daa_score:1000, derivation_chain:"receive", derivation_index:0};
const networkFunding = await runtime.create_versioned_vault_funding_pskb_with_utxos(JSON.stringify(wallet),
  JSON.stringify(descriptor), 50_000_000n, 500_000n, JSON.stringify([input]));
// Keep explicit old-wire coverage alongside the separate v6 network suite.
const legacyFunding = decode(networkFunding);
delete legacyFunding.global.proprietaries.fundingNetwork;
const funding = encode(legacyFunding);
checkOwner(funding, runtime.sign_testnet10_funding_pskb(funding, mnemonic), true);
// app/signing.rs chooses the legacy v1 response for P2PK-only funding.
// Its inline bindings must normalize to the exact v3 trailer before verification.
const object = decode(funding), hotFunding = decode(runtime.sign_testnet10_funding_pskb(funding, mnemonic));
const le = (value, width) => { const b = Buffer.alloc(width); if (width === 8) b.writeBigUInt64LE(BigInt(value));
  else if (width === 4) b.writeUInt32LE(value); else b.writeUInt16LE(value); return b; };
const parts = [Buffer.from("KSPT"), Buffer.from([1, 5]), le(1, 2), Buffer.from([1, object.outputs.length]),
  le(0, 8), Buffer.alloc(20), le(0, 8), le(0, 2)];
const entry = object.inputs[0], spk = Buffer.from(entry.utxoEntry.scriptPublicKey, "hex").subarray(2);
const signature = Buffer.from(Object.values(hotFunding.inputs[0].partialSigs)[0].schnorr, "hex");
parts.push(Buffer.from(entry.previousOutpoint.transactionId, "hex"), le(entry.previousOutpoint.index, 4),
  le(entry.utxoEntry.amount, 8), le(entry.sequence, 8), Buffer.from([entry.sigOpCount]), le(0, 2),
  Buffer.from([spk.length]), spk, Buffer.from([64]), signature, Buffer.from([1]));
for (const output of object.outputs) {
  const raw = Buffer.from(output.scriptPublicKey, "hex").subarray(2);
  parts.push(le(output.amount, 8), le(0, 2), Buffer.from([raw.length]), raw);
  if (output.covenantBinding) parts.push(Buffer.from([1]), le(output.covenantBinding.authorizingInput, 2),
    Buffer.from(output.covenantBinding.covenantId, "hex"));
  else parts.push(Buffer.from([0]));
}
const v1Return = Buffer.concat(parts);
const fundingRelay = runtime.pskt_relay_to_kspt_v2(funding);
assert.deepEqual(decode(merge(v1Return.toString("hex"), fundingRelay, funding)), hotFunding); positive++;
const covenantOffset = v1Return.indexOf(Buffer.from(object.outputs[0].covenantBinding.covenantId, "hex"));
assert.ok(covenantOffset > 0);
const changedBinding = Buffer.from(v1Return); changedBinding[covenantOffset] ^= 1;
assert.throws(() => merge(changedBinding.toString("hex"), fundingRelay, funding), /does not match/); rejected++;
const badAuthorizer = Buffer.from(v1Return); badAuthorizer[covenantOffset - 2] = 1;
assert.throws(() => merge(badAuthorizer.toString("hex"), fundingRelay, funding), /out of range/); rejected++;
assert.throws(() => merge(v1Return.subarray(0, v1Return.length - 1).toString("hex"), fundingRelay, funding), /truncated/); rejected++;
console.log(`PASS: ${positive} modeled lossless owner/funding round trips; ${rejected} unsafe or unsupported returns rejected.`);
// Genuine non-vault P2SH requests remain available through the legacy signer.
const ownerKey=JSON.parse(runtime.decode_address(wallet.receive_addresses[0])).payload;
const secondKey=JSON.parse(runtime.decode_address(wallet.receive_addresses[1])).payload;
for(const [id,redeem,signatures] of [
  ["ordinary-p2sh-multisig",`5120${ownerKey}20${secondKey}52ae`,2],
  ["other-covenant",`20${ownerKey}ad51`,1]
]) {
  const object=decode(funding),entry=object.inputs[0];
  entry.redeemScript=redeem;entry.utxoEntry.scriptPublicKey=`0000aa20${runtime.blake2b_hash(redeem)}87`;
  entry.sigOpCount=id.includes("multisig") ? 2:1;
  const wire=encode(object);
  firmwareCases.push({id,relay:runtime.pskt_relay_to_kspt_v2(wire),active:0,original:wire,signatures});
}
// Optional regression run through the actual firmware wallet host driver.
if (process.argv[3]) {
  const run=spawnSync(path.resolve(process.argv[3]),[],{input:JSON.stringify(firmwareCases),encoding:"utf8"});
  assert.equal(run.status,0,run.stderr);
  const responses=JSON.parse(run.stdout);
  assert.equal(responses.length,firmwareCases.length);
  let legacyAccepted=0,formatRejected=0;
  for (const [i,result] of responses.entries()) {
    assert.equal(result.id,firmwareCases[i].id);
    if(firmwareCases[i].requiresVault) {
      assert.match(result.error,/VaultSigningContextRequired/);formatRejected++;continue;
    }
    assert.equal(result.error,undefined,result.error);legacyAccepted++;
    const original=decode(firmwareCases[i].original);
    const merged=decode(merge(result.signed,firmwareCases[i].relay,firmwareCases[i].original));
    original.inputs.forEach((input,j)=>{
      assert.equal(Object.keys(merged.inputs[j].partialSigs).length,firmwareCases[i].signatures ?? 1);
      input.partialSigs=merged.inputs[j].partialSigs;
    });
    assert.deepEqual(merged,original);
  }
  console.log(`PASS: ${legacyAccepted} actual firmware funding/multisig/other-covenant round trips; ${formatRejected} old-format vault requests rejected. No physical hardware executed.`);
}
