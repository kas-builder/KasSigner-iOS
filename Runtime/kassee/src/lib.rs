// KasSee Web — Watch-only companion wallet for KasSigner
// Copyright (C) 2025-2026 KasSigner Project (kassigner@proton.me)
// License: GPL-3.0
//
// lib.rs — WASM entry point. Exports wallet operations to JavaScript.
// All Kaspa logic runs in the browser. No server, no backend.

//! # KasSee Web
//!
//! Watch-only companion wallet for KasSigner, compiled to WebAssembly. This crate
//! is the `wasm-bindgen` boundary: every `pub fn` here and in the `*_api` modules
//! is a JS-callable export. Signing never happens here — KasSee builds *unsigned*
//! transactions (KSPT binary or PSKB bundles), the air-gapped KasSigner signs them,
//! and KasSee broadcasts the result.
//!
//! ## Module map
//! - `kspt` — core KSPT/PSKB transaction construction and the shared script
//!   primitives (opcode table, push helpers); the covenant redeem-script builders
//!   live in its `kspt_*` submodules (oracle-mb, KIP-10, merkle, vault,
//!   state-machine, commit-reveal, crowdfund) and are re-exported as `kspt::build_*`.
//! - `pskt` — PSKT/PSKB wire-format engine (encode/decode, finalize, relay).
//! - `*_api` — JS export surfaces grouped by feature: `adaptor_api`, `stealth_api`,
//!   `oracle_mb_api`, `vault_api`, `covenant_api`, `zk_api`.
//! - `address`, `bip32`, `qr`, `rpc`, `stealth`, `adaptor`, `zkproof` — supporting
//!   primitives (addresses, key derivation, animated QR, node RPC, stealth crypto,
//!   adaptor signatures, Groth16 proofs).
//!
//! ## Flow
//! ```ignore
//! // 1. scan the kpub QR from KasSigner -> derive watch-only wallet state
//! // 2. build an unsigned tx (KSPT/PSKB) with the create_* / covenant_* exports
//! // 3. show it as a QR for KasSigner to sign; scan the signed result back
//! // 4. broadcast with the rpc broadcast export
//! ```

#![allow(clippy::manual_is_multiple_of)]
#![allow(clippy::type_complexity)]
mod adaptor;
mod adaptor_api;
mod address;
mod bip32;
mod covenant_api;
mod kspt;
mod oracle_mb_api;
mod pskt;
mod qr;
mod rpc;
mod stealth;
mod stealth_api;
mod testnet_hot_wallet;
pub mod kip22;
pub mod tangem_test;
pub mod tangem_send;
mod vault_api;
mod vault_policy;
mod vault_discovery;
mod vault_history_body;
mod vault_signing;
mod network_signing;
mod zk_api;
mod zkproof;

/// Authenticate a Testnet discovery hint; live-node UTXO matching is caller-owned.
#[wasm_bindgen]
pub fn verify_external_vault_pending(root: &str, parent: &str, spend: &str, expected_id: &str) -> Result<String, JsValue> {
    let candidate = vault_discovery::verify(root, parent, spend, expected_id).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&candidate).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Explicit network encoding for authenticated pending transitions.
#[wasm_bindgen]
pub fn inspect_external_vault_pending_for_network(root: &str, parent: &str, spend: &str, expected_id: &str, network: &str) -> Result<String, JsValue> {
    let candidate = vault_discovery::inspect_network(root, parent, spend, expected_id, network).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&candidate).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Historical body/ancestry proof only. This does not establish acceptance or
/// live funds; the app must verify a terminal spend before saving a closed record.
#[wasm_bindgen]
pub fn inspect_external_vault_pending(root: &str, parent: &str, spend: &str, expected_id: &str) -> Result<String, JsValue> {
    let candidate = vault_discovery::inspect(root, parent, spend, expected_id).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&candidate).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn discovery_transaction_id_native(tx: &str) -> Result<String, String> {
    let value = serde_json::from_str(tx).map_err(|e| e.to_string())?;
    vault_discovery::transaction_id(&value).map(hex::encode)
}

/// Read-only final discovery gate. No candidate reaches verified status without
/// the configured node's exact live tagged UTXO. Does not modify wallet records.
#[wasm_bindgen]
pub async fn verify_external_vault_pending_on_node(root: &str, parent: &str, spend: &str, expected_id: &str, ws_url: &str) -> Result<String, JsValue> {
    verify_external_vault_pending_on_node_for_network(root,parent,spend,expected_id,ws_url,"testnet-10").await
}

#[wasm_bindgen]
pub async fn verify_external_vault_pending_on_node_for_network(root: &str, parent: &str, spend: &str, expected_id: &str, ws_url: &str, network: &str) -> Result<String, JsValue> {
    let Some(candidate) = vault_discovery::inspect_network(root, parent, spend, expected_id, network).map_err(|e| JsValue::from_str(&e))? else {
        return Ok("null".into());
    };
    let utxos = rpc::fetch_utxos_for_address(ws_url, &candidate.pending_address).await.map_err(|e| JsValue::from_str(&e))?;
    if !utxos.iter().any(|u| u.tx_id.eq_ignore_ascii_case(&candidate.transaction_id) && u.index == 0) {
        return Ok("null".into()); // Configured node confirms this exact output is no longer unspent.
    }
    let verified = vault_discovery::match_live(candidate, &utxos).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&verified).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub async fn verify_external_pending_terminal_on_node(root: &str, destination: &str, pending_address: &str,
    parent: &str, spend: &str, expected_id: &str, source: &str, block_hash: &str, ws_url: &str) -> Result<String, JsValue> {
    let candidate = vault_discovery::pending_terminal(root, destination, parent, spend, expected_id, source)
        .map_err(|e| JsValue::from_str(&e))?;
    confirm_external_terminal(candidate, pending_address, block_hash, ws_url).await
}

#[wasm_bindgen]
pub async fn external_transaction_is_accepted(id: &str, block: &str, ws_url: &str) -> Result<bool, JsValue> {
    let parse = |s: &str| -> Result<[u8;32], JsValue> {
        hex::decode(s).map_err(|_| JsValue::from_str("Invalid acceptance hash"))?.try_into()
            .map_err(|_| JsValue::from_str("Invalid acceptance hash length"))
    };
    rpc::transaction_is_accepted(ws_url, parse(block)?, parse(id)?).await.map_err(|e| JsValue::from_str(&e))
}

/// Authenticate a historical receipt body without asserting current acceptance.
#[wasm_bindgen]
pub fn inspect_external_root_terminal(root: &str, parent: &str, spend: &str,
    expected_id: &str, source: &str) -> Result<String, JsValue> {
    let candidate = vault_discovery::root_terminal(root, parent, spend, expected_id, source)
        .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&candidate).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub async fn verify_external_root_terminal_on_node(root: &str, root_address: &str, parent: &str, spend: &str,
    expected_id: &str, source: &str, block_hash: &str, ws_url: &str) -> Result<String, JsValue> {
    let candidate = vault_discovery::root_terminal(root, parent, spend, expected_id, source)
        .map_err(|e| JsValue::from_str(&e))?;
    confirm_external_terminal(candidate, root_address, block_hash, ws_url).await
}

#[wasm_bindgen]
pub async fn verify_external_time_locked_terminal_on_node(root: &str, address: &str, parent: &str, spend: &str,
    expected_id: &str, funding_id: &str, index: &str, amount: &str, covenant_id: &str, block_hash: &str, ws_url: &str) -> Result<String, JsValue> {
    let index = if index.is_empty() { None } else { Some(index.parse::<u32>().map_err(|_| JsValue::from_str("Invalid funding index"))?) };
    let amount = amount.parse::<u64>().map_err(|_| JsValue::from_str("Invalid funding amount"))?;
    let candidate = vault_discovery::time_locked_terminal(root,parent,spend,expected_id,funding_id,index,amount,covenant_id)
        .map_err(|e| JsValue::from_str(&e))?;
    confirm_external_terminal(candidate,address,block_hash,ws_url).await
}

async fn confirm_external_terminal(candidate: vault_discovery::TerminalCandidate, address: &str,
    block_hash: &str, ws_url: &str) -> Result<String, JsValue> {
    let parse_hash = |s: &str| -> Result<[u8;32], JsValue> {
        hex::decode(s).map_err(|_| JsValue::from_str("Invalid acceptance hash"))?.try_into()
            .map_err(|_| JsValue::from_str("Invalid acceptance hash length"))
    };
    if !rpc::transaction_is_accepted(ws_url, parse_hash(block_hash)?, parse_hash(&candidate.transaction_id)?).await.map_err(|e| JsValue::from_str(&e))? {
        return Ok("null".into());
    }
    let live = rpc::fetch_utxos_for_address(ws_url, address).await.map_err(|e| JsValue::from_str(&e))?;
    if live.iter().any(|u| format!("{}:{}", u.tx_id, u.index).eq_ignore_ascii_case(&candidate.source_outpoint)) {
        return Err(JsValue::from_str("Terminal source remains unspent on the configured node"));
    }
    serde_json::to_string(&candidate).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn match_external_pending_native(root: &str, parent: &str, spend: &str, id: &str, utxos: &str) -> Result<String, String> {
    let candidate = vault_discovery::verify(root, parent, spend, id)?;
    let utxos: Vec<rpc::UtxoEntry> = serde_json::from_str(utxos).map_err(|e| e.to_string())?;
    let verified = vault_discovery::match_live(candidate, &utxos)?;
    serde_json::to_string(&verified).map_err(|e| e.to_string())
}

/// Public-only path resolution for a vault owner or recovery account.
#[wasm_bindgen]
pub fn derive_vault_signing_public_key(kpub: &str, chain: u32, index: u32) -> Result<String, JsValue> {
    if chain > 1 || index >= 0x8000_0000 { return Err(JsValue::from_str("Invalid vault derivation path")); }
    let key = bip32::ExtPubKey::from_kpub(kpub)
        .and_then(|account| account.derive_child(chain))
        .and_then(|chain| chain.derive_child(index)).map_err(|e| JsValue::from_str(&e))?;
    Ok(hex::encode(key.x_only_bytes()))
}

/// Bind one generated vault spend to an exact owner/recovery derivation path.
/// Relay uses KSPT v5; earlier firmware rejects that version.
#[wasm_bindgen]
pub fn pskt_prepare_vault_signing(wire: &str, chain: u32, index: u32, network: &str, kpub: &str) -> Result<String, JsValue> {
    vault_signing::prepare(wire, chain, index, network, kpub).map_err(|e| JsValue::from_str(&e))
}

/// Exact vault witness sizing, mass limits, and fee quote. Does not verify
/// signatures, execute scripts, or establish contextual maturity.
#[wasm_bindgen]
pub fn vault_transaction_policy(wire_hex: &str, rate: f64, require_relay_fee: bool) -> Result<String, JsValue> {
    let policy = if require_relay_fee {
        vault_policy::validate(wire_hex)
    } else {
        vault_policy::quote(wire_hex, rate)
    }.map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&policy).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub fn generate_testnet10_wallet() -> Result<String, JsValue> {
    let wallet = testnet_hot_wallet::generate().map_err(|error| JsValue::from_str(&error))?;
    serde_json::to_string(&wallet).map_err(|error| JsValue::from_str(&error.to_string()))
}

#[wasm_bindgen]
pub fn restore_testnet10_wallet(mnemonic: &str) -> Result<String, JsValue> {
    let wallet = testnet_hot_wallet::import(mnemonic).map_err(|error| JsValue::from_str(&error))?;
    serde_json::to_string(&wallet).map_err(|error| JsValue::from_str(&error.to_string()))
}

#[wasm_bindgen]
pub fn sign_testnet10_funding_pskb(wire_hex: &str, mnemonic: &str) -> Result<String, JsValue> {
    pskt::sign_testnet10_standard_pskb(wire_hex, mnemonic)
        .map_err(|error| JsValue::from_str(&error))
}

#[wasm_bindgen]
pub fn sign_testnet10_vault_v2_pskb(
    wire_hex: &str,
    mnemonic: &str,
    chain: u32,
    index: u32,
) -> Result<String, JsValue> {
    pskt::sign_testnet10_vault_v2_pskb(wire_hex, mnemonic, chain, index)
        .map_err(|error| JsValue::from_str(&error))
}

#[wasm_bindgen]
pub fn sign_testnet10_time_locked_claim_pskb(
    wire_hex: &str, mnemonic: &str, receive_index: u32,
) -> Result<String, JsValue> {
    pskt::sign_testnet10_time_locked_claim_pskb(wire_hex, mnemonic, receive_index)
        .map_err(|error| JsValue::from_str(&error))
}

#[cfg(feature = "protected-vault-verification")]
pub use kspt::{
    build_protected_vault_pending_script, build_protected_vault_pending_script_v3,
    build_protected_vault_pending_script_with_recovery, build_protected_vault_script,
    build_protected_vault_script_v3, build_protected_vault_script_with_destinations,
    build_protected_vault_script_with_recovery, build_time_locked_destination_script,
    build_time_locked_destination_script_v2,
};

#[cfg(feature = "protected-vault-verification")]
pub fn testnet_test_vector_private_key(
    mnemonic: &str,
    chain: u32,
    index: u32,
) -> Result<[u8; 32], String> {
    testnet_hot_wallet::private_key_for(mnemonic, chain, index)
}

#[cfg(feature = "protected-vault-verification")]
pub fn finalize_protected_vault_test_pskb(wire_hex: &str) -> Result<String, String> {
    pskt::finalize_to_kspt_hex(wire_hex)
}

#[cfg(feature = "protected-vault-verification")]
pub fn finalized_v2_sigscript_native(wire_hex: &str) -> Result<Vec<u8>, String> {
    pskt::finalized_v2_sigscript_native(wire_hex)
}

use wasm_bindgen::prelude::*;

#[wasm_bindgen(start)]
pub fn init() {
    console_error_panic_hook::set_once();
}

// ─── Network → prefix mapping ───

pub(crate) fn network_to_prefix(network: &str) -> &'static str {
    match network {
        "testnet-10" | "testnet-11" | "testnet-12" => "kaspatest",
        "simnet" => "kaspasim",
        "devnet" => "kaspadev",
        _ => "kaspa", // mainnet and anything else
    }
}

fn require_testnet10_vault_network(network: &str) -> Result<&'static str, &'static str> {
    if network == "testnet-10" {
        Ok("kaspatest")
    } else {
        Err("Protected Vault is limited to Testnet 10")
    }
}

fn require_testnet10_vault_address(address: &str) -> Result<(), &'static str> {
    if address.starts_with("kaspatest:") {
        Ok(())
    } else {
        Err("Protected Vault addresses must be on Testnet 10")
    }
}

#[allow(clippy::too_many_arguments)]
fn vault_network(network: &str) -> Result<&'static str, &'static str> {
    match network { "mainnet" => Ok("kaspa"), "testnet-10" => Ok("kaspatest"), _ => Err("Unsupported vault network") }
}
fn vault_address_network(address: &str) -> Result<&'static str, &'static str> {
    address::decode_address(address).map_err(|_| "Invalid vault address")?;
    if address.starts_with("kaspa:") { Ok("mainnet") }
    else if address.starts_with("kaspatest:") { Ok("testnet-10") }
    else { Err("Unsupported vault address network") }
}
fn versioned_fee(version: u8, time_lock: bool) -> Result<u64, String> {
    match (time_lock, version) {
        (true, 1 | 2) | (false, 2 | 3) => Ok(kspt::PROTECTED_VAULT_V1_MAX_FEE_SOMPI),
        (true, 3) | (false, 4) => Ok(1_000_000_000),
        _ => Err("Unsupported covenant version".into()),
    }
}

fn build_versioned_protected_script(
    version: u8, owner: &[u8; 32], approved: &[Vec<u8>], recovery: &[u8],
    delay: u64, max_fee: u64, emergency: bool,
) -> Result<Vec<u8>, String> {
    match version {
        2 => kspt::build_protected_vault_script_with_recovery(owner, approved, recovery, delay, max_fee, emergency),
        3 | 4 if emergency => kspt::build_protected_vault_script_v3(owner, approved, recovery, delay, max_fee),
        3 | 4 => Err("Protected Vault always includes immediate recovery".into()),
        _ => Err("Unsupported Protected Vault contract version".into()),
    }
}

fn build_versioned_pending_script(
    version: u8, owner: &[u8; 32], destination: &[u8], recovery: &[u8], delay: u64, max_fee: u64,
) -> Result<Vec<u8>, String> {
    match version {
        2 => kspt::build_protected_vault_pending_script_with_recovery(owner, destination, recovery, delay, max_fee),
        3 | 4 => kspt::build_protected_vault_pending_script_v3(owner, destination, recovery, delay, max_fee),
        _ => Err("Unsupported Protected Vault contract version".into()),
    }
}

fn build_versioned_time_script(
    version: u8, owner: &[u8; 32], destination: &[u8], locktime: u64, max_fee: u64, nonce: &[u8; 8],
) -> Result<Vec<u8>, String> {
    match version {
        1 => kspt::build_time_locked_destination_script(owner, destination, locktime, max_fee, nonce),
        2 | 3 => kspt::build_time_locked_destination_script_v2(owner, destination, locktime, max_fee, nonce),
        _ => Err("Unsupported time-lock contract version".into()),
    }
}

#[cfg(test)]
mod protected_vault_network_tests {
    use super::*;

    #[test]
    fn vault_network_rejects_mainnet_and_other_networks() {
        assert_eq!(require_testnet10_vault_network("testnet-10"), Ok("kaspatest"));
        assert!(require_testnet10_vault_network("mainnet").is_err());
        assert!(require_testnet10_vault_network("testnet-11").is_err());
        assert!(require_testnet10_vault_network("").is_err());
    }

    #[test]
    fn vault_addresses_reject_mainnet_prefix() {
        assert!(require_testnet10_vault_address("kaspatest:example").is_ok());
        assert!(require_testnet10_vault_address("kaspa:example").is_err());
        assert!(require_testnet10_vault_address("kaspasim:example").is_err());
    }
}

pub(crate) fn hex_to_pubkey32(hex_str: &str) -> Result<[u8; 32], JsValue> {
    let bytes = hex::decode(hex_str).map_err(|e| JsValue::from_str(&format!("Bad hex: {}", e)))?;
    if bytes.len() != 32 {
        return Err(JsValue::from_str("Pubkey must be 32 bytes"));
    }
    let mut pk = [0u8; 32];
    pk.copy_from_slice(&bytes);
    Ok(pk)
}

// ─── kpub import ───

/// Import a kpub string + network → derive 20 receive + 20 change addresses → return JSON
#[wasm_bindgen]
pub fn import_kpub(kpub_str: &str, network: &str) -> Result<String, JsValue> {
    let prefix = network_to_prefix(network);
    let result = bip32::import_kpub(kpub_str, prefix).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&result).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Import a V1-raw compact kpub (78 raw payload bytes — the header
/// byte 0x01 should already be stripped by the JS side). Same output
/// as `import_kpub` — the raw payload is re-encoded to a standard
/// base58check kpub internally so all downstream paths (storage, UI,
/// RPC) are unchanged.
#[wasm_bindgen]
pub fn import_kpub_raw(raw_payload: &[u8], network: &str) -> Result<String, JsValue> {
    let prefix = network_to_prefix(network);
    let result = bip32::import_kpub_raw(raw_payload, prefix).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&result).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Derive additional receive/change addresses beyond the current set.
#[wasm_bindgen]
pub fn extend_addresses(
    wallet_json: &str,
    extra_receive: u32,
    extra_change: u32,
    network: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    let prefix = network_to_prefix(network);
    let result = bip32::extend_addresses(&wallet, extra_receive, extra_change, prefix)
        .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&result).map_err(|e| JsValue::from_str(&e.to_string()))
}

// ─── Balance ───

/// Connect to node via Borsh wRPC, fetch UTXOs, return JSON balance.
#[wasm_bindgen]
pub async fn fetch_balance(wallet_json: &str, ws_url: &str) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    let balance = rpc::fetch_balance(ws_url, &wallet)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&balance).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Fetch all UTXOs as JSON array
#[wasm_bindgen]
pub async fn fetch_utxos(wallet_json: &str, ws_url: &str) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    let utxos = rpc::fetch_all_utxos(ws_url, &wallet)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&utxos).map_err(|e| JsValue::from_str(&e.to_string()))
}

// ─── Fee estimation ───

/// Query node for current fee rates → return JSON
#[wasm_bindgen]
pub async fn get_fee_estimate(ws_url: &str) -> Result<String, JsValue> {
    let estimate = rpc::get_fee_estimate(ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&estimate).map_err(|e| JsValue::from_str(&e.to_string()))
}

// ─── Send (create unsigned KSPT) ───

/// Build unsigned KSPT from wallet, destination, amount, fee → return hex
#[wasm_bindgen]
pub async fn create_send_kspt(
    wallet_json: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    kspt::create_send_kspt(&wallet, dest_address, amount_sompi, fee_sompi, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

/// Consolidate all UTXOs into one
#[wasm_bindgen]
pub async fn create_consolidate_kspt(
    wallet_json: &str,
    fee_sompi: u64,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    kspt::create_consolidate_kspt(&wallet, fee_sompi, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

/// Create unsigned KSPT with specific UTXO indices (comma-separated)
#[wasm_bindgen]
pub async fn create_send_kspt_selected(
    wallet_json: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    utxo_indices_csv: &str,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    let indices: Vec<usize> = utxo_indices_csv
        .split(',')
        .filter(|s| !s.is_empty())
        .map(|s| s.trim().parse::<usize>())
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| JsValue::from_str(&format!("Invalid index: {}", e)))?;
    kspt::create_send_kspt_selected(
        &wallet,
        dest_address,
        amount_sompi,
        fee_sompi,
        &indices,
        ws_url,
    )
    .await
    .map_err(|e| JsValue::from_str(&e))
}

/// Create compound KSPT with multiple recipients
/// recipients_json: [{"address":"kaspa:...","amount_sompi":"150000000"}, ...]
#[wasm_bindgen]
pub async fn create_compound_kspt(
    wallet_json: &str,
    recipients_json: &str,
    fee_sompi: u64,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Invalid wallet: {}", e)))?;
    kspt::create_compound_kspt(&wallet, recipients_json, fee_sompi, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

/// Create unsigned multisig spend KSPT
/// descriptor: "multi(2,pk1hex,...)" or "multi_hd(2,xpub130hex,...)"
/// addr_index: HD derivation index (0 for legacy multi(...) descriptors)
/// source_address: the P2SH multisig address holding the funds
/// change_address: where change goes (typically same P2SH address)
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub async fn create_multisig_kspt(
    descriptor: &str,
    source_address: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    change_address: &str,
    ws_url: &str,
    addr_index: u32,
) -> Result<String, JsValue> {
    kspt::create_multisig_kspt(
        descriptor,
        source_address,
        dest_address,
        amount_sompi,
        fee_sompi,
        change_address,
        ws_url,
        addr_index,
    )
    .await
    .map_err(|e| JsValue::from_str(&e))
}

/// Build an unsigned multisig PSKB — Path 2. Same semantics as
/// `create_multisig_kspt` but emits a Kaspa-standard PSKB wire blob
/// instead of legacy KSPT v1 binary.
///
/// The output goes directly to `openPsktReview` on the JS side,
/// landing the user on the Review PSKB screen with 0/M sigs where
/// they can pick Relay → (Any wallet | KasSigner compact).
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub async fn create_multisig_pskb(
    descriptor: &str,
    source_address: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    change_address: &str,
    ws_url: &str,
    addr_index: u32,
) -> Result<String, JsValue> {
    kspt::create_multisig_pskb(
        descriptor,
        source_address,
        dest_address,
        amount_sompi,
        fee_sompi,
        change_address,
        ws_url,
        addr_index,
    )
    .await
    .map_err(|e| JsValue::from_str(&e))
}

/// Same as `create_multisig_pskb` but with explicit UTXO indices
/// instead of greedy auto-selection.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub async fn create_multisig_pskb_selected(
    descriptor: &str,
    source_address: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    change_address: &str,
    ws_url: &str,
    addr_index: u32,
    utxo_csv: &str,
) -> Result<String, JsValue> {
    let indices: Vec<usize> = utxo_csv
        .split(',')
        .filter_map(|s| s.trim().parse().ok())
        .collect();
    kspt::create_multisig_pskb_selected(
        descriptor,
        source_address,
        dest_address,
        amount_sompi,
        fee_sompi,
        change_address,
        ws_url,
        addr_index,
        &indices,
    )
    .await
    .map_err(|e| JsValue::from_str(&e))
}

/// Fetch UTXOs for a single address (for multisig balance check) → JSON array
#[wasm_bindgen]
pub async fn fetch_utxos_for_address_js(address: &str, ws_url: &str) -> Result<String, JsValue> {
    let utxos = rpc::fetch_utxos_for_address(ws_url, address)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&utxos).map_err(|e| JsValue::from_str(&e.to_string()))
}

// ─── Single-sig PSKB (standard PSKT wire format for P2PK) ───

/// Create unsigned single-sig PSKB — same as `create_send_kspt` but
/// emits a standard PSKB wire blob. Routes through the PSKT review
/// screen on the JS side (same flow as multisig PSKB).
#[wasm_bindgen]
pub async fn create_send_pskb(
    wallet_json: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    kspt::create_send_pskb(&wallet, dest_address, amount_sompi, fee_sompi, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

/// Consolidate all UTXOs into one via PSKB format.
#[wasm_bindgen]
pub async fn create_consolidate_pskb(
    wallet_json: &str,
    fee_sompi: u64,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    kspt::create_consolidate_pskb(&wallet, fee_sompi, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

/// Create unsigned PSKB with specific UTXO indices.
#[wasm_bindgen]
pub async fn create_send_pskb_selected(
    wallet_json: &str,
    dest_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    utxo_csv: &str,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    let indices: Vec<usize> = utxo_csv
        .split(',')
        .filter_map(|s| s.trim().parse().ok())
        .collect();
    kspt::create_send_pskb_selected(
        &wallet,
        dest_address,
        amount_sompi,
        fee_sompi,
        &indices,
        ws_url,
    )
    .await
    .map_err(|e| JsValue::from_str(&e))
}

/// Create unsigned PSKB with explicit UTXO data (no re-fetch, no stale indices).
/// utxos_json: JSON array of {tx_id, index, amount, script_public_key, block_daa_score} objects.
fn parse_explicit_utxos(utxos_json: &str) -> Result<Vec<rpc::UtxoEntry>, JsValue> {
    let entries = serde_json::from_str::<Vec<serde_json::Value>>(utxos_json)
        .map_err(|e| JsValue::from_str(&format!("Bad UTXOs JSON: {}", e)))?;
    for entry in &entries {
        if let Some(id) = entry.get("covenant_id").filter(|v| !v.is_null()) {
            let id = id.as_str().ok_or_else(|| JsValue::from_str("Invalid input covenant ID"))?;
            hex_to_32(id, "input covenant ID")?;
        }
    }
    Ok(entries.iter()
        .map(|v| {
            let spk_bytes = if let Some(arr) = v["script_public_key"].as_array() {
                arr.iter()
                    .filter_map(|b| b.as_u64().map(|n| n as u8))
                    .collect()
            } else if let Some(hex_str) = v["script_public_key"].as_str() {
                hex::decode(hex_str).unwrap_or_default()
            } else {
                Vec::new()
            };
            rpc::UtxoEntry {
                tx_id: v["tx_id"].as_str().unwrap_or("").to_string(),
                index: v["index"].as_u64().unwrap_or(0) as u32,
                amount: v["amount"].as_u64().unwrap_or(0),
                script_public_key: spk_bytes,
                block_daa_score: v["block_daa_score"].as_u64().unwrap_or(0),
                covenant_id: v["covenant_id"].as_str().map(|s| s.to_ascii_lowercase()),
                derivation_chain: v["derivation_chain"].as_str().map(str::to_owned),
                derivation_index: v["derivation_index"].as_u64().map(|index| index as u32),
            }
        })
        .collect())
}

#[wasm_bindgen]
pub fn plan_send_change_outputs_with_utxos(
    wallet_json: &str,
    transaction_mode: &str,
    recipients_json: &str,
    exact_fee_sompi: u64,
    fee_rate_sompi_per_gram: f64,
    change_outputs_json: &str,
    utxos_json: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    let recipients: Vec<kspt::ExplicitRecipient> = serde_json::from_str(recipients_json)
        .map_err(|e| JsValue::from_str(&format!("Bad recipients: {}", e)))?;
    let change_outputs: Vec<kspt::ExplicitChangeOutput> = serde_json::from_str(change_outputs_json)
        .map_err(|e| JsValue::from_str(&format!("Bad change outputs: {}", e)))?;
    let utxos = parse_explicit_utxos(utxos_json)?;
    let plan = kspt::plan_explicit_change_fee(
        &wallet,
        transaction_mode,
        recipients,
        exact_fee_sompi,
        fee_rate_sompi_per_gram,
        change_outputs,
        &utxos,
    )
    .map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&plan)
        .map_err(|e| JsValue::from_str(&format!("Could not encode fee plan: {}", e)))
}

#[wasm_bindgen]
pub async fn create_send_pskb_with_utxos(
    wallet_json: &str,
    transaction_mode: &str,
    recipients_json: &str,
    exact_fee_sompi: u64,
    fee_rate_sompi_per_gram: f64,
    send_max: bool,
    change_outputs_json: &str,
    utxos_json: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    let recipients: Vec<kspt::ExplicitRecipient> = serde_json::from_str(recipients_json)
        .map_err(|e| JsValue::from_str(&format!("Bad recipients: {}", e)))?;
    let change_outputs: Vec<kspt::ExplicitChangeOutput> = serde_json::from_str(change_outputs_json)
        .map_err(|e| JsValue::from_str(&format!("Bad change outputs: {}", e)))?;
    let utxos = parse_explicit_utxos(utxos_json)?;
    kspt::create_send_pskb_with_utxos(
        &wallet,
        transaction_mode,
        recipients,
        exact_fee_sompi,
        fee_rate_sompi_per_gram,
        send_max,
        change_outputs,
        utxos,
    )
    .await
    .map_err(|e| JsValue::from_str(&e))
}

/// Build an unsigned Protected Vault genesis PSKB from an exact wallet-input set.
/// Output 0 is covenant-tagged and output 1, when present, is ordinary wallet change.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub async fn create_protected_vault_funding_pskb_with_utxos(
    wallet_json: &str,
    vault_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    utxos_json: &str,
) -> Result<String, JsValue> {
    create_vault_funding_pskb(wallet_json, vault_address, amount_sompi, fee_sompi, utxos_json, true).await
}

/// Fund only a descriptor independently reconstructed from this wallet's public
/// account key. A version label alone must never bypass legacy balance checks.
#[wasm_bindgen]
pub async fn create_versioned_vault_funding_pskb_with_utxos(
    wallet_json: &str,
    descriptor_json: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    utxos_json: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|_| JsValue::from_str("Invalid funding wallet"))?;
    let descriptor: serde_json::Value = serde_json::from_str(descriptor_json)
        .map_err(|_| JsValue::from_str("Invalid vault descriptor"))?;
    let text = |key: &str| descriptor[key].as_str()
        .ok_or_else(|| JsValue::from_str(&format!("Descriptor is missing {key}")));
    let number = |key: &str| descriptor[key].as_u64()
        .ok_or_else(|| JsValue::from_str(&format!("Descriptor is missing {key}")));
    let version = u8::try_from(number("script_version")?)
        .map_err(|_| JsValue::from_str("Invalid contract version"))?;
    let index = u32::try_from(number("owner_derivation_index")?)
        .map_err(|_| JsValue::from_str("Invalid owner derivation index"))?;
    let kind = text("contract_type")?;
    let (reconstructed, legacy) = match kind {
        "timeLock" => (derive_time_locked_destination_versioned(
            &wallet.kpub, index, text("destination_address")?, number("locktime_daa")?,
            text("network")?, text("nonce_hex")?, version,
        )?, version == 1),
        "protectedVault" => {
            let emergency = match text("recovery_path")? {
                "emergencyAnytime" => true,
                "cancelPendingWithdrawal" => false,
                _ => return Err(JsValue::from_str("Invalid recovery policy")),
            };
            let approved: Vec<String> = serde_json::from_value(descriptor["approved_addresses"].clone())
                .map_err(|_| JsValue::from_str("Invalid approved destinations"))?;
            (derive_protected_vault_versioned(
                &wallet.kpub, index, &serde_json::to_string(&approved).unwrap(),
                text("recovery_address")?, number("delay_daa")?, emergency,
                text("network")?, version,
            )?, version == 2)
        }
        _ => return Err(JsValue::from_str("Unsupported vault contract type")),
    };
    let expected: serde_json::Value = serde_json::from_str(&reconstructed)
        .map_err(|_| JsValue::from_str("Invalid reconstructed descriptor"))?;
    if descriptor != expected {
        return Err(JsValue::from_str("Vault descriptor does not match its wallet and rules"));
    }
    create_vault_funding_pskb(wallet_json, text("vault_address")?, amount_sompi,
        fee_sompi, utxos_json, legacy).await
}

async fn create_vault_funding_pskb(
    wallet_json: &str,
    vault_address: &str,
    amount_sompi: u64,
    fee_sompi: u64,
    utxos_json: &str,
    legacy: bool,
) -> Result<String, JsValue> {
    // This export funds the existing Testnet contract versions, including
    // time-lock V1. Do not create outputs those scripts can never spend.
    if legacy {
        kspt::validate_legacy_vault_balance(amount_sompi).map_err(|e| JsValue::from_str(&e))?;
    }
    if amount_sompi == 0 || fee_sompi == 0 {
        return Err(JsValue::from_str("Deposit and funding fee must be positive"));
    }
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    let funding_network = vault_address_network(vault_address).map_err(JsValue::from_str)?;
    for address in wallet
        .receive_addresses
        .iter()
        .chain(wallet.change_addresses.iter())
    {
        if vault_address_network(address).map_err(JsValue::from_str)? != funding_network { return Err(JsValue::from_str("Funding wallet network mismatch")); }
    }
    let selected: Vec<rpc::UtxoEntry> = serde_json::from_str::<Vec<serde_json::Value>>(utxos_json)
        .map_err(|e| JsValue::from_str(&format!("Bad UTXOs JSON: {}", e)))?
        .iter()
        .map(|v| {
            let script_public_key = if let Some(bytes) = v["script_public_key"].as_array() {
                bytes
                    .iter()
                    .filter_map(|b| b.as_u64().map(|n| n as u8))
                    .collect()
            } else {
                v["script_public_key"]
                    .as_str()
                    .and_then(|s| hex::decode(s).ok())
                    .unwrap_or_default()
            };
            rpc::UtxoEntry {
                tx_id: v["tx_id"].as_str().unwrap_or_default().to_string(),
                index: v["index"].as_u64().unwrap_or_default() as u32,
                amount: v["amount"].as_u64().unwrap_or_default(),
                script_public_key,
                block_daa_score: v["block_daa_score"].as_u64().unwrap_or_default(),
                covenant_id: v["covenant_id"].as_str().map(str::to_string),
                derivation_chain: v["derivation_chain"].as_str().map(str::to_string),
                derivation_index: v["derivation_index"].as_u64().map(|n| n as u32),
            }
        })
        .collect();

    if selected.is_empty() {
        return Err(JsValue::from_str(
            "Protected Vault funding requires at least one input",
        ));
    }
    if selected.len() > kspt::MAX_STANDARD_INPUTS {
        return Err(JsValue::from_str(
            "Protected Vault funding has too many inputs",
        ));
    }
    let total = selected
        .iter()
        .try_fold(0u64, |sum, u| sum.checked_add(u.amount))
        .ok_or_else(|| JsValue::from_str("Protected Vault funding input total overflow"))?;
    let required = amount_sompi
        .checked_add(fee_sompi)
        .ok_or_else(|| JsValue::from_str("Protected Vault funding amount overflow"))?;
    if total < required {
        return Err(JsValue::from_str(
            "Protected Vault funding inputs do not cover deposit and fee",
        ));
    }

    let vault_spk =
        address::address_to_script_pubkey(vault_address).map_err(|e| JsValue::from_str(&e))?;
    if vault_spk.len() != 35
        || vault_spk[0] != 0xaa
        || vault_spk[1] != 0x20
        || vault_spk[34] != 0x87
    {
        return Err(JsValue::from_str(
            "Protected Vault funding destination is not P2SH",
        ));
    }

    let first_txid: [u8; 32] = hex::decode(&selected[0].tx_id)
        .map_err(|e| JsValue::from_str(&format!("Bad funding outpoint: {}", e)))?
        .try_into()
        .map_err(|_| JsValue::from_str("Funding transaction id is not 32 bytes"))?;
    let covenant_id = kspt::compute_covenant_id(
        &first_txid,
        selected[0].index,
        &[(0u32, amount_sompi, 0u16, vault_spk.as_slice())],
    );

    let mut outputs = vec![kspt::PskbOutput {
        amount: amount_sompi,
        script: vault_spk,
        covenant: Some((0, covenant_id)),
    }];
    let change = total - required;
    if change > 0 {
        let change_address = wallet
            .change_addresses
            .get(wallet.next_change_index)
            .ok_or_else(|| JsValue::from_str("No unused wallet change address is available"))?;
        outputs.push(kspt::PskbOutput {
            amount: change,
            script: address::address_to_script_pubkey(change_address)
                .map_err(|e| JsValue::from_str(&e))?,
            covenant: None,
        });
    }

    let wire = kspt::serialize_pskb_with_covenants(
        &selected,
        &outputs,
        Some(&wallet),
    )
    .map_err(|e| JsValue::from_str(&e))?;
    let mut object = vault_policy::decode(&wire).map_err(|e| JsValue::from_str(&e))?;
    object["global"]["proprietaries"]["vaultFunding"] = serde_json::json!(true);
    object["global"]["proprietaries"]["fundingNetwork"] = serde_json::json!(if funding_network == "mainnet" { 0u8 } else { 1u8 });
    for (index, input) in selected.iter().enumerate() {
        if let Some(id) = &input.covenant_id {
            let _ = hex_to_32(id, "funding covenant id")?;
            object["inputs"][index]["utxoEntry"]["covenantId"] = serde_json::json!(id);
        }
    }
    let json = serde_json::to_vec(&vec![object]).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let mut bytes = b"PSKB".to_vec();
    bytes.extend_from_slice(hex::encode(json).as_bytes());
    Ok(hex::encode(bytes))
}

/// Build the one-input/one-output approved-destination spend for a funded
/// Protected Vault. The destination output remains authorized by the input's
/// covenant id, as required by OP_AUTH_OUTPUT_* in the redeem script.
#[wasm_bindgen]
pub fn create_protected_vault_approved_spend_pskb(
    utxo_json: &str,
    redeem_script_hex: &str,
    approved_address: &str,
    fee_sompi: u64,
) -> Result<String, JsValue> {
    require_testnet10_vault_address(approved_address).map_err(JsValue::from_str)?;
    let utxo: rpc::UtxoEntry = serde_json::from_str(utxo_json)
        .map_err(|e| JsValue::from_str(&format!("Bad vault UTXO: {}", e)))?;
    let covenant_id_hex = utxo
        .covenant_id
        .as_deref()
        .ok_or_else(|| JsValue::from_str("Vault UTXO is missing its covenant id"))?;
    let covenant_id = hex_to_32(covenant_id_hex, "covenant id")?;
    let normalized_covenant_id = hex::encode(covenant_id);
    if utxo.amount <= fee_sompi {
        return Err(JsValue::from_str("Vault balance does not cover the fee"));
    }
    let redeem = hex::decode(redeem_script_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad vault redeem script: {}", e)))?;
    if redeem.is_empty() || redeem.len() > 520 {
        return Err(JsValue::from_str("Vault redeem script has an invalid size"));
    }
    if kspt::protected_vault_p2sh_script(&redeem) != utxo.script_public_key {
        return Err(JsValue::from_str(
            "Vault redeem script does not match the funded output",
        ));
    }
    let approved_spk =
        address::address_to_script_pubkey(approved_address).map_err(|e| JsValue::from_str(&e))?;
    let output_amount = utxo.amount - fee_sompi;
    let owner_pubkey = redeem
        .get(1..33)
        .filter(|_| redeem.first() == Some(&0x20) && redeem.get(33) == Some(&0xad))
        .ok_or_else(|| {
            JsValue::from_str("Vault redeem script has an unsupported owner key layout")
        })?;
    let owner_key_hex = format!("02{}", hex::encode(owner_pubkey));

    let pskt = serde_json::json!({
        "global": {
            "version": 0u8, "txVersion": 1u16, "fallbackLockTime": serde_json::Value::Null,
            "inputsModifiable": false, "outputsModifiable": false,
            "inputCount": 1u16, "outputCount": 1u16, "xpubs": {}, "id": serde_json::Value::Null,
            "proprietaries": { "protectedVaultPath": "approved" }
        },
        "inputs": [{
            "utxoEntry": {
                "amount": utxo.amount,
                "scriptPublicKey": format!("0000{}", hex::encode(&utxo.script_public_key)),
                "blockDaaScore": utxo.block_daa_score, "isCoinbase": false
            },
            "previousOutpoint": { "transactionId": utxo.tx_id, "index": utxo.index },
            "sequence": 0u64, "minTime": serde_json::Value::Null, "partialSigs": {},
            "sighashType": 1u8, "redeemScript": hex::encode(&redeem), "sigOpCount": 1u8,
            "bip32Derivations": { owner_key_hex: { "masterFingerprint": "00000000", "path": [] } },
            "finalScriptSig": serde_json::Value::Null,
            "proprietaries": { "protectedVaultApproved": true }
        }],
        "outputs": [{
            "amount": output_amount,
            "scriptPublicKey": format!("0000{}", hex::encode(&approved_spk)),
            "covenantBinding": { "authorizingInput": 0u16, "covenantId": normalized_covenant_id },
            "redeemScript": serde_json::Value::Null, "bip32Derivations": {}, "proprietaries": {}
        }]
    });
    let json = serde_json::to_vec(&serde_json::Value::Array(vec![pskt]))
        .map_err(|e| JsValue::from_str(&format!("Serialize vault spend: {}", e)))?;
    let mut wire = b"PSKB".to_vec();
    wire.extend_from_slice(hex::encode(json).as_bytes());
    Ok(hex::encode(wire))
}

/// Construct one Testnet-10 V2 vault transition. Rebuild the committed script
/// from the complete rule set before accepting the UTXO; the caller cannot
/// substitute a redeem script or an output that bypasses those rules.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn create_protected_vault_v2_spend_pskb(
    utxo_json: &str,
    owner_pubkey_hex: &str,
    approved_addresses_json: &str,
    recovery_address: &str,
    destination_address: &str,
    delay_daa: u64,
    emergency_anytime: bool,
    path: &str,
    fee_sompi: u64,
) -> Result<String, JsValue> {
    create_protected_vault_versioned_spend_pskb(utxo_json, owner_pubkey_hex, approved_addresses_json, recovery_address, destination_address, delay_daa, emergency_anytime, path, fee_sompi, 2)
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn create_protected_vault_versioned_spend_pskb(
    utxo_json: &str,
    owner_pubkey_hex: &str,
    approved_addresses_json: &str,
    recovery_address: &str,
    destination_address: &str,
    delay_daa: u64,
    emergency_anytime: bool,
    path: &str,
    fee_sompi: u64,
    script_version: u8,
) -> Result<String, JsValue> {
    let max_fee = versioned_fee(script_version, false).map_err(|e| JsValue::from_str(&e))?;
    let utxo: rpc::UtxoEntry = serde_json::from_str(utxo_json)
        .map_err(|e| JsValue::from_str(&format!("Bad vault UTXO: {e}")))?;
    let covenant_id = hex_to_32(
        utxo.covenant_id
            .as_deref()
            .ok_or_else(|| JsValue::from_str("Vault UTXO is untagged"))?,
        "covenant id",
    )?;
    if fee_sompi == 0
        || fee_sompi > max_fee
        || utxo.amount <= fee_sompi
    {
        return Err(JsValue::from_str(
            "Vault fee is outside the covenant limit or exhausts the UTXO",
        ));
    }
    let owner: [u8; 32] = hex::decode(owner_pubkey_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad owner key: {e}")))?
        .try_into()
        .map_err(|_| JsValue::from_str("Owner key must be 32 bytes"))?;
    let spend_network = vault_address_network(destination_address).map_err(JsValue::from_str)?;
    let decode_p2pk = |address: &str| -> Result<Vec<u8>, JsValue> {
        if vault_address_network(address).map_err(JsValue::from_str)? != spend_network {
            return Err(JsValue::from_str(
                "Vault destinations must match the selected network",
            ));
        }
        let script =
            address::address_to_script_pubkey(address).map_err(|e| JsValue::from_str(&e))?;
        if script.len() != 34 || script[0] != 0x20 || script[33] != 0xac {
            return Err(JsValue::from_str(
                "Vault destination must be a P2PK address",
            ));
        }
        let mut versioned = vec![0, 0];
        versioned.extend_from_slice(&script);
        Ok(versioned)
    };
    let approved: Vec<String> = serde_json::from_str(approved_addresses_json)
        .map_err(|e| JsValue::from_str(&format!("Bad approved addresses: {e}")))?;
    let approved_spks = approved
        .iter()
        .map(|a| decode_p2pk(a))
        .collect::<Result<Vec<_>, _>>()?;
    let recovery_spk = decode_p2pk(recovery_address)?;
    let destination_spk = decode_p2pk(destination_address)?;
    let redeem = build_versioned_protected_script(
        script_version,
        &owner,
        &approved_spks,
        &recovery_spk,
        delay_daa,
        max_fee,
        emergency_anytime,
    )
    .map_err(|e| JsValue::from_str(&e))?;
    if kspt::protected_vault_p2sh_script(&redeem) != utxo.script_public_key {
        return Err(JsValue::from_str(
            "Vault rules do not match the funded UTXO",
        ));
    }
    let output_spk = match path {
        "approved" if approved_spks.contains(&destination_spk) => destination_spk,
        "beginDelay" => {
            if script_version == 2 {
                kspt::validate_legacy_pending_balance(utxo.amount, fee_sompi)
                    .map_err(|e| JsValue::from_str(&e))?;
            }
            let pending = build_versioned_pending_script(
                script_version,
                &owner,
                &destination_spk,
                &recovery_spk,
                delay_daa,
                max_fee,
            )
            .map_err(|e| JsValue::from_str(&e))?;
            kspt::protected_vault_p2sh_spk(&pending)
        }
        "emergency" if emergency_anytime && destination_spk == recovery_spk => recovery_spk.clone(),
        _ => {
            return Err(JsValue::from_str(
                "Requested vault spend violates the committed rules",
            ))
        }
    };
    make_protected_vault_v2_pskb(
        &utxo,
        &redeem,
        &output_spk,
        &covenant_id,
        if path == "emergency" {
            &recovery_spk[3..35]
        } else {
            &owner
        },
        path,
        fee_sompi,
        0,
        if path == "beginDelay" {
            Some(destination_address)
        } else {
            None
        },
    )
}

/// Spend a destination-committed pending output after CSV, or cancel it with
/// the independent recovery key immediately.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn create_protected_vault_v2_pending_spend_pskb(
    utxo_json: &str,
    owner_pubkey_hex: &str,
    recovery_address: &str,
    committed_destination_address: &str,
    delay_daa: u64,
    path: &str,
    fee_sompi: u64,
) -> Result<String, JsValue> {
    create_protected_vault_versioned_pending_spend_pskb(utxo_json, owner_pubkey_hex, recovery_address, committed_destination_address, delay_daa, path, fee_sompi, 2)
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn create_protected_vault_versioned_pending_spend_pskb(
    utxo_json: &str,
    owner_pubkey_hex: &str,
    recovery_address: &str,
    committed_destination_address: &str,
    delay_daa: u64,
    path: &str,
    fee_sompi: u64,
    script_version: u8,
) -> Result<String, JsValue> {
    let max_fee = versioned_fee(script_version, false).map_err(|e| JsValue::from_str(&e))?;
    let utxo: rpc::UtxoEntry = serde_json::from_str(utxo_json)
        .map_err(|e| JsValue::from_str(&format!("Bad pending UTXO: {e}")))?;
    let covenant_id = hex_to_32(
        utxo.covenant_id
            .as_deref()
            .ok_or_else(|| JsValue::from_str("Pending UTXO is untagged"))?,
        "covenant id",
    )?;
    if fee_sompi == 0
        || fee_sompi > max_fee
        || utxo.amount <= fee_sompi
    {
        return Err(JsValue::from_str(
            "Pending fee is outside the covenant limit or exhausts the UTXO",
        ));
    }
    let owner: [u8; 32] = hex::decode(owner_pubkey_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad owner key: {e}")))?
        .try_into()
        .map_err(|_| JsValue::from_str("Owner key must be 32 bytes"))?;
    let spend_network = vault_address_network(committed_destination_address).map_err(JsValue::from_str)?;
    let decode = |address: &str| -> Result<Vec<u8>, JsValue> {
        if vault_address_network(address).map_err(JsValue::from_str)? != spend_network {
            return Err(JsValue::from_str(
                "Pending destinations must match the selected network",
            ));
        }
        let script =
            address::address_to_script_pubkey(address).map_err(|e| JsValue::from_str(&e))?;
        if script.len() != 34 || script[0] != 0x20 || script[33] != 0xac {
            return Err(JsValue::from_str("Pending destination must be P2PK"));
        }
        let mut spk = vec![0, 0];
        spk.extend_from_slice(&script);
        Ok(spk)
    };
    let recovery = decode(recovery_address)?;
    let destination = decode(committed_destination_address)?;
    let redeem = build_versioned_pending_script(
        script_version,
        &owner,
        &destination,
        &recovery,
        delay_daa,
        max_fee,
    )
    .map_err(|e| JsValue::from_str(&e))?;
    if kspt::protected_vault_p2sh_script(&redeem) != utxo.script_public_key {
        return Err(JsValue::from_str(
            "Pending rules do not match the funded UTXO",
        ));
    }
    let (output, signer, sequence) = match path {
        "mature" => (destination, &owner[..], delay_daa),
        "cancel" => (recovery.clone(), &recovery[3..35], 0),
        _ => return Err(JsValue::from_str("Unsupported pending spend path")),
    };
    make_protected_vault_v2_pskb(
        &utxo,
        &redeem,
        &output,
        &covenant_id,
        signer,
        path,
        fee_sompi,
        sequence,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn make_protected_vault_v2_pskb(
    utxo: &rpc::UtxoEntry,
    redeem: &[u8],
    output_spk: &[u8],
    covenant_id: &[u8; 32],
    signer_pubkey: &[u8],
    path: &str,
    fee_sompi: u64,
    sequence: u64,
    delayed_destination: Option<&str>,
) -> Result<String, JsValue> {
    let key = format!("02{}", hex::encode(signer_pubkey));
    let output_amount = utxo.amount - fee_sompi;
    let pskt = serde_json::json!({
        "global": { "version": 0, "txVersion": 1, "fallbackLockTime": null,
            "inputsModifiable": false, "outputsModifiable": false,
            "inputCount": 1, "outputCount": 1, "xpubs": {}, "id": null,
            "proprietaries": { "protectedVaultV2Path": path } },
        "inputs": [{
            "utxoEntry": { "amount": utxo.amount,
                "scriptPublicKey": format!("0000{}", hex::encode(&utxo.script_public_key)),
                "blockDaaScore": utxo.block_daa_score, "isCoinbase": false,
                "covenantId": hex::encode(covenant_id) },
            "previousOutpoint": { "transactionId": utxo.tx_id, "index": utxo.index },
            "sequence": sequence, "minTime": null, "partialSigs": {}, "sighashType": 1,
            "redeemScript": hex::encode(redeem), "sigOpCount": 1,
            "bip32Derivations": { key: { "masterFingerprint": "00000000", "path": [] } },
            "finalScriptSig": null,
            "proprietaries": { "protectedVaultV2Path": path,
                "protectedVaultV2Signer": hex::encode(signer_pubkey),
                "protectedVaultV2Destination": delayed_destination }
        }],
        "outputs": [{ "amount": output_amount,
            "scriptPublicKey": hex::encode(output_spk),
            "covenantBinding": { "authorizingInput": 0, "covenantId": hex::encode(covenant_id) },
            "redeemScript": null, "bip32Derivations": {}, "proprietaries": {} }]
    });
    let json = serde_json::to_vec(&serde_json::Value::Array(vec![pskt]))
        .map_err(|e| JsValue::from_str(&format!("Serialize vault transition: {e}")))?;
    let mut wire = b"PSKB".to_vec();
    wire.extend_from_slice(hex::encode(json).as_bytes());
    Ok(hex::encode(wire))
}

/// Create compound unsigned PSKB: multiple recipients.
#[wasm_bindgen]
pub async fn create_compound_pskb(
    wallet_json: &str,
    recipients_json: &str,
    fee_sompi: u64,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet: {}", e)))?;
    kspt::create_compound_pskb(&wallet, recipients_json, fee_sompi, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

// ─── Broadcast ───

/// Broadcast a signed KSPT hex to the network → return TX ID
#[wasm_bindgen]
pub async fn broadcast_signed(signed_hex: &str, ws_url: &str) -> Result<String, JsValue> {
    rpc::broadcast_signed(ws_url, signed_hex)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

// ─── QR frames ───

/// Generate QR frames (SVG strings) for a KSPT hex → return JSON array
#[wasm_bindgen]
pub fn generate_qr_frames(kspt_hex: &str) -> Result<String, JsValue> {
    let frames = qr::generate_frames(kspt_hex).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&frames).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Generate a single QR code SVG from a plain UTF-8 string.
/// No framing, no hex encoding. Used for swap invites and data exchange.
#[wasm_bindgen]
pub fn generate_qr_svg_text(text: &str) -> Result<String, JsValue> {
    qr::generate_svg_from_text(text).map_err(|e| JsValue::from_str(&e))
}

/// Search mempool for a TX that spent a specific UTXO and extract
/// the preimage from its sig_script. Used by the atomic swap watcher.
///
/// Returns hex-encoded preimage if found, empty string if not found.
#[wasm_bindgen]
pub async fn find_preimage_for_utxo(
    outpoint_txid_hex: &str,
    covenant_address: &str,
    ws_url: &str,
) -> Result<String, JsValue> {
    rpc::find_preimage_for_outpoint(ws_url, outpoint_txid_hex, covenant_address)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

/// Feed a scanned QR frame (hex). Returns complete KSPT hex when done, or empty string.
#[wasm_bindgen]
pub fn decode_qr_frame(frame_hex: &str) -> Result<String, JsValue> {
    qr::decode_frame(frame_hex)
        .map(|opt| opt.unwrap_or_default())
        .map_err(|e| JsValue::from_str(&e))
}

/// Reset multi-frame decoder state
#[wasm_bindgen]
pub fn reset_qr_decoder() {
    qr::reset_decoder();
}

/// Get decoder scan progress as JSON
#[wasm_bindgen]
pub fn decoder_progress() -> String {
    qr::decoder_progress()
}

/// Version string
#[wasm_bindgen]
pub fn version() -> String {
    "KasSee Web".into()
}

// ─── PSKT / PSKB support (Kaspa-standard wire format) ───

/// Inspect a hex payload (output of the multi-frame QR decoder) and
/// return the detected format as a short string: "pskb", "pskt", or
/// "unknown". JS uses this to route a decoded payload to either the
/// PSKT review screen (this module) or the legacy KSPT flow.
#[wasm_bindgen]
pub fn pskt_detect(wire_hex: &str) -> String {
    match pskt::detect_format_hex(wire_hex) {
        pskt::PsktFormat::Pskb => "pskb".into(),
        pskt::PsktFormat::PsktSingle => "pskt".into(),
        pskt::PsktFormat::Unknown => "unknown".into(),
    }
}

/// Parse a PSKT/PSKB payload into a review summary (JSON string).
///
/// `network` is one of "mainnet", "testnet-10/11/12", "simnet",
/// "devnet" — used to format decoded output addresses for display.
#[wasm_bindgen]
pub fn pskt_summary(wire_hex: &str, network: &str) -> Result<String, JsValue> {
    let prefix = network_to_prefix(network);
    let summary = pskt::parse_summary(wire_hex, prefix).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&summary).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Verify every standard P2PK input signature in a signed PSKB against the
/// exact Kaspa SIGHASH_ALL digest committed by that transaction.
#[wasm_bindgen]
pub fn pskt_verify_standard_signatures(wire_hex: &str) -> Result<bool, JsValue> {
    pskt::verify_standard_p2pk_signatures(wire_hex)
        .map(|_| true)
        .map_err(|e| JsValue::from_str(&e))
}

#[wasm_bindgen]
pub fn pskt_verify_protected_vault_approved_signature(wire_hex: &str) -> Result<bool, JsValue> {
    pskt::verify_protected_vault_approved_signature(wire_hex)
        .map(|_| true)
        .map_err(|e| JsValue::from_str(&e))
}

#[doc(hidden)]
pub fn verify_standard_p2pk_signatures_native(wire_hex: &str) -> Result<(), String> {
    pskt::verify_standard_p2pk_signatures(wire_hex)
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn verify_external_pending_native(root: &str, parent: &str, spend: &str, id: &str) -> Result<String, String> {
    let candidate = vault_discovery::verify(root, parent, spend, id)?;
    serde_json::to_string(&candidate).map_err(|e| e.to_string())
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn verify_pending_terminal_native(root: &str, destination: &str, parent: &str, spend: &str, id: &str, source: &str) -> Result<String, String> {
    serde_json::to_string(&vault_discovery::pending_terminal(root, destination, parent, spend, id, source)?).map_err(|e| e.to_string())
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn verify_root_terminal_native(root: &str, parent: &str, spend: &str, id: &str, source: &str) -> Result<String, String> {
    serde_json::to_string(&vault_discovery::root_terminal(root, parent, spend, id, source)?).map_err(|e| e.to_string())
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn verify_time_locked_terminal_native(root: &str, parent: &str, spend: &str, id: &str,
    funding: &str, index: Option<u32>, amount: u64, covenant: &str) -> Result<String, String> {
    serde_json::to_string(&vault_discovery::time_locked_terminal(root,parent,spend,id,funding,index,amount,covenant)?).map_err(|e| e.to_string())
}

/// Native conformance hook for the external-withdrawal discovery foundation.
/// Not exposed to the app until transaction/node verification is integrated.
#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn inspect_pending_candidate_native(root: &[u8], unlocking: &[u8], output: &[u8]) -> Result<Vec<u8>, String> {
    vault_signing::pending_candidate(root, unlocking, output).map(|d| d.to_vec()).map_err(str::to_owned)
}

/// Finalize a fully-signed PSKT/PSKB into a signed KSPT v2 hex blob
/// that the existing `broadcast_signed` RPC path can consume directly.
///
/// Fails if any multisig input lacks the required M signatures.
#[wasm_bindgen]
pub fn pskt_finalize_to_kspt(wire_hex: &str) -> Result<String, JsValue> {
    pskt::finalize_to_kspt_hex(wire_hex).map_err(|e| JsValue::from_str(&e))
}

/// Re-emit a PSKB/PSKT as a KSPT v2 "partial" hex blob for relay to
/// KasSigner over QR. Does NOT require M sigs — accepts 0..=N partial
/// sigs per input. Flags byte = 0x00 (partial).
///
/// The mainnet-verified `pskt_finalize_to_kspt` path is not touched:
/// this is a sibling function that shares no mutable state with it.
#[wasm_bindgen]
pub fn pskt_relay_to_kspt_v2(wire_hex: &str) -> Result<String, JsValue> {
    pskt::relay_pskb_as_kspt_v2_hex(wire_hex).map_err(|e| JsValue::from_str(&e))
}

/// Inverse of `pskt_relay_to_kspt_v2`: merge the partial sigs from a
/// device-returned KSPT v2 blob into the canonical PSKB and return
/// the updated PSKB wire hex. Idempotent — existing sigs are not
/// clobbered.
///
/// Accepts `flags = 0x00` (partial) and `flags = 0x01` (fully signed)
/// equally. Caller must still check whether the merged PSKB has ≥M
/// sigs before finalizing/broadcasting.
#[wasm_bindgen]
pub fn pskt_merge_signed_kspt_v2(
    signed_kspt_hex: &str,
    pskb_wire_hex: &str,
) -> Result<String, JsValue> {
    pskt::merge_signed_kspt_v2_into_pskb(signed_kspt_hex, pskb_wire_hex)
        .map_err(|e| JsValue::from_str(&e))
}

/// Strict signed-return boundary for the iOS signing flow. Requires the
/// returned KSPT to match the exact relay emitted for approval and verifies
/// every returned Schnorr signature before merging into the original PSKB.
#[wasm_bindgen]
pub fn pskt_verify_and_merge_signed_kspt(
    signed_kspt_hex: &str,
    original_relay_kspt_hex: &str,
    original_pskb_hex: &str,
) -> Result<String, JsValue> {
    pskt::verify_and_merge_signed_kspt_into_pskb(
        signed_kspt_hex,
        original_relay_kspt_hex,
        original_pskb_hex,
    )
    .map_err(|e| JsValue::from_str(&e))
}

/// PSKT-native finalize + broadcast. Walks the PSKB JSON once,
/// assembles a consensus Transaction directly (sig_scripts per input,
/// with partial sigs + redeem script for P2SH multisig), and submits
/// via Borsh wRPC. No KSPT intermediate format, no shim — PSKB JSON
/// in, Kaspa consensus transaction out, TX ID returned on acceptance.
#[wasm_bindgen]
pub async fn pskt_finalize_and_broadcast(wire_hex: &str, ws_url: &str) -> Result<String, JsValue> {
    pskt::finalize_and_broadcast(wire_hex, ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))
}

// ─── Address utilities ───

/// Encode a 32-byte x-only pubkey (hex) as a Kaspa P2PK address
/// Optional network parameter (defaults to mainnet)
#[wasm_bindgen]
pub fn encode_p2pk_address(pubkey_hex: &str, network: Option<String>) -> Result<String, JsValue> {
    let bytes =
        hex::decode(pubkey_hex).map_err(|e| JsValue::from_str(&format!("Invalid hex: {}", e)))?;
    if bytes.len() != 32 {
        return Err(JsValue::from_str("Pubkey must be 32 bytes"));
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(&bytes);
    let prefix = network_to_prefix(network.as_deref().unwrap_or("mainnet"));
    Ok(address::encode_p2pk_address(&arr, prefix))
}

/// Encode a 32-byte script hash (hex) as a Kaspa P2SH address
#[wasm_bindgen]
pub fn encode_p2sh_address(
    script_hash_hex: &str,
    network: Option<String>,
) -> Result<String, JsValue> {
    let bytes = hex::decode(script_hash_hex)
        .map_err(|e| JsValue::from_str(&format!("Invalid hex: {}", e)))?;
    if bytes.len() != 32 {
        return Err(JsValue::from_str("Script hash must be 32 bytes"));
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(&bytes);
    let prefix = network_to_prefix(network.as_deref().unwrap_or("mainnet"));
    Ok(address::encode_p2sh_address(&arr, prefix))
}

/// Retain the legacy V1 export for API compatibility. It has no network argument
/// and previously derived Mainnet vaults, so it is disabled until Mainnet vault
/// support is implemented.
#[wasm_bindgen]
pub fn derive_protected_vault_v1(
    kpub_str: &str,
    receive_index: u32,
    approved_address: &str,
    delay_daa: u64,
) -> Result<String, JsValue> {
    // This legacy export has no network argument and previously produced a
    // Mainnet address. Retain the export for compatibility, but reject it.
    let _ = (kpub_str, receive_index, approved_address, delay_daa);
    Err(JsValue::from_str(
        "Legacy Protected Vault V1 derivation is unavailable",
    ))
}

/// Derive a Testnet-10 vault whose immediate path accepts any one of the
/// committed P2PK destinations. The list is fixed in the redeem script.
#[wasm_bindgen]
pub fn derive_protected_vault_with_destinations(
    kpub_str: &str,
    receive_index: u32,
    approved_addresses_json: &str,
    delay_daa: u64,
    network: &str,
) -> Result<String, JsValue> {
    let prefix = require_testnet10_vault_network(network).map_err(JsValue::from_str)?;
    let approved_addresses: Vec<String> = serde_json::from_str(approved_addresses_json)
        .map_err(|e| JsValue::from_str(&format!("Bad approved address list: {e}")))?;
    let mut approved_spks = Vec::with_capacity(approved_addresses.len());
    for approved_address in &approved_addresses {
        if !approved_address.starts_with(&format!("{prefix}:")) {
            return Err(JsValue::from_str(
                "Approved destinations must match the vault network",
            ));
        }
        let (version, payload) =
            address::decode_address(approved_address).map_err(|e| JsValue::from_str(&e))?;
        if version != 0 {
            return Err(JsValue::from_str(
                "Protected Vault supports only P2PK approved destinations",
            ));
        }
        let mut spk = vec![0x00, 0x00, 0x20];
        spk.extend_from_slice(&payload);
        spk.push(0xac);
        approved_spks.push(spk);
    }

    let account = bip32::ExtPubKey::from_kpub(kpub_str).map_err(|e| JsValue::from_str(&e))?;
    let owner = account
        .derive_child(0)
        .and_then(|chain| chain.derive_child(receive_index))
        .map_err(|e| JsValue::from_str(&e))?;
    let owner_pubkey = owner.x_only_bytes();
    let redeem_script = kspt::build_protected_vault_script_with_destinations(
        &owner_pubkey,
        &approved_spks,
        delay_daa,
        kspt::PROTECTED_VAULT_V1_MAX_FEE_SOMPI,
    )
    .map_err(|e| JsValue::from_str(&e))?;
    let vault_spk = kspt::protected_vault_p2sh_spk(&redeem_script);
    let mut script_hash = [0u8; 32];
    script_hash.copy_from_slice(&vault_spk[4..36]);
    let vault_address = address::encode_p2sh_address(&script_hash, prefix);

    serde_json::to_string(&serde_json::json!({
        "owner_derivation_index": receive_index,
        "owner_derivation_path": format!("/0/{}", receive_index),
        "owner_public_key": hex::encode(owner_pubkey),
        "redeem_script_hex": hex::encode(&redeem_script),
        "script_hash_hex": hex::encode(script_hash),
        "vault_address": vault_address,
        "delay_daa": delay_daa,
    }))
    .map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Derive a Testnet-10 P2SH whose only claim path is a signed, time-locked
/// payment to the committed P2PK destination. No unrestricted owner path exists.
#[wasm_bindgen]
pub fn derive_time_locked_destination(
    kpub_str: &str,
    receive_index: u32,
    destination_address: &str,
    locktime_daa: u64,
    network: &str,
    nonce_hex: &str,
) -> Result<String, JsValue> {
    derive_time_locked_destination_versioned(kpub_str, receive_index, destination_address, locktime_daa, network, nonce_hex, 1)
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn derive_time_locked_destination_versioned(
    kpub_str: &str,
    receive_index: u32,
    destination_address: &str,
    locktime_daa: u64,
    network: &str,
    nonce_hex: &str,
    script_version: u8,
) -> Result<String, JsValue> {
    let max_fee = versioned_fee(script_version, true).map_err(|e| JsValue::from_str(&e))?;
    let prefix = vault_network(network).map_err(JsValue::from_str)?;
    if !destination_address.starts_with(&format!("{prefix}:")) {
        return Err(JsValue::from_str("Destination must match the vault network"));
    }
    let (version, payload) = address::decode_address(destination_address)
        .map_err(|e| JsValue::from_str(&e))?;
    if version != 0 || payload.len() != 32 {
        return Err(JsValue::from_str("Time lock requires a P2PK destination"));
    }
    let mut destination_spk = vec![0x00, 0x00, 0x20];
    destination_spk.extend_from_slice(&payload);
    destination_spk.push(0xac);

    let account = bip32::ExtPubKey::from_kpub(kpub_str).map_err(|e| JsValue::from_str(&e))?;
    let owner = account.derive_child(0)
        .and_then(|chain| chain.derive_child(receive_index))
        .map_err(|e| JsValue::from_str(&e))?;
    let owner_pubkey = owner.x_only_bytes();
    let mut nonce = [0u8; 8];
    if nonce_hex.trim().is_empty() {
        getrandom::getrandom(&mut nonce)
            .map_err(|_| JsValue::from_str("Secure vault nonce is unavailable"))?;
    } else {
        hex::decode_to_slice(nonce_hex.trim(), &mut nonce)
            .map_err(|_| JsValue::from_str("Time-locked vault nonce must be 8 bytes of hex"))?;
    }
    let redeem_script = build_versioned_time_script(
        script_version,
        &owner_pubkey, &destination_spk, locktime_daa,
        max_fee, &nonce,
    ).map_err(|e| JsValue::from_str(&e))?;
    // Funding must never accept a policy that the supported spending stack rejects.
    vault_signing::decode_script(&redeem_script, 1)
        .map_err(|error| JsValue::from_str(&format!("Unsupported vault policy: {error}")))?;
    let vault_spk = kspt::protected_vault_p2sh_spk(&redeem_script);
    let mut script_hash = [0u8; 32];
    script_hash.copy_from_slice(&vault_spk[4..36]);
    let vault_address = address::encode_p2sh_address(&script_hash, prefix);
    serde_json::to_string(&serde_json::json!({
        "owner_derivation_index": receive_index,
        "owner_public_key": hex::encode(owner_pubkey),
        "destination_address": destination_address,
        "locktime_daa": locktime_daa,
        "maximum_claim_fee_sompi": max_fee,
        "contract_type": "timeLock",
        "network": network,
        "script_version": script_version,
        "nonce_hex": hex::encode(nonce),
        "redeem_script_hex": hex::encode(redeem_script),
        "vault_address": vault_address,
    })).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Build the terminal Testnet-10 claim for a funded Time Locked Vault.
/// The destination, owner key, lock score and nonce are recompiled before the
/// UTXO is accepted, so saved app metadata cannot redirect the spend.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn create_time_locked_claim_pskb(
    utxo_json: &str,
    owner_pubkey_hex: &str,
    destination_address: &str,
    locktime_daa: u64,
    nonce_hex: &str,
    fee_sompi: u64,
) -> Result<String, JsValue> {
    create_time_locked_claim_pskb_versioned(utxo_json, owner_pubkey_hex, destination_address, locktime_daa, nonce_hex, fee_sompi, 1)
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn create_time_locked_claim_pskb_versioned(
    utxo_json: &str,
    owner_pubkey_hex: &str,
    destination_address: &str,
    locktime_daa: u64,
    nonce_hex: &str,
    fee_sompi: u64,
    script_version: u8,
) -> Result<String, JsValue> {
    let max_fee = versioned_fee(script_version, true).map_err(|e| JsValue::from_str(&e))?;
    vault_address_network(destination_address).map_err(JsValue::from_str)?;
    let utxo: rpc::UtxoEntry = serde_json::from_str(utxo_json)
        .map_err(|e| JsValue::from_str(&format!("Bad vault UTXO: {e}")))?;
    let owner = hex_to_32(owner_pubkey_hex, "owner public key")?;
    let mut nonce = [0u8; 8];
    hex::decode_to_slice(nonce_hex, &mut nonce)
        .map_err(|_| JsValue::from_str("Time-locked vault nonce must be 8 bytes of hex"))?;
    let destination_spk = address::address_to_script_pubkey(destination_address)
        .map_err(|e| JsValue::from_str(&e))?;
    let redeem = build_versioned_time_script(
        script_version,
        &owner, &{
            let mut versioned = vec![0u8, 0u8];
            versioned.extend_from_slice(&destination_spk);
            versioned
        }, locktime_daa, max_fee, &nonce,
    ).map_err(|e| JsValue::from_str(&e))?;
    if kspt::protected_vault_p2sh_script(&redeem) != utxo.script_public_key {
        return Err(JsValue::from_str("Vault rules do not match the funded UTXO"));
    }
    let covenant_id = utxo.covenant_id.as_deref()
        .ok_or_else(|| JsValue::from_str("The funded vault UTXO has no covenant ID"))?;
    let _ = hex_to_32(covenant_id, "covenant id")?;
    if fee_sompi == 0 || fee_sompi > max_fee
        || fee_sompi >= utxo.amount {
        return Err(JsValue::from_str("Claim fee is outside the covenant limit"));
    }
    let output_amount = utxo.amount - fee_sompi;
    let owner_key_hex = format!("02{}", hex::encode(owner));
    let pskt = serde_json::json!({
        "global": {
            "version": 0u8, "txVersion": 1u16, "fallbackLockTime": locktime_daa,
            "inputsModifiable": false, "outputsModifiable": false,
            "inputCount": 1u16, "outputCount": 1u16, "xpubs": {},
            "id": serde_json::Value::Null, "proprietaries": {}
        },
        "inputs": [{
            "utxoEntry": {
                "amount": utxo.amount,
                "scriptPublicKey": format!("0000{}", hex::encode(&utxo.script_public_key)),
                "blockDaaScore": utxo.block_daa_score,
                "isCoinbase": false,
                "covenantId": covenant_id
            },
            "previousOutpoint": { "transactionId": utxo.tx_id, "index": utxo.index },
            "sequence": 0u64, "minTime": serde_json::Value::Null,
            "partialSigs": {}, "sighashType": 1u8,
            "redeemScript": hex::encode(&redeem), "sigOpCount": 1u8,
            "bip32Derivations": { owner_key_hex: { "masterFingerprint": "00000000", "path": [] } },
            "finalScriptSig": serde_json::Value::Null,
            "proprietaries": { "timeLockedClaim": true }
        }],
        "outputs": [{
            "amount": output_amount,
            "scriptPublicKey": format!("0000{}", hex::encode(destination_spk)),
            "covenantBinding": serde_json::Value::Null,
            "redeemScript": serde_json::Value::Null,
            "bip32Derivations": {}, "proprietaries": {}
        }]
    });
    let json = serde_json::to_vec(&serde_json::Value::Array(vec![pskt]))
        .map_err(|e| JsValue::from_str(&format!("Serialize time-locked claim: {e}")))?;
    let mut wire = b"PSKB".to_vec();
    wire.extend_from_slice(hex::encode(json).as_bytes());
    Ok(hex::encode(wire))
}

/// Derive the recovery-aware V2 vault. All destination scripts, the recovery
/// key, and the selected recovery mode are committed into the P2SH address.
#[wasm_bindgen]
pub fn derive_protected_vault_with_recovery(
    kpub_str: &str,
    receive_index: u32,
    approved_addresses_json: &str,
    recovery_address: &str,
    delay_daa: u64,
    emergency_anytime: bool,
    network: &str,
) -> Result<String, JsValue> {
    derive_protected_vault_versioned(kpub_str, receive_index, approved_addresses_json, recovery_address, delay_daa, emergency_anytime, network, 2)
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn derive_protected_vault_versioned(
    kpub_str: &str,
    receive_index: u32,
    approved_addresses_json: &str,
    recovery_address: &str,
    delay_daa: u64,
    emergency_anytime: bool,
    network: &str,
    script_version: u8,
) -> Result<String, JsValue> {
    let max_fee = versioned_fee(script_version, false).map_err(|e| JsValue::from_str(&e))?;
    let prefix = vault_network(network).map_err(JsValue::from_str)?;
    let addresses: Vec<String> = serde_json::from_str(approved_addresses_json)
        .map_err(|e| JsValue::from_str(&format!("Bad approved address list: {e}")))?;
    if addresses.is_empty() || addresses.len() > 5 {
        return Err(JsValue::from_str(
            "Protected Vault requires 1 to 5 approved destinations",
        ));
    }
    let to_spk = |address: &str| -> Result<Vec<u8>, JsValue> {
        if !address.starts_with(&format!("{prefix}:")) {
            return Err(JsValue::from_str(
                "Vault destinations must match its network",
            ));
        }
        let (version, payload) =
            address::decode_address(address).map_err(|e| JsValue::from_str(&e))?;
        if version != 0 || payload.len() != 32 {
            return Err(JsValue::from_str(
                "Vault destinations must be version-0 P2PK addresses",
            ));
        }
        let mut spk = vec![0x00, 0x00, 0x20];
        spk.extend_from_slice(&payload);
        spk.push(0xac);
        Ok(spk)
    };
    let approved_spks = addresses
        .iter()
        .map(|address| to_spk(address))
        .collect::<Result<Vec<_>, _>>()?;
    let recovery_spk = to_spk(recovery_address)?;
    if approved_spks.contains(&recovery_spk) {
        return Err(JsValue::from_str(
            "Recovery address must differ from every approved destination",
        ));
    }

    let account = bip32::ExtPubKey::from_kpub(kpub_str).map_err(|e| JsValue::from_str(&e))?;
    let owner = account
        .derive_child(0)
        .and_then(|chain| chain.derive_child(receive_index))
        .map_err(|e| JsValue::from_str(&e))?;
    let owner_pubkey = owner.x_only_bytes();
    let redeem_script = build_versioned_protected_script(
        script_version,
        &owner_pubkey,
        &approved_spks,
        &recovery_spk,
        delay_daa,
        max_fee,
        emergency_anytime,
    )
    .map_err(|e| JsValue::from_str(&e))?;
    // Funding must never accept a policy that the supported spending stack rejects.
    vault_signing::decode_script(&redeem_script, 3)
        .map_err(|error| JsValue::from_str(&format!("Unsupported vault policy: {error}")))?;
    let vault_spk = kspt::protected_vault_p2sh_spk(&redeem_script);
    let mut script_hash = [0u8; 32];
    script_hash.copy_from_slice(&vault_spk[4..36]);
    let vault_address = address::encode_p2sh_address(&script_hash, prefix);
    serde_json::to_string(&serde_json::json!({
        "owner_derivation_index": receive_index,
        "owner_derivation_path": format!("/0/{}", receive_index),
        "owner_public_key": hex::encode(owner_pubkey),
        "redeem_script_hex": hex::encode(&redeem_script),
        "script_hash_hex": hex::encode(script_hash),
        "vault_address": vault_address,
        "delay_daa": delay_daa,
        "contract_type": "protectedVault",
        "network": network,
        "script_version": script_version,
        "approved_addresses": addresses,
        "maximum_fee_sompi": max_fee,
        "recovery_address": recovery_address,
        "recovery_path": if emergency_anytime { "emergencyAnytime" } else { "cancelPendingWithdrawal" },
    })).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub fn derive_protected_vault_pending_with_recovery(
    owner_pubkey_hex: &str,
    destination_address: &str,
    recovery_address: &str,
    delay_daa: u64,
) -> Result<String, JsValue> {
    derive_protected_vault_pending_versioned(owner_pubkey_hex, destination_address, recovery_address, delay_daa, 2)
}

#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub fn derive_protected_vault_pending_versioned(
    owner_pubkey_hex: &str,
    destination_address: &str,
    recovery_address: &str,
    delay_daa: u64,
    script_version: u8,
) -> Result<String, JsValue> {
    let max_fee = versioned_fee(script_version, false).map_err(|e| JsValue::from_str(&e))?;
    let owner: [u8; 32] = hex::decode(owner_pubkey_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad owner key: {e}")))?
        .try_into()
        .map_err(|_| JsValue::from_str("Owner key must be 32 bytes"))?;
    let spend_network = vault_address_network(destination_address).map_err(JsValue::from_str)?;
    let decode = |address: &str| -> Result<Vec<u8>, JsValue> {
        if vault_address_network(address).map_err(JsValue::from_str)? != spend_network {
            return Err(JsValue::from_str("Pending destinations must match the selected network"));
        }
        let script =
            address::address_to_script_pubkey(address).map_err(|e| JsValue::from_str(&e))?;
        if script.len() != 34 || script[0] != 0x20 || script[33] != 0xac {
            return Err(JsValue::from_str("Pending destination must be P2PK"));
        }
        let mut spk = vec![0, 0];
        spk.extend_from_slice(&script);
        Ok(spk)
    };
    let destination = decode(destination_address)?;
    let recovery = decode(recovery_address)?;
    let redeem = build_versioned_pending_script(
        script_version,
        &owner,
        &destination,
        &recovery,
        delay_daa,
        max_fee,
    )
    .map_err(|e| JsValue::from_str(&e))?;
    let spk = kspt::protected_vault_p2sh_spk(&redeem);
    let mut hash = [0u8; 32];
    hash.copy_from_slice(&spk[4..36]);
    serde_json::to_string(&serde_json::json!({
        "pending_address": address::encode_p2sh_address(&hash, vault_network(spend_network).map_err(JsValue::from_str)?),
        "script_version": script_version,
        "redeem_script_hex": hex::encode(redeem),
        "destination_address": destination_address,
        "recovery_address": recovery_address,
        "delay_daa": delay_daa,
    }))
    .map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Decode a Kaspa address → JSON { version, payload_hex }
#[wasm_bindgen]
pub fn decode_address(addr: &str) -> Result<String, JsValue> {
    let (version, payload) = address::decode_address_payload(addr).map_err(|e| JsValue::from_str(&e))?;
    let result = serde_json::json!({
        "version": version,
        "payload": hex::encode(payload),
    });
    serde_json::to_string(&result).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Validate and normalize a destination address without throwing across the
/// JavaScript bridge. The iOS send screen expects a structured result so an
/// invalid paste remains a normal validation state rather than a JS exception.
#[wasm_bindgen]
pub fn validate_kaspa_address(addr: &str) -> String {
    let normalized = addr.trim().to_ascii_lowercase();
    let network = if normalized.starts_with("kaspa:") {
        Some("mainnet")
    } else if normalized.starts_with("kaspatest:") {
        Some("testnet-10")
    } else {
        None
    };
    let result = if network.is_none() {
        serde_json::json!({
            "valid": false,
            "network": serde_json::Value::Null,
            "normalized": serde_json::Value::Null,
            "reason": "Enter a Kaspa address for the selected network."
        })
    } else {
        match address::address_to_script_pubkey(&normalized) {
            Ok(_) => serde_json::json!({
                "valid": true,
                "network": network,
                "normalized": normalized,
                "reason": serde_json::Value::Null
            }),
            Err(error) => serde_json::json!({
                "valid": false,
                "network": network,
                "normalized": serde_json::Value::Null,
                "reason": error
            }),
        }
    };

    serde_json::to_string(&result).unwrap_or_else(|_| {
        r#"{"valid":false,"network":null,"normalized":null,"reason":"Address validation failed."}"#
            .to_string()
    })
}

/// Compute unkeyed Blake2b-256 hash of the input bytes (hex in, hex out).
/// Used for atomic swap expected hash computation from preimage.
#[wasm_bindgen]
pub fn blake2b_hash(input_hex: &str) -> Result<String, JsValue> {
    let input =
        hex::decode(input_hex).map_err(|e| JsValue::from_str(&format!("bad hex: {}", e)))?;
    let hash = blake2b_simd::Params::new().hash_length(32).hash(&input);
    Ok(hex::encode(hash.as_bytes()))
}

/// Compute SHA-256 hash of the input bytes (hex in, hex out).
/// Used for cross-chain atomic swap expected hash computation.
#[wasm_bindgen]
pub fn sha256_hash(input_hex: &str) -> Result<String, JsValue> {
    let input =
        hex::decode(input_hex).map_err(|e| JsValue::from_str(&format!("bad hex: {}", e)))?;
    use sha2::{Digest, Sha256};
    let hash = Sha256::digest(&input);
    Ok(hex::encode(hash))
}

/// Derive the 32-byte AES-256 key used for encrypting covenant payloads.
/// Key = blake2b(chain_code || "covenant-payload-key"), where chain_code
/// is the 32-byte BIP32 chain code extracted from the kpub (bytes 13..45).
/// This key is deterministic from the seed (chain_code is derived from seed
/// via BIP32), so recovery only requires the seed -> kpub -> this key.
#[wasm_bindgen]
pub fn derive_covenant_payload_key(kpub_str: &str) -> Result<String, JsValue> {
    if !kpub_str.starts_with("kpub") && !kpub_str.starts_with("ktub") {
        return Err(JsValue::from_str("Not a kpub/ktub"));
    }
    let decoded = bs58::decode(kpub_str)
        .into_vec()
        .map_err(|e| JsValue::from_str(&format!("Base58 decode error: {}", e)))?;
    if decoded.len() < 78 {
        return Err(JsValue::from_str(&format!(
            "kpub too short: {} bytes",
            decoded.len()
        )));
    }
    let chain_code = &decoded[13..45]; // 32-byte BIP32 chain code
    let mut input = Vec::with_capacity(32 + 21);
    input.extend_from_slice(chain_code);
    input.extend_from_slice(b"covenant-payload-key");
    let hash = blake2b_simd::Params::new().hash_length(32).hash(&input);
    Ok(hex::encode(hash.as_bytes()))
}

/// Build the plaintext covenant payload blob: [version:1][type:1][params...]
/// version = 0x01, type = covenant type byte. Caller provides params as hex.
/// Returns hex of the assembled plaintext (ready for AES-GCM encryption in JS).
#[wasm_bindgen]
pub fn build_covenant_payload(covenant_type: u8, params_hex: &str) -> Result<String, JsValue> {
    let params = hex::decode(params_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad params hex: {}", e)))?;
    let mut blob = Vec::with_capacity(2 + params.len());
    blob.push(0x01); // version
    blob.push(covenant_type);
    blob.extend_from_slice(&params);
    Ok(hex::encode(&blob))
}

/// Parse a decrypted covenant payload blob: [version:1][type:1][params...]
/// Returns JSON: { "version": 1, "covenant_type": N, "params_hex": "..." }
#[wasm_bindgen]
pub fn parse_covenant_payload(plaintext_hex: &str) -> Result<String, JsValue> {
    let blob = hex::decode(plaintext_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad plaintext hex: {}", e)))?;
    if blob.len() < 2 {
        return Err(JsValue::from_str("Payload too short"));
    }
    let version = blob[0];
    let cov_type = blob[1];
    let params_hex = hex::encode(&blob[2..]);
    let result = serde_json::json!({
        "version": version,
        "covenant_type": cov_type,
        "params_hex": params_hex,
    });
    serde_json::to_string(&result).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Parse a kpub (extended public key) and extract the account-level xonly pubkey.
/// Returns JSON: { "account_pubkey": "64-char hex xonly" }
#[wasm_bindgen]
pub fn parse_kpub(kpub_str: &str) -> Result<String, JsValue> {
    if !kpub_str.starts_with("kpub") {
        return Err(JsValue::from_str("Not a kpub"));
    }
    // Base58 decode the full string
    let decoded = bs58::decode(kpub_str)
        .into_vec()
        .map_err(|e| JsValue::from_str(&format!("Base58 decode error: {}", e)))?;
    // BIP32 extended key: 4(version) + 1(depth) + 4(parent_fp) + 4(child_num) + 32(chaincode) + 33(key) + 4(checksum) = 82 bytes
    if decoded.len() < 78 {
        return Err(JsValue::from_str(&format!(
            "kpub too short: {} bytes",
            decoded.len()
        )));
    }
    // The compressed pubkey is at bytes 45..78
    let key = &decoded[45..78];
    if key[0] != 0x02 && key[0] != 0x03 {
        return Err(JsValue::from_str(&format!(
            "Invalid pubkey prefix: 0x{:02x}",
            key[0]
        )));
    }
    let xonly = hex::encode(&key[1..]);
    let result = serde_json::json!({
        "account_pubkey": xonly,
    });
    serde_json::to_string(&result).map_err(|e| JsValue::from_str(&e.to_string()))
}

// ─── ZK Proof Covenant (Groth16 via OP_ZK_PRECOMPILE) ───

// ================================================================
// KasFreeze: Timed Auto-Release
// ================================================================

// ================================================================
// KasFreeze Beacon: decentralized UTXO relay
// ================================================================

/// Same as `create_covenant_pskb` but includes a TX payload.
/// Used for crowdfund campaign deposits where the VK is embedded in the payload.
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub async fn create_covenant_pskb_with_payload(
    wallet_json: &str,
    covenant_address: &str,
    send_amount: u64,
    fee: u64,
    change_address: &str,
    payload_hex: &str,
    utxo_indices_csv: &str,
    ws_url: &str,
    tag_genesis: bool,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet JSON: {}", e)))?;

    let covenant_spk =
        address::address_to_script_pubkey(covenant_address).map_err(|e| JsValue::from_str(&e))?;
    let change_spk =
        address::address_to_script_pubkey(change_address).map_err(|e| JsValue::from_str(&e))?;
    let payload = hex::decode(payload_hex)
        .map_err(|e| JsValue::from_str(&format!("Bad payload hex: {}", e)))?;

    let mut utxos = rpc::fetch_all_utxos(ws_url, &wallet)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    // Sort to match JS-side UTXO picker order (amount desc, then txid asc + index asc)
    utxos.sort_by(|a, b| {
        b.amount
            .cmp(&a.amount)
            .then_with(|| a.tx_id.cmp(&b.tx_id))
            .then_with(|| a.index.cmp(&b.index))
    });

    let manual_indices: Vec<usize> = utxo_indices_csv
        .split(',')
        .filter_map(|s| s.trim().parse().ok())
        .collect();

    // Deposit-fee floor from the ACTUAL input count (single source of truth). JS estimates
    // the fee with selectedUtxoIndices.length, which is 0 on auto-select and so underpays
    // the node's compute-mass floor. The builder knows the real count, so it recomputes the
    // fee here and bumps the passed-in value up to it. Mirrors the JS covDepositFee formula;
    // a genesis spends plain wallet inputs, so there is no revealed redeem to price.
    let payload_len = payload.len() as u64;
    let deposit_fee = |n_inputs: u64| -> u64 {
        const FEE_RATE: u64 = 100; // sompi per gram (node relay rate)
        let per_p2pk = n_inputs * (45 + 66 + 4); // outpoint+seq + 66B schnorr sig push
        let cov_out_bytes = 35 + if tag_genesis { 32 } else { 0 }; // P2SH spk (+ covenant_id field)
        let change_out_bytes = 43u64; // P2PK change output
        let est_tx_bytes = 46 + per_p2pk + cov_out_bytes + change_out_bytes + payload_len + 10;
        let sig_op_mass = n_inputs * 1000; // sig_op_count = 1 per input
        let spk_mass = (35 + 34) * 10; // covenant P2SH spk + change P2PK spk
        let compute_mass = est_tx_bytes + sig_op_mass + spk_mass;
        ((compute_mass * FEE_RATE * 115) / 100).max(100_000) // * 1.15 margin, degenerate backstop
    };

    let mut fee = fee;
    let mut target = send_amount + fee;
    let mut selected = Vec::new();
    let mut total = 0u64;

    if !manual_indices.is_empty() {
        // Manual UTXO selection: use exactly the picked UTXOs.
        for &idx in &manual_indices {
            if idx >= utxos.len() {
                return Err(JsValue::from_str(&format!(
                    "UTXO index {} out of range (have {})",
                    idx,
                    utxos.len()
                )));
            }
            selected.push(utxos[idx].clone());
            total += utxos[idx].amount;
        }
        // Bump the fee to the floor for the count actually picked.
        fee = fee.max(deposit_fee(selected.len() as u64));
        target = send_amount + fee;
    } else {
        // Auto-select greedy, recomputing the fee as the count grows so the selection
        // always covers send_amount plus the fee for the inputs actually chosen.
        for u in &utxos {
            selected.push(u.clone());
            total += u.amount;
            fee = fee.max(deposit_fee(selected.len() as u64));
            target = send_amount + fee;
            if total >= target {
                break;
            }
        }
    }

    // Auto-adjust send_amount if manual selection covers fee but not full amount+fee
    let mut adjusted_send = send_amount;
    if total < target && total > fee && !manual_indices.is_empty() {
        adjusted_send = total - fee;
        target = total;
        web_sys::console::log_1(
            &format!(
                "[KasSee] Auto-adjusted send: {} -> {} (fee {})",
                send_amount, adjusted_send, fee
            )
            .into(),
        );
    }

    if total < target {
        return Err(JsValue::from_str(&format!(
            "Insufficient funds: {} < {}",
            total, target
        )));
    }

    // Covenant_id-bound genesis (global spending limit). Two funding modes:
    //   - send_amount == 0: fund the whole selection into the single thread with no
    //     change. This is the "fund everything" default.
    //   - send_amount  > 0: honor the requested principal and emit change back to the
    //     wallet, exactly like a normal covenant deposit. The thread is still a single
    //     tagged output[0]; the change is plain wallet money, never a second thread, so
    //     the per-spend cap still governs the whole thread.
    if tag_genesis && send_amount == 0 && total > fee {
        adjusted_send = total - fee;
    }

    // KIP-9 / v2.0.1: a covenant_id-tagged genesis output is plurality 2, so it must
    // clear the storage-mass floor. Mirror the withdraw/topup continuation floor.
    const MIN_GENESIS_SOMPI: u64 = 10_000_000; // 0.1 KAS
    if tag_genesis && adjusted_send < MIN_GENESIS_SOMPI {
        return Err(JsValue::from_str(&format!(
            "Genesis funding {} sompi ({:.4} KAS) is too small for a covenant thread. \
             Fund at least 0.1 KAS so the tagged output clears the storage-mass floor.",
            adjusted_send,
            adjusted_send as f64 / 1e8
        )));
    }

    let change = total - adjusted_send - fee;

    // For a covenant_id-bound genesis (e.g. global spending limit), tag output[0]
    // with G = covenant_id(funding_input[0].outpoint, [output[0]]). The thread then
    // carries G on-chain, so the continuation can reuse it (true continuation) and
    // the node serves it back on the UTXO. authorizing_input = 0 (the funding input).
    let genesis_binding: Option<(u16, [u8; 32])> = if tag_genesis {
        let fund_txid = hex::decode(&selected[0].tx_id)
            .map_err(|e| JsValue::from_str(&format!("Bad funding txid: {}", e)))?;
        if fund_txid.len() != 32 {
            return Err(JsValue::from_str("funding txid not 32 bytes"));
        }
        let mut t = [0u8; 32];
        t.copy_from_slice(&fund_txid);
        let g = kspt::compute_covenant_id(
            &t,
            selected[0].index,
            &[(0u32, adjusted_send, 0u16, covenant_spk.as_slice())],
        );
        web_sys::console::log_1(
            &format!(
                "[KasSee] Tagged genesis: covenant_id (G) = {}",
                hex::encode(g)
            )
            .into(),
        );
        Some((0u16, g))
    } else {
        None
    };

    let mut outputs = vec![kspt::PskbOutput {
        amount: adjusted_send,
        script: covenant_spk,
        covenant: genesis_binding, // Some((0, G)) tags the genesis; None = plain (tx_version=0)
    }];
    if change > 0 {
        outputs.push(kspt::PskbOutput {
            amount: change,
            script: change_spk,
            covenant: None,
        });
    }

    let pskb_hex = kspt::serialize_pskb_with_covenants_and_payload(&selected, &outputs, &payload)
        .map_err(|e| JsValue::from_str(&e))?;

    web_sys::console::log_1(
        &format!(
            "[KasSee] Covenant PSKB (payload): {} chars, {} inputs, {} outputs, payload {} bytes",
            pskb_hex.len(),
            selected.len(),
            outputs.len(),
            payload.len()
        )
        .into(),
    );

    Ok(pskb_hex)
}

// ================================================================
// KasFreeze Beacon Path C: Pure UTXO WASM exports
// ================================================================

/// Get the current virtual DAA score from the node.
#[wasm_bindgen]
pub async fn get_virtual_daa_score(ws_url: &str) -> Result<String, JsValue> {
    let daa = rpc::get_virtual_daa_score(ws_url)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    Ok(daa.to_string())
}

/// Build a NotifyVirtualChainChanged subscribe request (raw bytes).
#[wasm_bindgen]
pub fn build_vcc_subscribe_request(request_id: u64) -> Result<Vec<u8>, JsValue> {
    let mut payload = Vec::new();
    // Scope: u16(version=1) + u32(variant=0 for BlockAdded) + bw_bytes(empty inner scope)
    rpc::bw_u16_pub(&mut payload, 1).map_err(|e| JsValue::from_str(&e.to_string()))?;
    rpc::bw_u32_pub(&mut payload, 0).map_err(|e| JsValue::from_str(&e.to_string()))?; // BlockAdded = variant 0
                                                                                      // Empty inner scope: bw_bytes of just a version u16
    let mut inner = Vec::new();
    rpc::bw_u16_pub(&mut inner, 1).map_err(|e| JsValue::from_str(&e.to_string()))?;
    rpc::bw_bytes_pub(&mut payload, &inner).map_err(|e| JsValue::from_str(&e.to_string()))?;
    let request = rpc::build_request_pub(request_id, 3, &payload);
    Ok(request)
}

/// Build a NotifyUtxosChanged subscribe request.
#[wasm_bindgen]
pub fn build_utxo_subscribe_request(
    covenant_address: &str,
    request_id: u64,
) -> Result<Vec<u8>, JsValue> {
    let mut payload = Vec::new();
    // Scope: u16(version=1) + Borsh_enum(Scope::UtxosChanged = u32(4))
    // + serialize!(UtxosChangedScope) = bw_bytes(u16(1) + Vec<Address>)
    rpc::bw_u16_pub(&mut payload, 1).map_err(|e| JsValue::from_str(&e.to_string()))?;
    rpc::bw_u32_pub(&mut payload, 4).map_err(|e| JsValue::from_str(&e.to_string()))?; // Scope variant 4 = UtxosChanged
                                                                                      // Inner scope: bw_bytes wraps (u16(1) + Vec<Address>)
    let mut inner = Vec::new();
    rpc::bw_u16_pub(&mut inner, 1).map_err(|e| JsValue::from_str(&e.to_string()))?;
    rpc::bw_u32_pub(&mut inner, 1).map_err(|e| JsValue::from_str(&e.to_string()))?; // 1 address
    rpc::borsh_write_address_pub(&mut inner, covenant_address)
        .map_err(|e| JsValue::from_str(&e.to_string()))?;
    rpc::bw_bytes_pub(&mut payload, &inner).map_err(|e| JsValue::from_str(&e.to_string()))?;
    // Op 3 = Subscribe
    let request = rpc::build_request_pub(request_id, 3, &payload);
    Ok(request)
}

/// Search a specific block (by hash hex) for a TX that spent the given outpoint.
/// Returns hex-encoded preimage if found, empty string if not.
#[wasm_bindgen]
pub async fn find_preimage_in_block(
    block_hash_hex: &str,
    outpoint_txid_hex: &str,
    ws_url: &str,
) -> Result<String, JsValue> {
    let txid_bytes = hex::decode(outpoint_txid_hex)
        .map_err(|e| JsValue::from_str(&format!("Invalid txid: {}", e)))?;
    let hash_bytes = hex::decode(block_hash_hex)
        .map_err(|e| JsValue::from_str(&format!("Invalid block hash: {}", e)))?;
    if hash_bytes.len() != 32 || txid_bytes.len() != 32 {
        return Err(JsValue::from_str("Hash and txid must be 32 bytes"));
    }
    let mut hash = [0u8; 32];
    hash.copy_from_slice(&hash_bytes);
    let raw = rpc::get_block_raw(ws_url, &hash)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    if let Some(preimage) = rpc::scan_raw_for_preimage_pub(&raw, &txid_bytes) {
        Ok(hex::encode(&preimage))
    } else {
        Ok(String::new())
    }
}

/// Test function: GetSink + GetBlock(sink, include_transactions=true).
/// Call from browser console: await test_getblock("ws://localhost:17210")
/// Returns a summary string. If the node crashes, you'll know GetBlock is the culprit.
#[wasm_bindgen]
pub async fn test_getblock(ws_url: &str) -> Result<String, JsValue> {
    use rpc::{get_block_raw, get_sink_hash};

    let sink = get_sink_hash(ws_url)
        .await
        .map_err(|e| JsValue::from_str(&format!("GetSink failed: {}", e)))?;
    let sink_hex = hex::encode(sink);

    let raw = get_block_raw(ws_url, &sink)
        .await
        .map_err(|e| JsValue::from_str(&format!("GetBlock failed: {}", e)))?;

    Ok(format!(
        "OK. Sink: {}. Block: {} bytes.",
        sink_hex,
        raw.len()
    ))
}

// ─── State Machine Covenant (Supply Chain) ───

// ─── RISC0 Succinct ZK Covenant ───

// ================================================================
// KIP-21 ZK Bridge PoC (Groth16 over BN254)
// ================================================================

/// Helper: decode hex to [u8; 32].
pub(crate) fn hex_to_32(hex_str: &str, name: &str) -> Result<[u8; 32], JsValue> {
    let bytes =
        hex::decode(hex_str).map_err(|e| JsValue::from_str(&format!("Bad {} hex: {}", name, e)))?;
    if bytes.len() != 32 {
        return Err(JsValue::from_str(&format!(
            "{} must be 32 bytes, got {}",
            name,
            bytes.len()
        )));
    }
    let mut arr = [0u8; 32];
    arr.copy_from_slice(&bytes);
    Ok(arr)
}

// ================================================================
// KIP-21 ZK Rollup State Transition (Groth16 over BN254)
// ================================================================

/// Helper: serialize a BN254 field element.
// Kept: Groth16 field serializer, ZK infrastructure.
#[allow(dead_code)]
fn ark_serialize_field(f: &ark_bn254::Fr) -> Result<Vec<u8>, JsValue> {
    use ark_serialize::CanonicalSerialize;
    let mut buf = Vec::new();
    f.serialize_compressed(&mut buf)
        .map_err(|e| JsValue::from_str(&format!("Serialize failed: {}", e)))?;
    Ok(buf)
}

// ================================================================
// KIP-21 Persistent Rollup Covenant
// ================================================================

// ================================================================
// Covenant PSKB: air-gap signed covenant TX via KasSigner
// ================================================================

/// Build a PSKB for a covenant genesis TX (wallet -> covenant P2SH).
///
/// The PSKB includes covenant binding data so KasSigner computes the
/// correct sighash for TX version 1. After KasSigner signs, KasSee
/// extracts the signature and broadcasts with output v2 + covenant binding.
///
/// Returns: PSKB hex string for QR display
#[wasm_bindgen]
#[allow(clippy::too_many_arguments)]
pub async fn create_covenant_pskb(
    wallet_json: &str,
    covenant_address: &str,
    send_amount: u64,
    fee: u64,
    change_address: &str,
    _covenant_id_hex: &str, // ignored, computed from selected UTXO
    utxo_indices_csv: &str,
    ws_url: &str,
) -> Result<String, JsValue> {
    let wallet: bip32::WalletData = serde_json::from_str(wallet_json)
        .map_err(|e| JsValue::from_str(&format!("Bad wallet JSON: {}", e)))?;

    let covenant_spk =
        address::address_to_script_pubkey(covenant_address).map_err(|e| JsValue::from_str(&e))?;
    let change_spk =
        address::address_to_script_pubkey(change_address).map_err(|e| JsValue::from_str(&e))?;

    // Fetch UTXOs
    let mut utxos = rpc::fetch_all_utxos(ws_url, &wallet)
        .await
        .map_err(|e| JsValue::from_str(&e))?;
    // Sort to match JS-side UTXO picker order
    utxos.sort_by(|a, b| {
        b.amount
            .cmp(&a.amount)
            .then_with(|| a.tx_id.cmp(&b.tx_id))
            .then_with(|| a.index.cmp(&b.index))
    });

    let manual_indices: Vec<usize> = utxo_indices_csv
        .split(',')
        .filter_map(|s| s.trim().parse().ok())
        .collect();

    // Deposit-fee floor from the ACTUAL input count (single source of truth), same as
    // create_covenant_pskb_with_payload. JS estimates the fee with a guessed input count
    // (selectedUtxoIndices.length, which is 0 on auto-select, or a hardcoded value), which
    // can underpay the node's compute-mass floor. The builder knows the real count, so it
    // recomputes the fee here and bumps the passed-in value up to it. This builder carries
    // no payload and always tags output[0] with the covenant_id.
    let deposit_fee = |n_inputs: u64| -> u64 {
        const FEE_RATE: u64 = 100; // sompi per gram (node relay rate)
        let per_p2pk = n_inputs * (45 + 66 + 4); // outpoint+seq + 66B schnorr sig push
        let cov_out_bytes = 35 + 32; // P2SH spk + covenant_id field (always tagged)
        let change_out_bytes = 43u64; // P2PK change output
        let est_tx_bytes = 46 + per_p2pk + cov_out_bytes + change_out_bytes + 10;
        let sig_op_mass = n_inputs * 1000; // sig_op_count = 1 per input
        let spk_mass = (35 + 34) * 10; // covenant P2SH spk + change P2PK spk
        let compute_mass = est_tx_bytes + sig_op_mass + spk_mass;
        ((compute_mass * FEE_RATE * 115) / 100).max(100_000) // * 1.15 margin, degenerate backstop
    };

    let mut fee = fee;
    let mut target = send_amount + fee;
    let mut selected = Vec::new();
    let mut total = 0u64;

    if !manual_indices.is_empty() {
        for &idx in &manual_indices {
            if idx >= utxos.len() {
                return Err(JsValue::from_str(&format!(
                    "UTXO index {} out of range (have {})",
                    idx,
                    utxos.len()
                )));
            }
            selected.push(utxos[idx].clone());
            total += utxos[idx].amount;
        }
        // Bump the fee to the floor for the count actually picked.
        fee = fee.max(deposit_fee(selected.len() as u64));
        target = send_amount + fee;
    } else {
        // Auto-select greedy, recomputing the fee as the count grows so the selection
        // always covers send_amount plus the fee for the inputs actually chosen.
        for u in &utxos {
            selected.push(u.clone());
            total += u.amount;
            fee = fee.max(deposit_fee(selected.len() as u64));
            target = send_amount + fee;
            if total >= target {
                break;
            }
        }
    }

    // Auto-adjust send_amount if manual selection covers fee but not full amount+fee
    let mut adjusted_send = send_amount;
    if total < target && total > fee && !manual_indices.is_empty() {
        adjusted_send = total - fee;
        target = total;
        web_sys::console::log_1(
            &format!(
                "[KasSee] Auto-adjusted send: {} -> {} (fee {})",
                send_amount, adjusted_send, fee
            )
            .into(),
        );
    }

    if total < target {
        return Err(JsValue::from_str(&format!(
            "Insufficient funds: {} < {}",
            total, target
        )));
    }

    // Compute covenant_id from the first selected UTXO's outpoint + output[0]
    let txid_bytes: [u8; 32] = hex::decode(&selected[0].tx_id)
        .map_err(|e| JsValue::from_str(&format!("Bad txid: {}", e)))?
        .try_into()
        .map_err(|_| JsValue::from_str("txid not 32 bytes"))?;

    let auth_outputs = vec![(0u32, adjusted_send, 0u16, covenant_spk.as_slice())];
    let covenant_id = kspt::compute_covenant_id(&txid_bytes, selected[0].index, &auth_outputs);

    web_sys::console::log_1(
        &format!(
            "[KasSee] Covenant PSKB: computed cov_id={} from utxo {}:{}",
            hex::encode(covenant_id),
            &selected[0].tx_id[..16],
            selected[0].index
        )
        .into(),
    );

    let change = total - adjusted_send - fee;

    let mut outputs = vec![kspt::PskbOutput {
        amount: adjusted_send,
        script: covenant_spk,
        covenant: Some((0u16, covenant_id)),
    }];
    if change > 0 {
        outputs.push(kspt::PskbOutput {
            amount: change,
            script: change_spk,
            covenant: None,
        });
    }

    let pskb_hex = kspt::serialize_pskb_with_covenants(&selected, &outputs, None)
        .map_err(|e| JsValue::from_str(&e))?;

    web_sys::console::log_1(
        &format!(
            "[KasSee] Covenant PSKB: {} chars, {} inputs, {} outputs, cov_id={}",
            pskb_hex.len(),
            selected.len(),
            outputs.len(),
            hex::encode(covenant_id)
        )
        .into(),
    );

    Ok(pskb_hex)
}

/// Bind standard-input hardware requests to an explicit network and verified public paths.
#[wasm_bindgen]
pub fn pskt_prepare_network_signing(wire: &str, wallet_json: &str, network: u8) -> Result<String, JsValue> {
    network_signing::prepare(wire, wallet_json, network).map_err(|e| JsValue::from_str(&e))
}

/// Read a complete transaction from a hinted block on the configured node.
/// The block is a lookup hint only; body identity is recomputed, and callers
/// still require the separate node-acceptance proof before closing a vault.
#[wasm_bindgen]
pub async fn fetch_vault_history_body(id: &str, block: &str, ws_url: &str) -> Result<String, JsValue> {
    let hash: [u8;32] = hex::decode(block).map_err(|_| JsValue::from_str("Invalid block hash"))?
        .try_into().map_err(|_| JsValue::from_str("Invalid block hash length"))?;
    let raw = rpc::get_block_raw(ws_url, &hash).await.map_err(|e| JsValue::from_str(&e))?;
    let body = vault_history_body::find(&raw, id).map_err(|e| JsValue::from_str(&e))?;
    serde_json::to_string(&body).map_err(|e| JsValue::from_str(&e.to_string()))
}

#[wasm_bindgen]
pub fn vault_finalized_history_body(wire: &str) -> Result<String, JsValue> {
    pskt::finalized_history_body(wire).map_err(|e| JsValue::from_str(&e))
}

/// Authenticate imported/local history again before use. Does not establish
/// signatures, policy compliance, node acceptance or finality.
#[wasm_bindgen]
pub fn verify_vault_history_body(body: &str, expected_id: &str) -> Result<String, JsValue> {
    vault_history_body::authenticate(body, expected_id).map_err(|e| JsValue::from_str(&e))
}

#[doc(hidden)]
#[cfg(feature = "protected-vault-verification")]
pub fn finalized_history_body_native(wire: &str) -> Result<String, String> {
    pskt::finalized_history_body(wire)
}

#[wasm_bindgen]
pub fn vault_live_output_script(root: &str, address: &str, network: &str) -> Result<String, JsValue> {
    vault_discovery::live_output_script(root, address, network).map(hex::encode).map_err(|e| JsValue::from_str(&e))
}
