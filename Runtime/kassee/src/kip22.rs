//! KIP-22 draft: purpose-22 Schnorr keys committed by ordinary P2SH outputs.
//! Address construction is network-aware. Local seed signing is Testnet 10 only.
use crate::{
    address,
    bip32::{ExtPubKey, WalletData},
    pskt, rpc,
};
use serde_json::{json, Value};
use wasm_bindgen::prelude::*;

fn error(e: String) -> JsValue {
    JsValue::from_str(&e)
}
fn prefix(network: &str) -> Result<&'static str, String> {
    match network {
        "mainnet" => Ok("kaspa"),
        "testnet-10" => Ok("kaspatest"),
        _ => Err("Unsupported KIP-22 network".into()),
    }
}
pub fn is_redeem(script: &[u8]) -> bool {
    script.len() == 34 && script[0] == 0x20 && script[33] == 0xac
}
pub(crate) fn redeem(account: &ExtPubKey, chain: u32, index: u32) -> Result<Vec<u8>, String> {
    if chain > 1 || index >= 10000 {
        return Err("Invalid KIP-22 derivation path".into());
    }
    Ok([
        vec![0x20],
        account
            .derive_child(chain)?
            .derive_child(index)?
            .x_only_bytes()
            .to_vec(),
        vec![0xac],
    ]
    .concat())
}
fn address_for(script: &[u8], network: &str) -> Result<String, String> {
    let hash = blake2b_simd::Params::new().hash_length(32).hash(script);
    Ok(address::encode_p2sh_address(
        hash.as_bytes().try_into().unwrap(),
        prefix(network)?,
    ))
}
pub fn extend(
    wallet: &WalletData,
    receive: u32,
    change: u32,
    network: &str,
) -> Result<WalletData, String> {
    prefix(network)?;
    if !(if network == "testnet-10" {
        wallet.kpub.starts_with("ktub")
    } else {
        wallet.kpub.starts_with("kpub")
    }) {
        return Err("KIP-22 account network mismatch".into());
    }
    let account = ExtPubKey::from_kpub(&wallet.kpub)?;
    let mut result = wallet.clone();
    for (branch, extra, pool) in [
        (0, receive, &mut result.receive_addresses),
        (1, change, &mut result.change_addresses),
    ] {
        let end = pool
            .len()
            .checked_add(extra as usize)
            .filter(|n| *n <= 10000)
            .ok_or("Address limit exceeded")?;
        let branch_key = account.derive_child(branch)?;
        for i in 0..end {
            let script = [
                vec![0x20],
                branch_key.derive_child(i as u32)?.x_only_bytes().to_vec(),
                vec![0xac],
            ]
            .concat();
            let expected = address_for(&script, network)?;
            if i < pool.len() {
                if pool[i] != expected {
                    return Err("KIP-22 address pool does not match its account".into());
                }
            } else {
                pool.push(expected);
            }
        }
    }
    Ok(result)
}
fn encode(obj: Value) -> Result<String, String> {
    Ok(hex::encode(
        [
            b"PSKB".as_slice(),
            hex::encode(serde_json::to_vec(&vec![obj]).map_err(|e| e.to_string())?).as_bytes(),
        ]
        .concat(),
    ))
}
fn parse<T: serde::de::DeserializeOwned>(text: &str) -> Result<T, String> {
    if text.len() > 524288 {
        return Err("KIP-22 payload too large".into());
    }
    serde_json::from_str(text).map_err(|e| e.to_string())
}
fn path(v: &Value) -> Result<(u32, u32), String> {
    let p = &v["proprietaries"]["kasSignerDerivation"];
    let chain = match p["chain"].as_str() {
        Some("receive") => 0,
        Some("change") => 1,
        _ => return Err("Missing KIP-22 chain".into()),
    };
    let index = p["index"]
        .as_u64()
        .filter(|i| *i < 10000)
        .ok_or("Invalid KIP-22 index")? as u32;
    Ok((chain, index))
}
fn validate(
    obj: &Value,
    wallet: &WalletData,
    network: &str,
    signed: bool,
) -> Result<Vec<Vec<u8>>, String> {
    extend(wallet, 0, 0, network)?;
    let g = &obj["global"];
    if !g["proprietaries"]
        .as_object()
        .is_some_and(|p| p.len() == 1 && p.contains_key("kip22"))
    {
        return Err("Unsupported KIP-22 metadata".into());
    }
    if g["txVersion"] != json!(0)
        || g["fallbackLockTime"].as_u64().unwrap_or(0) != 0
        || g["gas"].as_u64().unwrap_or(0) != 0
        || g["txPayload"].as_str().is_some_and(|s| !s.is_empty())
        || g["subnetworkId"]
            .as_str()
            .is_some_and(|s| s != "00".repeat(20))
        || !g["covenantBranch"].is_null()
    {
        return Err("KIP-22 requires an ordinary native transaction".into());
    }
    let inputs = obj["inputs"]
        .as_array()
        .filter(|a| (1..=8).contains(&a.len()))
        .ok_or("Invalid input count")?;
    let outputs = obj["outputs"]
        .as_array()
        .filter(|a| (1..=8).contains(&a.len()))
        .ok_or("Invalid output count")?;
    if g["inputCount"].as_u64() != Some(inputs.len() as u64)
        || g["outputCount"].as_u64() != Some(outputs.len() as u64)
    {
        return Err("Transaction counts changed".into());
    }
    let account = ExtPubKey::from_kpub(&wallet.kpub)?;
    let mut scripts = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut total = 0u64;
    for v in inputs {
        let (chain, index) = path(v)?;
        let script = redeem(&account, chain, index)?;
        let pool = if chain == 0 {
            &wallet.receive_addresses
        } else {
            &wallet.change_addresses
        };
        let (version, spk) = pskt::parse_spk_hex(
            v["utxoEntry"]["scriptPublicKey"]
                .as_str()
                .ok_or("Missing input script")?,
        )?;
        let txid = v["previousOutpoint"]["transactionId"]
            .as_str()
            .ok_or("Missing input ID")?;
        let id = hex::decode(txid).map_err(|_| "Invalid input ID")?;
        let n = v["previousOutpoint"]["index"]
            .as_u64()
            .filter(|n| *n <= u32::MAX as u64)
            .ok_or("Invalid outpoint index")?;
        if id.len() != 32
            || !seen.insert((id, n))
            || version != 0
            || spk != crate::kspt::protected_vault_p2sh_script(&script)
            || pool.get(index as usize) != Some(&address_for(&script, network)?)
            || v["redeemScript"].as_str() != Some(hex::encode(&script).as_str())
            || !v["utxoEntry"]["covenantId"].is_null()
            || !v["finalScriptSig"].is_null()
            || !v["minTime"].is_null()
            || v["sequence"].as_u64() != Some(0)
            || v["sighashType"].as_u64() != Some(1)
            || v["sigOpCount"].as_u64() != Some(1)
            || !v["proprietaries"]
                .as_object()
                .is_some_and(|p| p.keys().all(|k| k == "kasSignerDerivation"))
        {
            return Err("KIP-22 input does not match its account and script".into());
        }
        let partials = v["partialSigs"].as_object().ok_or("Missing signatures")?;
        if (!signed && !partials.is_empty()) || (signed && partials.len() != 1) {
            return Err("Unexpected KIP-22 signatures".into());
        }
        total = total
            .checked_add(
                v["utxoEntry"]["amount"]
                    .as_u64()
                    .filter(|v| *v > 0)
                    .ok_or("Invalid input amount")?,
            )
            .filter(|v| *v <= 9_007_199_254_740_991)
            .ok_or("Unsafe input total")?;
        scripts.push(script);
    }
    let mut out = 0u64;
    for v in outputs {
        if !v["covenantBinding"].is_null()
            || !v["covenant"].is_null()
            || !v["redeemScript"].is_null()
        {
            return Err("KIP-22 vault outputs are not supported yet".into());
        }
        let (version, spk) = pskt::parse_spk_hex(
            v["scriptPublicKey"]
                .as_str()
                .ok_or("Missing output script")?,
        )?;
        let known = (spk.len() == 34 && spk[0] == 0x20 && spk[33] == 0xac)
            || (spk.len() == 35 && spk[0..2] == [0xaa, 0x20] && spk[34] == 0x87)
            || (spk.len() == 35
                && spk[0] == 0x21
                && spk[34] == 0xab
                && k256::PublicKey::from_sec1_bytes(&spk[1..34]).is_ok());
        if version != 0
            || !known
            || !v["proprietaries"]
                .as_object()
                .is_some_and(|p| p.keys().all(|k| k == "kasSignerDerivation"))
        {
            return Err("Unsupported destination script".into());
        }
        if !v["proprietaries"]["kasSignerDerivation"].is_null() {
            let (chain, index) = path(v)?;
            if chain != 1
                || spk != crate::kspt::protected_vault_p2sh_script(&redeem(&account, chain, index)?)
            {
                return Err("KIP-22 change ownership mismatch".into());
            }
        }
        out = out
            .checked_add(
                v["amount"]
                    .as_u64()
                    .filter(|v| *v >= 66900)
                    .ok_or("Invalid output amount")?,
            )
            .ok_or("Output overflow")?;
    }
    let fee = total.checked_sub(out).ok_or("Outputs exceed inputs")?;
    let compute = 94
        + 1153 * inputs.len() as u64
        + outputs
            .iter()
            .map(|v| {
                let n = pskt::parse_spk_hex(v["scriptPublicKey"].as_str().unwrap())
                    .unwrap()
                    .1
                    .len() as u64;
                18 + n + 10 * (2 + n)
            })
            .sum::<u64>();
    let storage = crate::kspt::storage_mass_estimate(
        &inputs
            .iter()
            .map(|v| (v["utxoEntry"]["amount"].as_u64().unwrap(), 1))
            .collect::<Vec<_>>(),
        &outputs
            .iter()
            .map(|v| (v["amount"].as_u64().unwrap(), 1))
            .collect::<Vec<_>>(),
    );
    if compute.max(storage) > 100000 || fee < compute * 100 {
        return Err("KIP-22 fee or mass limit not met".into());
    }
    Ok(scripts)
}
/// Add exact redeem scripts and a public, network-bound origin descriptor.
pub fn prepare(wire: &str, wallet: &WalletData, network: &str) -> Result<String, String> {
    let mut obj = crate::vault_policy::decode(wire)?;
    let account = ExtPubKey::from_kpub(&wallet.kpub)?;
    for v in obj["inputs"].as_array_mut().ok_or("Missing inputs")? {
        let (chain, index) = path(v)?;
        v["redeemScript"] = json!(hex::encode(redeem(&account, chain, index)?));
    }
    obj["global"]["proprietaries"] =
        json!({"kip22":{"network":network,"wallet":wallet,"accountPath":"m/22'/111111'/0'"}});
    validate(&obj, wallet, network, false)?;
    encode(obj)
}
fn context(obj: &Value) -> Result<(WalletData, String), String> {
    let c = &obj["global"]["proprietaries"]["kip22"];
    if c["accountPath"] != "m/22'/111111'/0'" {
        return Err("Invalid KIP-22 origin".into());
    }
    Ok((
        serde_json::from_value(c["wallet"].clone()).map_err(|e| e.to_string())?,
        c["network"]
            .as_str()
            .ok_or("Missing KIP-22 network")?
            .into(),
    ))
}
fn hashes(obj: &Value, _scripts: &[Vec<u8>]) -> Result<Vec<[u8; 32]>, String> {
    let inputs = obj["inputs"].as_array().unwrap();
    let outputs = obj["outputs"].as_array().unwrap();
    let ids = inputs
        .iter()
        .map(|v| {
            hex::decode(v["previousOutpoint"]["transactionId"].as_str().unwrap())
                .unwrap()
                .try_into()
                .unwrap()
        })
        .collect::<Vec<[u8; 32]>>();
    let refs = inputs
        .iter()
        .enumerate()
        .map(|(i, v)| {
            (
                &ids[i],
                v["previousOutpoint"]["index"].as_u64().unwrap() as u32,
                0u64,
                1u8,
            )
        })
        .collect::<Vec<_>>();
    let outputs = outputs
        .iter()
        .map(|v| rpc::SighashOutput {
            value: v["amount"].as_u64().unwrap(),
            spk_version: 0,
            spk_script: pskt::parse_spk_hex(v["scriptPublicKey"].as_str().unwrap())
                .unwrap()
                .1,
            covenant: None,
        })
        .collect::<Vec<_>>();
    Ok(inputs
        .iter()
        .enumerate()
        .map(|(i, v)| {
            rpc::compute_sighash_all(
                0,
                &refs,
                i,
                0,
                &pskt::parse_spk_hex(v["utxoEntry"]["scriptPublicKey"].as_str().unwrap())
                    .unwrap()
                    .1,
                v["utxoEntry"]["amount"].as_u64().unwrap(),
                &outputs,
                0,
                &[],
                &[0; 20],
                0,
            )
        })
        .collect())
}
pub fn verify(wire: &str) -> Result<(), String> {
    let obj = crate::vault_policy::decode(wire)?;
    let (wallet, network) = context(&obj)?;
    let scripts = validate(&obj, &wallet, &network, true)?;
    let hashes = hashes(&obj, &scripts)?;
    for (i, v) in obj["inputs"].as_array().unwrap().iter().enumerate() {
        let key = hex::encode([vec![2], scripts[i][1..33].to_vec()].concat());
        let sig = v["partialSigs"][&key]["schnorr"]
            .as_str()
            .ok_or("Invalid KIP-22 signature key")?;
        let sig: [u8; 64] = hex::decode(sig)
            .map_err(|_| "Invalid signature")?
            .try_into()
            .map_err(|_| "Invalid signature length")?;
        if !crate::adaptor::bip340_verify(scripts[i][1..33].try_into().unwrap(), &hashes[i], &sig)?
        {
            return Err("KIP-22 signature verification failed".into());
        }
    }
    Ok(())
}
pub fn sign(wire: &str, mnemonic: &str) -> Result<String, String> {
    let mut obj = crate::vault_policy::decode(wire)?;
    let (wallet, network) = context(&obj)?;
    if network != "testnet-10" {
        return Err("Hot signing is Testnet 10 only".into());
    }
    let imported = crate::testnet_hot_wallet::import_for_purpose(mnemonic, 22)?;
    if imported.wallet.kpub != wallet.kpub {
        return Err("KIP-22 seed does not match this account".into());
    }
    let scripts = validate(&obj, &wallet, &network, false)?;
    let hashes = hashes(&obj, &scripts)?;
    for (i, v) in obj["inputs"].as_array_mut().unwrap().iter_mut().enumerate() {
        let (chain, index) = path(v)?;
        let secret =
            crate::testnet_hot_wallet::private_key_for_purpose(mnemonic, chain, index, 22)?;
        use k256::elliptic_curve::{bigint::U256, ops::Reduce};
        let scalar = <k256::Scalar as Reduce<U256>>::reduce_bytes((&secret).into());
        let sig = crate::adaptor::bip340_sign(&scalar, &hashes[i])?;
        v["partialSigs"] = json!({hex::encode([vec![2],scripts[i][1..33].to_vec()].concat()):{"schnorr":hex::encode(sig)}});
    }
    let signed = encode(obj)?;
    verify(&signed)?;
    Ok(signed)
}
pub fn signature_script(
    redeem: &[u8],
    partials: &serde_json::Map<String, Value>,
) -> Result<Vec<u8>, String> {
    if !is_redeem(redeem) || partials.len() != 1 {
        return Err("Invalid KIP-22 witness".into());
    }
    let key = hex::encode([vec![2], redeem[1..33].to_vec()].concat());
    let sig = hex::decode(
        partials.get(&key).ok_or("Missing KIP-22 signature key")?["schnorr"]
            .as_str()
            .ok_or("Missing KIP-22 signature")?,
    )
    .map_err(|_| "Invalid signature")?;
    if sig.len() != 64 {
        return Err("Invalid KIP-22 signature length".into());
    }
    Ok([vec![0x41], sig, vec![1, 0x22], redeem.to_vec()].concat())
}
#[wasm_bindgen]
pub fn kip22_public_wallet(account_key: &str, network: &str) -> Result<String, JsValue> {
    let wallet = WalletData { kpub: account_key.to_owned(), receive_addresses: vec![], change_addresses: vec![],
        next_receive_index: 0, next_change_index: 0 };
    let wallet = extend(&wallet, 20, 20, network).map_err(error)?;
    serde_json::to_string(&wallet).map_err(|e| error(e.to_string()))
}

fn hardware_request(obj: &Value) -> Result<(Vec<u8>, Vec<usize>), String> {
    let (wallet, network) = context(obj)?;
    validate(obj, &wallet, &network, false)?;
    let inputs = obj["inputs"].as_array().unwrap();
    let outputs = obj["outputs"].as_array().unwrap();
    let network_id = match network.as_str() {
        "mainnet" => 0,
        "testnet-10" => 1,
        _ => return Err("Unsupported KIP-22 network".into()),
    };
    let mut out = b"KSPT\x08\x00".to_vec();
    out.push(network_id);
    out.extend_from_slice(&[0, 0, inputs.len() as u8, outputs.len() as u8]);
    out.extend_from_slice(&[0; 38]);
    let mut signature_counts = Vec::with_capacity(inputs.len());
    let mut paths = Vec::new();
    for input in inputs {
        pskt::encode_input_kspt_v2_relay(&mut out, input)?;
        // Zero signatures, then the two-byte length and the 34-byte redeem script.
        signature_counts.push(out.len() - 37);
        let (chain, index) = path(input)?;
        paths.push(chain as u8 + 1);
        paths.extend_from_slice(&index.to_le_bytes());
    }
    let mut recipients = 0;
    for output in outputs {
        pskt::encode_output_kspt(&mut out, output)?;
        if output["proprietaries"]["kasSignerDerivation"].is_null() {
            recipients += 1;
            paths.extend_from_slice(&[0; 5]);
        } else {
            let (_, index) = path(output)?;
            paths.push(2);
            paths.extend_from_slice(&index.to_le_bytes());
        }
    }
    if !(1..=4).contains(&recipients) || outputs.len() - recipients > 4 {
        return Err("KIP-22 M5 supports up to four recipients and four change outputs".into());
    }
    out.extend_from_slice(&paths);
    Ok((out, signature_counts))
}

#[wasm_bindgen]
pub fn kip22_hardware_request(wire: &str) -> Result<String, JsValue> {
    let obj = crate::vault_policy::decode(wire).map_err(error)?;
    hardware_request(&obj).map(|(bytes, _)| hex::encode(bytes)).map_err(error)
}

fn merge_hardware_signature(wire: &str, signed: &str) -> Result<String, String> {
    let mut obj = crate::vault_policy::decode(wire)?;
    let (mut expected, offsets) = hardware_request(&obj)?;
    let returned = hex::decode(signed).map_err(|_| "Invalid KIP-22 M5 response")?;
    const SIGNATURE_RECORD_BYTES: usize = 66;
    if returned.len() != expected.len() + offsets.len() * SIGNATURE_RECORD_BYTES {
        return Err("Invalid KIP-22 M5 response length".into());
    }
    expected[5] = 1;
    for (index, unsigned_offset) in offsets.into_iter().enumerate() {
        let offset = unsigned_offset + index * SIGNATURE_RECORD_BYTES;
        if returned[offset..offset + 3] != [1, 0, 1] {
            return Err("Invalid KIP-22 M5 signature record".into());
        }
        let record = &returned[offset..offset + 1 + SIGNATURE_RECORD_BYTES];
        expected.splice(offset..offset + 1, record.iter().copied());
        let input = &mut obj["inputs"][index];
        let redeem = hex::decode(input["redeemScript"].as_str().unwrap()).map_err(|_| "Invalid redeem")?;
        let key = hex::encode([&[2], &redeem[1..33]].concat());
        input["partialSigs"] = json!({key: {"schnorr": hex::encode(&record[3..])}});
    }
    if returned != expected { return Err("M5 changed the reviewed KIP-22 transaction".into()); }
    let signed = encode(obj)?;
    verify(&signed)?;
    Ok(signed)
}

#[wasm_bindgen]
pub fn kip22_merge_hardware(wire: &str, signed: &str) -> Result<String, JsValue> {
    merge_hardware_signature(wire, signed).map_err(error)
}

#[wasm_bindgen]
pub fn kip22_hot_wallet(mnemonic: Option<String>) -> Result<String, JsValue> {
    let imported = match mnemonic {
        Some(s) => crate::testnet_hot_wallet::import_for_purpose(&s, 22),
        None => crate::testnet_hot_wallet::generate_for_purpose(22),
    }
    .map_err(error)?;
    let empty = WalletData {
        receive_addresses: vec![],
        change_addresses: vec![],
        ..imported.wallet
    };
    let wallet = extend(&empty, 20, 20, "testnet-10").map_err(error)?;
    Ok(json!({"mnemonic":imported.mnemonic,"wallet":wallet,"addressFormat":"kip22"}).to_string())
}
#[wasm_bindgen]
pub fn kip22_extend_addresses(
    wallet: &str,
    receive: u32,
    change: u32,
    network: &str,
) -> Result<String, JsValue> {
    serde_json::to_string(
        &extend(&parse(wallet).map_err(error)?, receive, change, network).map_err(error)?,
    )
    .map_err(|e| error(e.to_string()))
}
#[wasm_bindgen]
pub fn kip22_prepare(wire: &str, wallet: &str, network: &str) -> Result<String, JsValue> {
    prepare(wire, &parse(wallet).map_err(error)?, network).map_err(error)
}
#[wasm_bindgen]
pub fn kip22_sign(wire: &str, mnemonic: &str) -> Result<String, JsValue> {
    sign(wire, mnemonic).map_err(error)
}
#[wasm_bindgen]
pub fn kip22_verify(wire: &str) -> Result<bool, JsValue> {
    verify(wire).map_err(error)?;
    Ok(true)
}
#[wasm_bindgen]
pub async fn kip22_broadcast(wire: &str, url: &str, expected_network: &str) -> Result<String, JsValue> {
    verify(wire).map_err(error)?;
    let obj = crate::vault_policy::decode(wire).map_err(error)?;
    let (wallet, network) = context(&obj).map_err(error)?;
    if network != expected_network {
        return Err(error("KIP-22 transaction and selected node network differ".into()));
    }
    if network == "mainnet" {
        let mut unsigned = obj.clone();
        for input in unsigned["inputs"].as_array_mut().unwrap() {
            input["partialSigs"] = json!({});
        }
        hardware_request(&unsigned).map_err(error)?;
    }
    rpc::assert_tangem_network(url, &network).await.map_err(error)?;
    let live = rpc::fetch_all_utxos(url, &wallet).await.map_err(error)?;
    for v in obj["inputs"].as_array().unwrap() {
        let (_, script) = pskt::parse_spk_hex(v["utxoEntry"]["scriptPublicKey"].as_str().unwrap())
            .map_err(error)?;
        if !live.iter().any(|u| {
            u.tx_id
                .eq_ignore_ascii_case(v["previousOutpoint"]["transactionId"].as_str().unwrap())
                && u.index as u64 == v["previousOutpoint"]["index"].as_u64().unwrap()
                && u.amount == v["utxoEntry"]["amount"].as_u64().unwrap()
                && u.script_public_key == script
                && u.covenant_id.is_none()
        }) {
            return Err(error("A reviewed input is no longer available".into()));
        }
    }
    pskt::finalize_and_broadcast(wire, url).await.map_err(error)
}
#[wasm_bindgen]
pub fn kip22_utxo_subscribe_request(address: &str, request_id: u64) -> Result<Vec<u8>, JsValue> {
    if address::decode_address(address).map_err(error)?.0 != 8 {
        return Err(error("Expected a P2SH address".into()));
    }
    let mut scope = vec![1, 0, 4];
    scope.extend(1u32.to_le_bytes());
    rpc::borsh_write_address_pub(&mut scope, address).map_err(|e| error(e.to_string()))?;
    Ok(rpc::build_request_pub(request_id, 3, &scope))
}

#[wasm_bindgen]
pub fn kip22_finalize(wire: &str) -> Result<String, JsValue> {
    verify(wire).map_err(error)?;
    pskt::finalized_history_body(wire).map_err(error)
}

#[cfg(any(test, feature = "protected-vault-verification"))]
pub fn test_fixture(mode: &str, send_max: bool) -> Result<(String, WalletData), String> {
    let imported=crate::testnet_hot_wallet::import_for_purpose("abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",22)?;
    let wallet = extend(
        &WalletData {
            receive_addresses: vec![],
            change_addresses: vec![],
            ..imported.wallet
        },
        4,
        6,
        "testnet-10",
    )?;
    let inputs = [(0, 1), (1, 2)]
        .iter()
        .enumerate()
        .map(|(i, (chain, index))| rpc::UtxoEntry {
            tx_id: hex::encode([i as u8 + 1; 32]),
            index: 0,
            amount: 1_000_000_000,
            script_public_key: address::address_to_script_pubkey(if *chain == 0 {
                &wallet.receive_addresses[*index]
            } else {
                &wallet.change_addresses[*index]
            })
            .unwrap(),
            block_daa_score: 1,
            covenant_id: None,
            derivation_chain: Some(if *chain == 0 { "receive" } else { "change" }.into()),
            derivation_index: Some(*index as u32),
        })
        .collect();
    let recipients = vec![crate::kspt::ExplicitRecipient {
        address: address::encode_p2pk_address(&[99; 32], "kaspatest"),
        amount_sompi: 100_000_000,
    }];
    let amounts = if send_max {
        vec![]
    } else {
        match mode {
            "privacyFocused" => vec![949_500_000, 949_500_000],
            "decoy" => vec![100_000_000, 599_666_666, 599_666_666, 599_666_668],
            _ => vec![1_899_000_000],
        }
    };
    let changes = amounts
        .into_iter()
        .enumerate()
        .map(|(i, amount_sompi)| crate::kspt::ExplicitChangeOutput {
            address: wallet.change_addresses[i].clone(),
            amount_sompi,
        })
        .collect();
    let mut future = std::pin::pin!(crate::kspt::create_send_pskb_with_utxos(
        &wallet, mode, recipients, 1_000_000, 100.0, send_max, changes, inputs
    ));
    let wire = match std::future::Future::poll(
        future.as_mut(),
        &mut std::task::Context::from_waker(std::task::Waker::noop()),
    ) {
        std::task::Poll::Ready(v) => v?,
        _ => return Err("Offline KIP-22 builder yielded".into()),
    };
    Ok((prepare(&wire, &wallet, "testnet-10")?, wallet.clone()))
}
#[cfg(test)]
mod tests {
    use super::*;
    const WORDS:&str="abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    #[test]
    fn all_payment_modes_sign_and_finalize() {
        for (mode, max) in [
            ("standard", false),
            ("privacyFocused", false),
            ("decoy", false),
            ("standard", true),
        ] {
            let (wire, _) = test_fixture(mode, max).unwrap();
            let signed = sign(&wire, WORDS).unwrap();
            verify(&signed).unwrap();
            crate::pskt::verify_standard_p2pk_signatures(&signed).unwrap();
            let body: Value =
                serde_json::from_str(&pskt::finalized_history_body(&signed).unwrap()).unwrap();
            assert!(
                pskt::parse_summary(&signed, "kaspatest")
                    .unwrap()
                    .finalize_ready
            );
            for input in body["body"]["inputs"].as_array().unwrap() {
                assert_eq!(input["signatureScript"].as_str().unwrap().len(), 202);
            }
        }
    }
    #[test]
    fn purpose_and_change_paths_are_separate() {
        let standard = crate::testnet_hot_wallet::import(WORDS).unwrap();
        let (wire, wallet) = test_fixture("standard", false).unwrap();
        assert_ne!(wallet.kpub, standard.wallet.kpub);
        let account = ExtPubKey::from_kpub(&wallet.kpub).unwrap();
        for (branch, pool) in [
            (0, &wallet.receive_addresses),
            (1, &wallet.change_addresses),
        ] {
            for (i, a) in pool.iter().enumerate() {
                let secret =
                    crate::testnet_hot_wallet::private_key_for_purpose(WORDS, branch, i as u32, 22)
                        .unwrap();
                let public = k256::SecretKey::from_slice(&secret)
                    .unwrap()
                    .public_key()
                    .to_sec1_bytes();
                let script = redeem(&account, branch, i as u32).unwrap();
                assert_eq!(&script[1..33], &public[1..33]);
                assert_eq!(
                    address::address_to_script_pubkey(a).unwrap(),
                    crate::kspt::protected_vault_p2sh_script(&script)
                );
            }
        }
        let signed = sign(&wire, WORDS).unwrap();
        let mut obj = crate::vault_policy::decode(&signed).unwrap();
        obj["outputs"][0]["amount"] = json!(100_000_001);
        assert!(verify(&encode(obj).unwrap()).is_err());
        assert!(sign(
            &wire,
            "legal winner thank year wave sausage worth useful legal winner thank yellow"
        )
        .is_err());
    }
    #[test]
    fn invalid_origins_paths_and_scripts_fail_closed() {
        let (wire, _) = test_fixture("standard", false).unwrap();
        for kind in 0..10 {
            let mut obj = crate::vault_policy::decode(&wire).unwrap();
            match kind {
                0 => obj["global"]["proprietaries"]["kip22"]["network"] = json!("mainnet"),
                1 => {
                    obj["global"]["proprietaries"]["kip22"]["accountPath"] =
                        json!("m/44'/111111'/0'")
                }
                2 => obj["inputs"][0]["proprietaries"]["kasSignerDerivation"]["index"] = json!(2),
                3 => obj["inputs"][0]["redeemScript"] = json!("00".repeat(34)),
                4 => {
                    obj["inputs"][1]["previousOutpoint"] =
                        obj["inputs"][0]["previousOutpoint"].clone()
                }
                5 => obj["inputs"][0]["utxoEntry"]["covenantId"] = json!("00".repeat(32)),
                6 => obj["inputs"][0]["sighashType"] = json!(2),
                7 => {
                    obj["inputs"][0]["proprietaries"]["kasSignerDerivation"]["index"] =
                        json!(0x80000000u32)
                }
                8 => obj["inputs"][0]["partialSigs"] = json!({"bad":{"schnorr":"00".repeat(64)}}),
                _ => obj["global"]["txVersion"] = json!(1),
            }
            assert!(
                sign(&encode(obj).unwrap(), WORDS).is_err(),
                "mutation {kind}"
            );
        }
    }
}
