# KIP-22 M5Stack Testnet 10 audit

Firmware baseline is BRT fork main at `3d843e2`. The companion baseline is
`quantum-upgrades` at `e373d70e`. Existing local confirmation edits are separate.
All source changes are local and uncommitted. The build used the installed ESP toolchain
and the M5Stack development feature set with no production signing.

## Firmware change rationale

| File | Reason for the diff |
| --- | --- |
| `app/data.rs` | Add one watch-only menu item. Existing export choices retain their positions. |
| `handlers/export.rs` | Route the new item to an HD-seed-only public derivation. Clear the temporary seed bytes and force a single labeled QR to preserve its format tag. Return directly from that QR so Standard format choices cannot strip the tag. |
| `wallet/bip32.rs` | Define purpose-22 account zero once for export and signing. |
| `wallet/xpub.rs` | Reuse the existing public serialization, with the purpose-22 parent fingerprint and a bounded `kip22:` label. |
| `wallet/transaction.rs` | Carry the request type in the already-zeroed in-memory transaction state. |
| `handlers/camera_loop.rs` | Route KSPT v8 to the compact parser and report a scoped rejection on invalid requests. |
| `wallet/pskt.rs` | Keep v8 distinct from previous versions. Require one ordinary Testnet 10 input, one external recipient, optional change, a canonical redeem commitment, bounded derivation paths, valid totals, and no extra payload. Independently derive and verify the signing input and any claimed change before signing with the existing SIGHASH_ALL routine. Preserve the exact transaction and derivation context on return. |
| `app/signing.rs` | Use the selected HD seed and single-signature QR flow rather than searching the multisig seed pool for v8. |
| `ui/screens.rs` | Label the transaction review as KIP-22 Testnet 10. Show every output using the established address renderer. The screen does not assume an output is owned from a KIP-22 change hint. That hint must pass the signer check. |
| `tests/host-wallet/lib.rs`, `wallet.rs`, `main.rs` | Compile and check the actual public export and firmware signer on the host using public vectors. Extend only the host driver for v8 and selected-seed handling. |

## Verification

- Unsigned M5Stack development firmware build and unsigned iOS Debug build passed.
- Firmware host suite passed 8 tests. The iOS Rust runtime passed 91 tests.
- The KIP-22 bridge and host signer completed receive-input and change-input
  round trips with public fixtures. The iOS runtime verified and finalized the
  returned signature. Wrong seed, network, input count or path, false change
  path, trailing bytes, raw signing, and tampered returns were rejected.
- Existing Standard Testnet firmware transport passed 33 round trips and
  rejected 116 invalid cases. The vault transport audit passed both modeled
  and actual host-firmware cases, including multisig.
- User-verified on physical M5Stack with the development firmware. A new test
  seed exported via the labeled public QR imported successfully into KasSigner-iOS
  on Testnet 10. Receive and change addresses loaded. A single receive-input
  payment to an existing KIP-22 wallet and a second payment spending its change
  both signed and broadcast successfully. The first payment displayed Confirmed.

## Defer until the next M5 firmware update

- Route KIP-22 sends to the ordinary **Confirm Transaction** screen. The current
  final confirmation labels non-multisig P2SH as **Confirm Covenant**, even for
  the dedicated KIP-22 signing path. Preserve the existing covenant screen for
  actual covenant spends.
- Shorten the Watch-Only menu title to **KIP-22 Testnet 10** and reuse the icon
  from **kpub as QR**. The current text extends beyond the card boundary.
- Apply and audit these together with the next approved firmware update. Neither
  change warrants a standalone flash. The firmware patch below excludes both.

## Verbatim firmware diff

This is the complete implementation diff against the baseline. The subsequent
physical development build regenerated `bootloader/src/firmware_hash.rs`. That
build output is excluded below and remains in the local firmware checkout.
The hunk headers identify the location of each added, changed, or removed line.

```diff
diff --git a/bootloader/src/app/data.rs b/bootloader/src/app/data.rs
index 1b8210c..5cfc61a 100644
--- a/bootloader/src/app/data.rs
+++ b/bootloader/src/app/data.rs
@@ -396,7 +396,7 @@ pub fn new() -> Self {
                 &["Show Seed Words", "QR Export", "Backup to SD"]
             ),
             watch_only_menu: crate::app::input::Menu::from_items(
-                &["kpub as QR", "kpub to SD"]
+                &["kpub as QR", "kpub to SD", "KIP-22 Testnet 10 QR"]
             ),
             signing_keys_menu: crate::app::input::Menu::from_items(
                 &["xprv Account", "Private Key"]
diff --git a/bootloader/src/app/signing.rs b/bootloader/src/app/signing.rs
index 79fd0e6..6c250e3 100644
--- a/bootloader/src/app/signing.rs
+++ b/bootloader/src/app/signing.rs
@@ -722,7 +722,7 @@ pub fn handle_signing_step(
                                 let (st, _) = wallet::pskt::analyze_input_script(&ad.demo_tx, i);
                                 st == wallet::transaction::ScriptType::Multisig || st == wallet::transaction::ScriptType::P2SH
                             });
-                            if has_multisig {
+                            if has_multisig && !ad.demo_tx.kip22 {
                                 // Multisig: sign with ALL loaded seed slots
                                 match sign_and_serialize_multisig(
                                     &mut ad.demo_tx, &ad.seed_mgr,
@@ -857,7 +857,7 @@ pub fn handle_signing_step(
                         st == wallet::transaction::ScriptType::Multisig
                             || st == wallet::transaction::ScriptType::P2SH
                     });
-                    if !is_multisig {
+                    if !is_multisig || ad.demo_tx.kip22 {
                         ad.signed_qr_large = false;
                         ad.signed_qr_mode = 0;
                         ad.signed_qr_nframes = 0;
diff --git a/bootloader/src/handlers/camera_loop.rs b/bootloader/src/handlers/camera_loop.rs
index fe735bc..38e1428 100644
--- a/bootloader/src/handlers/camera_loop.rs
+++ b/bootloader/src/handlers/camera_loop.rs
@@ -404,7 +404,7 @@ fn process_confirmed_qr(
     } else if len >= 4 && &data[..4] == b"KSPT" {
         // KSPT transaction — check version
         let pskt_version = if len >= 5 { data[4] } else { 0x01 };
-        if pskt_version == 0x02 || pskt_version == 0x03 || pskt_version == 0x05 || pskt_version == 0x06 || pskt_version == 0x07 {
+        if pskt_version == 0x02 || pskt_version == 0x03 || pskt_version == 0x05 || pskt_version == 0x06 || pskt_version == 0x07 || pskt_version == 0x08 {
             // v2/v3 KSPT: partially signed (from another signer)
             match wallet::pskt::parse_signed_pskt_v2(data, &mut ad.demo_tx) {
                 Ok(()) => {
@@ -425,7 +425,8 @@ fn process_confirmed_qr(
                         boot_display.draw_tx_error_screen("Use vault signing", "Update companion app");
                     } else if matches!(e,wallet::pskt::PsktError::InvalidVaultSigningContext) {
                         boot_display.draw_tx_error_screen("Invalid request", "Script check failed");
-                    } else if pskt_version==0x05 || pskt_version==0x06 || pskt_version==0x07 {boot_display.draw_tx_error_screen("Invalid vault", "Request rejected");}
+                    } else if pskt_version==0x08 {boot_display.draw_tx_error_screen("Invalid KIP-22", "Request rejected");}
+                    else if pskt_version==0x05 || pskt_version==0x06 || pskt_version==0x07 {boot_display.draw_tx_error_screen("Invalid vault", "Request rejected");}
                     else {boot_display.draw_tx_error_screen("Too many UTXOs", "Consolidate first");}
                     sound::beep_error(delay);
                     ad.app.state = crate::app::input::AppState::Rejected;
diff --git a/bootloader/src/handlers/export.rs b/bootloader/src/handlers/export.rs
index cdd87ed..8bfcdae 100644
--- a/bootloader/src/handlers/export.rs
+++ b/bootloader/src/handlers/export.rs
@@ -297,6 +297,10 @@ pub fn handle_export_touch(
                         }
                     }
                     crate::app::input::AppState::ExportKpub => {
+                        if ad.kpub_data[..ad.kpub_len].starts_with(b"kip22:") {
+                            ad.app.state = crate::app::input::AppState::WatchOnlyMenu;
+                            return Some(true);
+                        }
                         // Full-screen QR: any tap (including back zone) goes to popup or advances
                         if ad.kpub_user_nframes == 1 {
                             // Single frame: tap anywhere → popup (save/back)
@@ -602,7 +606,12 @@ pub fn handle_export_touch(
                             if let Some(item) = tapped_item {
                                 needs_redraw = true;
                                 match item {
-                                    0 => {
+                                    0 | 2 => {
+                                        if item == 2 && (!ad.seed_loaded || !matches!(ad.word_count, 12 | 24)
+                                            || !ad.seed_mgr.active_slot().is_some_and(|slot| !slot.is_raw_key())) {
+                                            boot_display.draw_rejected_screen("Select an HD seed");
+                                            return Some(false);
+                                        }
                                         // kpub as QR (multi-frame)
                                         ad.kpub_nframes = 0;
                                         ad.kpub_user_nframes = 0;
@@ -621,7 +630,20 @@ pub fn handle_export_touch(
                                             wallet::bip39::seed_from_mnemonic_24(&m24, pp)
                                         };
                                         let mut kpub_buf = [0u8; wallet::xpub::KPUB_MAX_LEN];
-                                        match wallet::xpub::derive_and_serialize_kpub(&seed_bytes.bytes, &mut kpub_buf) {
+                                        let mut seed_bytes = seed_bytes;
+                                        let result = if item == 2 {
+                                            wallet::xpub::derive_kip22_qr(&seed_bytes.bytes, &mut kpub_buf)
+                                        } else {
+                                            wallet::xpub::derive_and_serialize_kpub(&seed_bytes.bytes, &mut kpub_buf)
+                                        };
+                                        if item == 2 {
+                                            for byte in &mut seed_bytes.bytes {
+                                                unsafe { core::ptr::write_volatile(byte, 0); }
+                                            }
+                                            ad.kpub_user_nframes = 1;
+                                            ad.kpub_manual_frames = false;
+                                        }
+                                        match result {
                                             Ok(len) => {
                                                 ad.kpub_len = len;
                                                 ad.kpub_data[..len].copy_from_slice(&kpub_buf[..len]);
diff --git a/bootloader/src/ui/screens.rs b/bootloader/src/ui/screens.rs
index 21dc3f7..3c95a65 100644
--- a/bootloader/src/ui/screens.rs
+++ b/bootloader/src/ui/screens.rs
@@ -421,8 +421,9 @@ pub fn draw_tx_page(&mut self, tx: &crate::wallet::transaction::Transaction, pag
 
         if page == 0 {
             // Summary page
-            let tw = measure_header("TX REVIEW");
-            draw_oswald_header(&mut self.display, "TX REVIEW", (320 - tw) / 2, 30, COLOR_TEXT);
+            let title = if tx.kip22 { "KIP-22 TESTNET 10" } else { "TX REVIEW" };
+            let tw = measure_header(title);
+            draw_oswald_header(&mut self.display, title, (320 - tw) / 2, 30, COLOR_TEXT);
             Line::new(Point::new(20, 40), Point::new(300, 40))
                 .into_styled(PrimitiveStyle::with_stroke(KASPA_TEAL, 1))
                 .draw(&mut self.display).ok();
diff --git a/bootloader/src/wallet/bip32.rs b/bootloader/src/wallet/bip32.rs
index b890346..7fae06a 100644
--- a/bootloader/src/wallet/bip32.rs
+++ b/bootloader/src/wallet/bip32.rs
@@ -501,6 +501,11 @@ const KASPA_ACCOUNT_PATH: [u32; 3] = [
     0 | HARDENED_BIT,        // account 0
 ];
 
+/// Purpose-22 account zero, shared by export and signing.
+pub const KIP22_ACCOUNT_PATH: [u32; 3] = [
+    22 | HARDENED_BIT, 111_111 | HARDENED_BIT, HARDENED_BIT,
+];
+
 /// Derive the Kaspa account key at m/44'/111111'/0'.
 /// This is expensive (3 hardened derivations with HMAC-SHA512 each),
 /// but only needs to be done once per seed load.
diff --git a/bootloader/src/wallet/pskt.rs b/bootloader/src/wallet/pskt.rs
index 016b7e2..310baac 100644
--- a/bootloader/src/wallet/pskt.rs
+++ b/bootloader/src/wallet/pskt.rs
@@ -758,6 +758,7 @@ pub fn sign_transaction_multi_addr(
     seed: &[u8; 64],
     sighash_type: SigHashType,
 ) -> Result<usize, PsktError> {
+    if tx.kip22 { return sign_kip22_transaction(tx, seed, sighash_type); }
     if tx.network_paths { return sign_network_transaction(tx, seed, sighash_type); }
     super::vault_signing::validate_legacy_inputs(tx)?;
     use super::sighash;
@@ -1483,12 +1484,13 @@ pub fn signature_status(tx: &Transaction) -> (u8, u8) {
 pub fn serialize_signed_pskt_v2(tx: &Transaction, output: &mut [u8]) -> Result<usize, PsktError> {
     let vault_context = (0..tx.num_inputs).any(|i| tx.inputs[i].vault_signing_action != 0);
     if vault_context { super::vault_signing::validate_request(tx)?; }
-    if tx.funding_network != 0 { validate_funding_context(tx)?; }
+    if tx.kip22 { validate_kip22(tx)?; }
+    else if tx.funding_network != 0 { validate_funding_context(tx)?; }
     let mut w = ByteWriter::new(output);
 
     // Header: "KSPT" + version 0x03 + flags
     w.write_bytes(&PSKT_MAGIC)?;
-    w.write_u8(if tx.network_paths { 7 } else if vault_context { FORMAT_VERSION_VAULT } else if tx.funding_network != 0 { 6 } else { FORMAT_VERSION_V3 })?; // v3: u16 LE redeem_len
+    w.write_u8(if tx.kip22 { 8 } else if tx.network_paths { 7 } else if vault_context { FORMAT_VERSION_VAULT } else if tx.funding_network != 0 { 6 } else { FORMAT_VERSION_V3 })?; // v3: u16 LE redeem_len
     let fully = if is_fully_signed(tx) { 0x01u8 } else { 0x00u8 };
     w.write_u8(fully)?; // flags: 0x01 = fully signed, 0x00 = partial
     if tx.funding_network != 0 { w.write_u8(tx.funding_network - 1)?; }
@@ -1551,7 +1553,7 @@ pub fn serialize_signed_pskt_v2(tx: &Transaction, output: &mut [u8]) -> Result<u
     }
 
     if tx.network_paths {
-        validate_network_paths(tx)?;
+        if !tx.kip22 { validate_network_paths(tx)?; }
         for input in &tx.inputs[..tx.num_inputs] {
             w.write_u8(input.derivation_chain)?;
             w.write_bytes(&input.network_derivation_index.to_le_bytes())?;
@@ -1594,14 +1596,14 @@ pub fn parse_signed_pskt_v2(data: &[u8], tx: &mut Transaction) -> Result<(), Psk
         return Err(PsktError::InvalidMagic);
     }
     let version = r.read_u8()?;
-    if version != 0x02 && version != FORMAT_VERSION_V3 && version != FORMAT_VERSION_VAULT && version != 6 && version != 7 {
+    if version != 0x02 && version != FORMAT_VERSION_V3 && version != FORMAT_VERSION_VAULT && version != 6 && version != 7 && version != 8 {
         return Err(PsktError::UnsupportedVersion);
     }
     let flags = r.read_u8()?;
     if version == FORMAT_VERSION_VAULT && flags > 1 { return Err(PsktError::InvalidVaultSigningContext); } // 0x00=partial, 0x01=fully signed
 
     // Global
-    if version == 6 || version == 7 {
+    if matches!(version, 6..=8) {
         let network = r.read_u8()?;
         if network > 1 || flags > 1 { return Err(PsktError::InvalidVaultSigningContext); }
         tx.funding_network = network + 1;
@@ -1659,7 +1661,7 @@ pub fn parse_signed_pskt_v2(data: &[u8], tx: &mut Transaction) -> Result<(), Psk
         }
 
         // Redeem script for P2SH round-trip (v3: u16 LE, v2: u8)
-        let rs_len = if version == FORMAT_VERSION_V3 || version == FORMAT_VERSION_VAULT || version == 6 || version == 7 {
+        let rs_len = if version == FORMAT_VERSION_V3 || version == FORMAT_VERSION_VAULT || matches!(version, 6..=8) {
             r.read_u16_le()? as usize
         } else {
             r.read_u8()? as usize
@@ -1689,8 +1691,9 @@ pub fn parse_signed_pskt_v2(data: &[u8], tx: &mut Transaction) -> Result<(), Psk
         tx.outputs[i].script_public_key.script[..sl].copy_from_slice(sb);
     }
 
-    if version == 7 {
+    if matches!(version, 7 | 8) {
         tx.network_paths = true;
+        tx.kip22 = version == 8;
         for input in &mut tx.inputs[..tx.num_inputs] {
             input.derivation_chain = r.read_u8()?;
             input.network_derivation_index = u32::from_le_bytes(r.read_bytes(4)?.try_into().unwrap());
@@ -1700,6 +1703,12 @@ pub fn parse_signed_pskt_v2(data: &[u8], tx: &mut Transaction) -> Result<(), Psk
             output.derivation_chain = r.read_u8()?;
             output.network_derivation_index = u32::from_le_bytes(r.read_bytes(4)?.try_into().unwrap());
         }
+        if tx.kip22 {
+            if flags != 0 || tx.inputs[0].sig_count != 0 || r.remaining() != 0 {
+                return Err(PsktError::InvalidVaultSigningContext);
+            }
+            return validate_kip22(tx);
+        }
         validate_network_paths(tx)?;
     }
 
@@ -2350,3 +2359,86 @@ fn sign_network_transaction(tx: &mut Transaction, seed: &[u8;64], sighash_type:
     }
     Ok(tx.num_inputs)
 }
+
+/// Version 8 deliberately accepts only a single native Testnet 10 KIP-22 payment.
+fn validate_kip22(tx: &Transaction) -> Result<(), PsktError> {
+    let invalid = || PsktError::InvalidVaultSigningContext;
+    if !tx.kip22 || !tx.network_paths || tx.funding_network != 2 || tx.version != 0
+        || tx.num_inputs != 1 || !(1..=2).contains(&tx.num_outputs) || !tx.is_native()
+        || tx.locktime != 0 || tx.gas != 0 || tx.payload_len != 0 || tx.has_stealth_tweak {
+        return Err(invalid());
+    }
+    let input = &tx.inputs[0];
+    let redeem = tx.redeem_bytes(0);
+    if !(1..=2).contains(&input.derivation_chain) || input.network_derivation_index >= 10_000
+        || input.sequence != 0 || input.sig_op_count != 1 || input.vault_signing_action != 0
+        || redeem.len() != 34 || redeem[0] != 0x20 || redeem[33] != 0xac
+        || !kip22_script_matches(&input.utxo_entry.script_public_key, redeem) {
+        return Err(invalid());
+    }
+    let mut sum = 0u64;
+    let mut recipients = 0;
+    for output in &tx.outputs[..tx.num_outputs] {
+        let spk = &output.script_public_key;
+        let known = (spk.script_len == 34 && spk.script[0] == 0x20 && spk.script[33] == 0xac)
+            || (spk.script_len == 35 && spk.script[0..2] == [0xaa, 0x20] && spk.script[34] == 0x87);
+        if !known || spk.version != 0 || output.has_covenant || output.value < 66_900 {
+            return Err(invalid());
+        }
+        match output.derivation_chain {
+            0 if output.network_derivation_index == 0 => recipients += 1,
+            2 if output.network_derivation_index < 10_000 => {}
+            _ => return Err(invalid()),
+        }
+        sum = sum.checked_add(output.value).ok_or_else(invalid)?;
+    }
+    if recipients != 1 || sum >= input.utxo_entry.amount { return Err(invalid()); }
+    Ok(())
+}
+
+fn kip22_script_matches(spk: &super::transaction::ScriptPublicKey, redeem: &[u8]) -> bool {
+    spk.version == 0 && spk.script_len == 35 && spk.script[..2] == [0xaa, 0x20]
+        && spk.script[34] == 0x87 && spk.script[2..34] == super::sighash::blake2b_hash(redeem)
+}
+
+fn sign_kip22_transaction(tx: &mut Transaction, seed: &[u8; 64], sighash_type: SigHashType) -> Result<usize, PsktError> {
+    use super::{bip32, sighash};
+    validate_kip22(tx)?;
+    if sighash_type.to_byte() != 1 || tx.inputs[0].sig_count != 0 {
+        return Err(PsktError::InvalidVaultSigningContext);
+    }
+    let account = bip32::derive_path(seed, &bip32::KIP22_ACCOUNT_PATH)
+        .map_err(|_| PsktError::AccountDerivationFailed)?;
+    let derive = |chain, index| bip32::derive_child(&account, chain)
+        .and_then(|key| bip32::derive_child(&key, index))
+        .map_err(|_| PsktError::InputKeyDerivationFailed(0));
+    let input = &tx.inputs[0];
+    let key = derive(u32::from(input.derivation_chain - 1), input.network_derivation_index)?;
+    let public = key.public_key_x_only().map_err(|_| PsktError::InputKeyDerivationFailed(0))?;
+    if tx.redeem_bytes(0)[1..33] != public { return Err(PsktError::InvalidVaultSigningContext); }
+    for output in &tx.outputs[..tx.num_outputs] {
+        if output.derivation_chain == 2 {
+            let change = derive(1, output.network_derivation_index)?.public_key_x_only()
+                .map_err(|_| PsktError::InputKeyDerivationFailed(0))?;
+            let mut redeem = [0u8; 34];
+            redeem[0] = 0x20;
+            redeem[1..33].copy_from_slice(&change);
+            redeem[33] = 0xac;
+            if !kip22_script_matches(&output.script_public_key, &redeem) {
+                return Err(PsktError::InvalidVaultSigningContext);
+            }
+        }
+    }
+    let sig = sighash::sign_input(tx, 0, key.private_key_bytes(), sighash_type)
+        .map_err(|_| PsktError::InputSignatureFailed(0))?;
+    let input = &mut tx.inputs[0];
+    input.signature = sig.bytes;
+    input.sig_len = 64;
+    input.sighash_type = 1;
+    input.sigs[0].signature = sig.bytes;
+    input.sigs[0].sighash_type = 1;
+    input.sigs[0].pubkey_pos = 0;
+    input.sigs[0].present = true;
+    input.sig_count = 1;
+    Ok(1)
+}
diff --git a/bootloader/src/wallet/transaction.rs b/bootloader/src/wallet/transaction.rs
index 88c7137..6917e85 100644
--- a/bootloader/src/wallet/transaction.rs
+++ b/bootloader/src/wallet/transaction.rs
@@ -398,6 +398,7 @@ pub struct Transaction {
     /// Explicit v6 display context: 0 legacy, 1 mainnet, 2 Testnet 10. Not signed consensus data.
     pub funding_network: u8,
     pub network_paths: bool,
+    pub kip22: bool,
     pub version: u16,
     pub inputs: [TransactionInput; MAX_INPUTS],
     pub num_inputs: usize,
diff --git a/bootloader/src/wallet/xpub.rs b/bootloader/src/wallet/xpub.rs
index 8370bca..559b65c 100644
--- a/bootloader/src/wallet/xpub.rs
+++ b/bootloader/src/wallet/xpub.rs
@@ -238,6 +238,19 @@ pub fn derive_and_serialize_kpub(
     Ok(len)
 }
 
+/// Public-only account QR for KasSigner-iOS on Testnet 10.
+pub fn derive_kip22_qr(seed: &[u8; 64], out: &mut [u8; KPUB_MAX_LEN]) -> Result<usize, Bip32Error> {
+    let path = super::bip32::KIP22_ACCOUNT_PATH;
+    let parent = derive_path(seed, &path[..2])?.public_key_compressed()?;
+    let account = derive_path(seed, &path)?;
+    let len = serialize_kpub(&account, &parent, path[2], out)?;
+    let prefix = b"kip22:";
+    if len + prefix.len() > out.len() { return Err(Bip32Error::InvalidKey); }
+    out.copy_within(..len, prefix.len());
+    out[..prefix.len()].copy_from_slice(prefix);
+    Ok(len + prefix.len())
+}
+
 /// Derive the account-level extended key at m/44'/111111'/0' and
 /// produce the **raw 78-byte serialized payload** (same layout as the
 /// base58-decoded body of a legacy kpub string, without the base58
diff --git a/tests/host-wallet/lib.rs b/tests/host-wallet/lib.rs
index 1307f59..c472448 100644
--- a/tests/host-wallet/lib.rs
+++ b/tests/host-wallet/lib.rs
@@ -6,10 +6,28 @@ macro_rules! log {
     ($($argument:tt)*) => {};
 }
 pub mod wallet;
+#[path = "../../bootloader/src/qr/payload.rs"]
+pub mod qr_payload;
+pub mod qr {
+    pub use crate::qr_payload as payload;
+}
 
 #[cfg(test)]
 mod tests {
     use super::wallet;
+    #[test]
+    fn kip22_qr_exports_only_the_purpose_22_public_key() {
+        let mut buf = [0; wallet::xpub::KPUB_MAX_LEN];
+        let len = wallet::xpub::derive_kip22_qr(&[7; 64], &mut buf).unwrap();
+        let label = core::str::from_utf8(&buf[..len]).unwrap();
+        let key = label.strip_prefix("kip22:").unwrap();
+        let encoded = wallet::xpub::import_kpub(key.as_bytes()).unwrap();
+        let expected = wallet::bip32::derive_path(&[7; 64], &wallet::bip32::KIP22_ACCOUNT_PATH)
+            .unwrap().to_xpub().unwrap();
+        assert_eq!(encoded.pubkey, expected.pubkey);
+        assert_eq!(encoded.chain_code, expected.chain_code);
+    }
+
     #[test]
     fn existing_kspt_regressions() {
         let (passed, total) = wallet::pskt::run_pskt_tests();
diff --git a/tests/host-wallet/main.rs b/tests/host-wallet/main.rs
index 316291e..4bb5e21 100644
--- a/tests/host-wallet/main.rs
+++ b/tests/host-wallet/main.rs
@@ -27,7 +27,7 @@ fn main() {
                 .map_err(|e| e.to_string())?;
             let mut tx = Box::new(wallet::transaction::Transaction::new());
             match request.get(4) {
-                Some(2 | 3 | 5 | 6 | 7) => wallet::pskt::parse_signed_pskt_v2(&request, &mut tx),
+                Some(2 | 3 | 5 | 6 | 7 | 8) => wallet::pskt::parse_signed_pskt_v2(&request, &mut tx),
                 _ => wallet::pskt::parse_pskt(&request, &mut tx),
             }
             .map_err(|e| format!("parse: {e:?}"))?;
@@ -56,6 +56,13 @@ fn main() {
                     &[0; 32],
                     wallet::transaction::SigHashType::All,
                 )
+            } else if tx.kip22 {
+                let slot = active.ok_or("Missing active seed")?;
+                wallet::pskt::sign_transaction_multi_addr(
+                    &mut tx,
+                    &seeds[slot].0,
+                    wallet::transaction::SigHashType::All,
+                )
             } else if case["api"].as_str() == Some("multiaddr") {
                 wallet::pskt::sign_transaction_multi_addr(
                     &mut tx,
diff --git a/tests/host-wallet/wallet.rs b/tests/host-wallet/wallet.rs
index 6961c81..0e71c15 100644
--- a/tests/host-wallet/wallet.rs
+++ b/tests/host-wallet/wallet.rs
@@ -21,3 +21,6 @@ pub mod vault_signing;
 
 #[path = "../../bootloader/src/wallet/address.rs"]
 pub mod address;
+
+#[path = "../../bootloader/src/wallet/xpub.rs"]
+pub mod xpub;
```
