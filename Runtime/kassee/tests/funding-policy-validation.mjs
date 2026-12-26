// Offline regression: checksum-valid addresses with invalid curve points must
// fail before funding. Published BIP39 vector and synthetic UTXOs only.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
const file = path.resolve(process.argv[2] ?? "KasSigner/Resources/Web/pkg/kassee_tx.js");
const r = await import(pathToFileURL(file));
r.initSync({ module: fs.readFileSync(file.replace(/\.js$/, "_bg.wasm")) });
const owner = JSON.parse(r.restore_testnet10_wallet(
  "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
)).wallet;
const key = i => r.derive_vault_signing_public_key(owner.kpub, 0, i);
let rejected = 0, accepted = 0;
for (const network of ["mainnet", "testnet-10"]) {
  const addr = i => r.encode_p2pk_address(key(i), network);
  const bad = r.encode_p2pk_address("00".repeat(32), network);
  const w = { ...owner,
    receive_addresses: owner.receive_addresses.map((_, i) => addr(i)),
    change_addresses: owner.change_addresses.map((_, i) => r.encode_p2pk_address(r.derive_vault_signing_public_key(owner.kpub, 1, i), network)) };
  const time = destination => JSON.parse(r.derive_time_locked_destination_versioned(
    w.kpub, 0, destination, 10000n, network, "03".repeat(8), 3));
  const vault = (approved, recovery) => JSON.parse(r.derive_protected_vault_versioned(
    w.kpub, 0, JSON.stringify(approved), recovery, 600n, true, network, 4));
  for (const derive of [() => time(bad), () => vault([bad], addr(2)),
      () => vault([addr(1)], bad), () => vault([addr(1), bad], addr(2))]) {
    assert.throws(derive, /Unsupported vault policy/); rejected++;
  }
  const input = { tx_id: "11".repeat(32), index: 0, amount: 100000000,
    script_public_key: "20" + key(0) + "ac", block_daa_score: 1000,
    derivation_chain: "receive", derivation_index: 0 };
  const fund = d => r.create_versioned_vault_funding_pskb_with_utxos(
    JSON.stringify(w), JSON.stringify(d), 50000000n, 500000n, JSON.stringify([input]));
  for (const valid of [time(addr(1)), vault([addr(1)], addr(2))]) {
    assert.ok(await fund(valid));
    assert.ok(r.vault_live_output_script(valid.redeem_script_hex, valid.vault_address, network)); accepted++;
    // Reconstruct a previously accepted invalid descriptor independently of
    // the now-hardened derivation export, including its matching P2SH hash.
    const fields = valid.contract_type === "timeLock"
      ? ["destination_address"] : ["recovery_address", "approved_addresses"];
    for (const field of fields) {
      const d = structuredClone(valid);
      const before = field === "approved_addresses" ? d[field][0] : d[field];
      const oldKey = JSON.parse(r.decode_address(before)).payload;
      const oldSPK = "000020" + oldKey + "ac";
      assert.ok(d.redeem_script_hex.includes(oldSPK));
      d.redeem_script_hex = d.redeem_script_hex.replaceAll(oldSPK, "000020" + "00".repeat(32) + "ac");
      if (field === "approved_addresses") d[field][0] = bad; else d[field] = bad;
      d.script_hash_hex = r.blake2b_hash(d.redeem_script_hex);
      d.vault_address = r.encode_p2sh_address(d.script_hash_hex, network);
      await assert.rejects(() => fund(d), /Unsupported vault policy/); rejected++;
    }
  }
}
console.log(`PASS: ${accepted} valid Mainnet/TN10 policies fund and pass the spend recognizer; ${rejected} invalid derivations/funding descriptors rejected.`);
