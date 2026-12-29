# KIP-22 M5 send modes audit

## Scope

Standard, Privacy, and Decoy use the existing send planner and coin-control limits on Mainnet and Testnet 10. Standard allows one to four recipients and up to one change output. Privacy allows one to four recipients and two to four change outputs. Decoy uses one recipient and four wallet-owned change outputs, including one amount matching the recipient. The existing eight-input limit applies. The protocol carries the reviewed transaction and its ownership paths. The M5 displays payment and verified change for each output, including the wallet-owned Decoy output under Change.

## Firmware review

| File | Change and check |
| --- | --- |
| `wallet/pskt.rs` | The unsigned parser checks every signature count. The KIP-22 validator checks all input and output bounds, rejects repeated outpoints, checks amounts before summation, and verifies native transaction and script constraints. It accepts existing supported recipient script types, including valid compressed ECDSA destination keys. Ownership verification derives every input and all marked change from the active seed. The signer verifies ownership first, computes every signature, then attaches them together. |
| `handlers/camera_loop.rs` | The scanner checks KIP-22 input and change ownership before entering the review, so an untrusted QR cannot label a payment as verified change. Uses the existing active-slot seed derivation and zeroizing seed type. |
| `ui/screens.rs` | The KIP-22 review labels payment and verified change independently of output ordering. Every output retains its amount and full address review. |
| `ui/redraw.rs` | The KIP-22 final confirmation sums all payment-class outputs, preserving the existing fee display. This works with shuffled output order. |

The v8 wire format, network tagging, derivation path encoding, and existing multi-frame QR transport are retained. No firmware build hash edit is included in this delta. Confirmations and vault code are outside this change.

## Verification

- The unsigned M5 CoreS3 development compile, all eight M5 host tests, and the unsigned generic iOS Debug build passed.
- The pinned runtime rebuilt and the bridge verified 65 exports.
- The bundled runtime and firmware host signer passed five eight-input cases per network. These cover four-recipient Standard with change, Standard Send Max, Privacy with two and four change outputs, and Decoy with exactly one matching change amount.
- The cross-repository tests verify all final witnesses and exercise duplicate outpoints, a wrong eighth-input path, wrong change ownership, altered network or transaction bytes, and malformed or corrupted signatures.
- QR frame generation passed for the largest requests. Returned payload sizes fit the existing firmware buffer and the companion frame count limit.
- The existing Standard regression passed 33 signing rounds and 116 rejection cases. The modeled vault transport passed 10 round trips and 32 rejection cases.

## Physical CoreS3 results

- Testnet 10. The operator reported successful Standard, Privacy, and Decoy sends. A follow-up transaction successfully spent a confirmed receive UTXO and a change UTXO together as two inputs.
- Mainnet. The operator reported successful Standard, Privacy, and Decoy sends, including spending change.
- These were live tests on the development build. The largest eight-input layouts were verified in the host harness. The operator did not specify the maximum input count used on hardware.
- The operator observed a brief pause after the final-frame beep before the review appeared. The firmware plays a blocking 60 ms chirp, then synchronously parses the request, derives the BIP39 seed, and verifies ownership of every input and all declared change before opening review. This explains where the delay can arise. The device timing was not instrumented.

The final verification reran the unsigned iOS and M5 development builds, firmware host tests, and the cross-network signing checks after the reported hardware run.

## Firmware diff

The baseline is the local Mainnet single-input implementation immediately before this work. Each hunk below is the complete incremental source delta for the named firmware file.

```diff
--- a/bootloader/src/wallet/pskt.rs
+++ b/bootloader/src/wallet/pskt.rs
@@ -1704,7 +1704,7 @@
             output.network_derivation_index = u32::from_le_bytes(r.read_bytes(4)?.try_into().unwrap());
         }
         if tx.kip22 {
-            if flags != 0 || tx.inputs[0].sig_count != 0 || r.remaining() != 0 {
+            if flags != 0 || tx.inputs[..ni].iter().any(|input| input.sig_count != 0) || r.remaining() != 0 {
                 return Err(PsktError::InvalidVaultSigningContext);
             }
             return validate_kip22(tx);
@@ -2364,24 +2364,39 @@
 fn validate_kip22(tx: &Transaction) -> Result<(), PsktError> {
     let invalid = || PsktError::InvalidVaultSigningContext;
     if !tx.kip22 || !tx.network_paths || !matches!(tx.funding_network, 1 | 2) || tx.version != 0
-        || tx.num_inputs != 1 || !(1..=2).contains(&tx.num_outputs) || !tx.is_native()
+        || !(1..=MAX_INPUTS).contains(&tx.num_inputs) || !(1..=MAX_OUTPUTS).contains(&tx.num_outputs)
+        || !tx.is_native()
         || tx.locktime != 0 || tx.gas != 0 || tx.payload_len != 0 || tx.has_stealth_tweak {
         return Err(invalid());
     }
-    let input = &tx.inputs[0];
-    let redeem = tx.redeem_bytes(0);
-    if !(1..=2).contains(&input.derivation_chain) || input.network_derivation_index >= 10_000
-        || input.sequence != 0 || input.sig_op_count != 1 || input.vault_signing_action != 0
-        || redeem.len() != 34 || redeem[0] != 0x20 || redeem[33] != 0xac
-        || !kip22_script_matches(&input.utxo_entry.script_public_key, redeem) {
-        return Err(invalid());
+    let mut total = 0u64;
+    for (index, input) in tx.inputs[..tx.num_inputs].iter().enumerate() {
+        let redeem = tx.redeem_bytes(index);
+        if !(1..=2).contains(&input.derivation_chain) || input.network_derivation_index >= 10_000
+            || input.sequence != 0 || input.sig_op_count != 1 || input.vault_signing_action != 0
+            || input.utxo_entry.amount == 0
+            || redeem.len() != 34 || redeem[0] != 0x20 || redeem[33] != 0xac
+            || !kip22_script_matches(&input.utxo_entry.script_public_key, redeem) {
+            return Err(invalid());
+        }
+        if tx.inputs[..index].iter().any(|other| {
+            other.previous_outpoint.transaction_id == input.previous_outpoint.transaction_id
+                && other.previous_outpoint.index == input.previous_outpoint.index
+        }) {
+            return Err(invalid());
+        }
+        total = total.checked_add(input.utxo_entry.amount)
+            .filter(|total| *total <= 9_007_199_254_740_991).ok_or_else(invalid)?;
     }
     let mut sum = 0u64;
     let mut recipients = 0;
     for output in &tx.outputs[..tx.num_outputs] {
         let spk = &output.script_public_key;
         let known = (spk.script_len == 34 && spk.script[0] == 0x20 && spk.script[33] == 0xac)
-            || (spk.script_len == 35 && spk.script[0..2] == [0xaa, 0x20] && spk.script[34] == 0x87);
+            || (spk.script_len == 35 && spk.script[0..2] == [0xaa, 0x20] && spk.script[34] == 0x87)
+            || (spk.script_len == 35 && spk.script[0] == 0x21 && spk.script[34] == 0xab
+                && matches!(spk.script[1], 0x02 | 0x03)
+                && k256::PublicKey::from_sec1_bytes(&spk.script[1..34]).is_ok());
         if !known || spk.version != 0 || output.has_covenant || output.value < 66_900 {
             return Err(invalid());
         }
@@ -2392,7 +2407,9 @@
         }
         sum = sum.checked_add(output.value).ok_or_else(invalid)?;
     }
-    if recipients != 1 || sum >= input.utxo_entry.amount { return Err(invalid()); }
+    if !(1..=4).contains(&recipients) || tx.num_outputs - recipients > 4 || sum >= total {
+        return Err(invalid());
+    }
     Ok(())
 }
 
@@ -2401,44 +2418,70 @@
         && spk.script[34] == 0x87 && spk.script[2..34] == super::sighash::blake2b_hash(redeem)
 }
 
-fn sign_kip22_transaction(tx: &mut Transaction, seed: &[u8; 64], sighash_type: SigHashType) -> Result<usize, PsktError> {
-    use super::{bip32, sighash};
+pub fn validate_kip22_ownership(
+    tx: &Transaction, seed: &[u8; 64],
+) -> Result<super::bip32::ExtendedPrivKey, PsktError> {
+    use super::bip32;
     validate_kip22(tx)?;
-    if sighash_type.to_byte() != 1 || tx.inputs[0].sig_count != 0 {
-        return Err(PsktError::InvalidVaultSigningContext);
-    }
     let account = bip32::derive_path(seed, &bip32::KIP22_ACCOUNT_PATH)
         .map_err(|_| PsktError::AccountDerivationFailed)?;
-    let derive = |chain, index| bip32::derive_child(&account, chain)
-        .and_then(|key| bip32::derive_child(&key, index))
-        .map_err(|_| PsktError::InputKeyDerivationFailed(0));
-    let input = &tx.inputs[0];
-    let key = derive(u32::from(input.derivation_chain - 1), input.network_derivation_index)?;
-    let public = key.public_key_x_only().map_err(|_| PsktError::InputKeyDerivationFailed(0))?;
-    if tx.redeem_bytes(0)[1..33] != public { return Err(PsktError::InvalidVaultSigningContext); }
-    for output in &tx.outputs[..tx.num_outputs] {
+    for (index, input) in tx.inputs[..tx.num_inputs].iter().enumerate() {
+        let public = kip22_child(&account, u32::from(input.derivation_chain - 1),
+            input.network_derivation_index)
+            .and_then(|key| key.public_key_x_only())
+            .map_err(|_| PsktError::InputKeyDerivationFailed(index as _))?;
+        if tx.redeem_bytes(index)[1..33] != public {
+            return Err(PsktError::InputDerivationMismatch(index as _));
+        }
+    }
+    for (index, output) in tx.outputs[..tx.num_outputs].iter().enumerate() {
         if output.derivation_chain == 2 {
-            let change = derive(1, output.network_derivation_index)?.public_key_x_only()
-                .map_err(|_| PsktError::InputKeyDerivationFailed(0))?;
+            let change = kip22_child(&account, 1, output.network_derivation_index)
+                .and_then(|key| key.public_key_x_only())
+                .map_err(|_| PsktError::ChangeDerivationMismatch(index as _))?;
             let mut redeem = [0u8; 34];
             redeem[0] = 0x20;
             redeem[1..33].copy_from_slice(&change);
             redeem[33] = 0xac;
             if !kip22_script_matches(&output.script_public_key, &redeem) {
-                return Err(PsktError::InvalidVaultSigningContext);
+                return Err(PsktError::ChangeDerivationMismatch(index as _));
             }
         }
     }
-    let sig = sighash::sign_input(tx, 0, key.private_key_bytes(), sighash_type)
-        .map_err(|_| PsktError::InputSignatureFailed(0))?;
-    let input = &mut tx.inputs[0];
-    input.signature = sig.bytes;
-    input.sig_len = 64;
-    input.sighash_type = 1;
-    input.sigs[0].signature = sig.bytes;
-    input.sigs[0].sighash_type = 1;
-    input.sigs[0].pubkey_pos = 0;
-    input.sigs[0].present = true;
-    input.sig_count = 1;
-    Ok(1)
-}
+    Ok(account)
+}
+
+fn kip22_child(
+    account: &super::bip32::ExtendedPrivKey, chain: u32, index: u32,
+) -> Result<super::bip32::ExtendedPrivKey, super::bip32::Bip32Error> {
+    super::bip32::derive_child(account, chain)
+        .and_then(|key| super::bip32::derive_child(&key, index))
+}
+
+fn sign_kip22_transaction(tx: &mut Transaction, seed: &[u8; 64], sighash_type: SigHashType) -> Result<usize, PsktError> {
+    if tx.num_inputs > MAX_INPUTS || sighash_type.to_byte() != 1
+        || tx.inputs[..tx.num_inputs].iter().any(|input| input.sig_count != 0) {
+        return Err(PsktError::InvalidVaultSigningContext);
+    }
+    let account = validate_kip22_ownership(tx, seed)?;
+    let mut signatures = [[0u8; 64]; MAX_INPUTS];
+    for (index, signature) in signatures[..tx.num_inputs].iter_mut().enumerate() {
+        let input = &tx.inputs[index];
+        let key = kip22_child(&account, u32::from(input.derivation_chain - 1),
+            input.network_derivation_index)
+            .map_err(|_| PsktError::InputKeyDerivationFailed(index as _))?;
+        *signature = super::sighash::sign_input(tx, index, key.private_key_bytes(), sighash_type)
+            .map_err(|_| PsktError::InputSignatureFailed(index as _))?.bytes;
+    }
+    for (input, signature) in tx.inputs[..tx.num_inputs].iter_mut().zip(signatures) {
+        input.signature = signature;
+        input.sig_len = 64;
+        input.sighash_type = 1;
+        input.sigs[0].signature = signature;
+        input.sigs[0].sighash_type = 1;
+        input.sigs[0].pubkey_pos = 0;
+        input.sigs[0].present = true;
+        input.sig_count = 1;
+    }
+    Ok(tx.num_inputs)
+}
--- a/bootloader/src/handlers/camera_loop.rs
+++ b/bootloader/src/handlers/camera_loop.rs
@@ -408,6 +408,23 @@
             // v2/v3 KSPT: partially signed (from another signer)
             match wallet::pskt::parse_signed_pskt_v2(data, &mut ad.demo_tx) {
                 Ok(()) => {
+                    if ad.demo_tx.kip22 {
+                        let verified = ad.seed_mgr.active_slot().is_some_and(|slot| {
+                            if slot.is_raw_key() || ad.word_count == 0 {
+                                return false;
+                            }
+                            let seed = crate::app::signing::derive_seed(
+                                &ad.mnemonic_indices, ad.word_count, slot.passphrase_str());
+                            wallet::pskt::validate_kip22_ownership(&ad.demo_tx, &seed.bytes).is_ok()
+                        });
+                        if !verified {
+                            boot_display.draw_tx_error_screen("Invalid KIP-22", "Check the active seed");
+                            sound::beep_error(delay);
+                            ad.app.state = crate::app::input::AppState::Rejected;
+                            ad.needs_redraw = false;
+                            return;
+                        }
+                    }
                     ad.tx_input_format = crate::app::data::TxInputFormat::KsptV2;
                     let (present, required) = wallet::pskt::signature_status(&ad.demo_tx);
                     ad.tx_sigs_present = present;
--- a/bootloader/src/ui/screens.rs
+++ b/bootloader/src/ui/screens.rs
@@ -568,8 +568,14 @@
                 // out_idx stays 0-based for array indexing.
                 let display_idx = out_idx + 1;
                 let mut title = heapless::String::<32>::new();
+                if tx.kip22 {
+                    is_change = output.derivation_chain == 2;
+                    is_own = false;
+                }
                 if is_change {
                     write!(&mut title, "OUTPUT {display_idx} (CHANGE)").ok();
+                } else if tx.kip22 {
+                    write!(&mut title, "OUTPUT {display_idx} (PAYMENT)").ok();
                 } else if is_own {
                     write!(&mut title, "OUTPUT {display_idx} (OWN)").ok();
                 } else {
--- a/bootloader/src/ui/redraw.rs
+++ b/bootloader/src/ui/redraw.rs
@@ -457,14 +457,16 @@
                 }
                 crate::app::input::AppState::ConfirmTx => {
                     let mut amt_buf = [0u8; 20];
-                    let recipient = if ad.demo_tx.kip22 {
+                    let recipient_total = if ad.demo_tx.kip22 {
                         ad.demo_tx.outputs[..ad.demo_tx.num_outputs].iter()
-                            .find(|output| output.derivation_chain == 0)
+                            .filter(|output| output.derivation_chain == 0)
+                            .map(|output| output.value)
+                            .sum()
                     } else {
-                        ad.demo_tx.outputs.first()
+                        ad.demo_tx.outputs.first().map_or(0, |output| output.value)
                     };
                     let amt_len = wallet::transaction::Transaction::format_kas(
-                        recipient.map_or(0, |output| output.value), &mut amt_buf);
+                        recipient_total, &mut amt_buf);
                     let mut fee_buf_fmt = [0u8; 20];
                     let fee_len = wallet::transaction::Transaction::format_kas(
                         ad.demo_tx.fee(), &mut fee_buf_fmt);
```
