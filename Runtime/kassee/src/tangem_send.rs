//! Ordinary ECDSA payments from Tangem accounts. Isolated from M5/hot-wallet signing.
use crate::{
    address,
    bip32::{ExtPubKey, WalletData},
    pskt,
    rpc::{self, ConsensusInput, ConsensusOutput, SighashOutput, UtxoEntry},
};
use k256::{
    ecdsa::{signature::hazmat::PrehashVerifier, Signature, VerifyingKey},
    elliptic_curve::sec1::ToEncodedPoint,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use wasm_bindgen::prelude::*;
const MAX_TOTAL: u64 = 9_007_199_254_740_991;
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SigningPath {
    pub chain: u32,
    pub index: u32,
    pub public_key: String,
    pub hash: String,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Output {
    pub amount: u64,
    pub script_public_key: Vec<u8>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub network: String,
    pub wire: String,
    pub wallet: WalletData,
    pub inputs: Vec<UtxoEntry>,
    pub outputs: Vec<Output>,
    pub paths: Vec<SigningPath>,
    pub fee: u64,
    pub transaction_id: String,
}
fn number(v: &Value, name: &str) -> Result<u64, String> {
    v.as_u64().ok_or_else(|| format!("Invalid {name}"))
}
fn id(s: &str) -> Result<[u8; 32], String> {
    hex::decode(s)
        .map_err(|_| "Invalid transaction ID")?
        .try_into()
        .map_err(|_| "Invalid transaction ID length".into())
}
fn derive(account: &ExtPubKey, chain: u32, index: u32) -> Result<[u8; 33], String> {
    if chain > 1 || index >= 10000 {
        return Err("Invalid Tangem derivation path".into());
    }
    account
        .derive_child(chain)?
        .derive_child(index)?
        .key
        .to_encoded_point(true)
        .as_bytes()
        .try_into()
        .map_err(|_| "Invalid compressed key".into())
}
fn script(key: &[u8; 33]) -> Vec<u8> {
    [vec![0x21], key.to_vec(), vec![0xab]].concat()
}
fn path(value: &Value) -> Result<(u32, u32), String> {
    let hint = &value["proprietaries"]["kasSignerDerivation"];
    let chain = match hint["chain"].as_str() {
        Some("receive") => 0,
        Some("change") => 1,
        _ => return Err("Missing Tangem derivation chain".into()),
    };
    let index = number(&hint["index"], "derivation index")?;
    if index >= 10000 {
        return Err("Invalid Tangem derivation index".into());
    }
    Ok((chain, index as u32))
}
fn no_extra_input(v: &Value) -> bool {
    v["redeemScript"].is_null()
        && v["finalScriptSig"].is_null()
        && v["minTime"].is_null()
        && v["partialSigs"].as_object().is_some_and(|s| s.is_empty())
        && v["utxoEntry"]["covenantId"].is_null()
        && v["proprietaries"]
            .as_object()
            .is_some_and(|p| p.keys().all(|k| k == "kasSignerDerivation"))
}
fn body(inputs: &[UtxoEntry], outputs: &[Output], signatures: Option<&[String]>) -> Value {
    json!({"version":0,"lockTime":0,"subnetworkId":"00".repeat(20),"gas":0,"payload":"",
        "inputs":inputs.iter().enumerate().map(|(n,i)|json!({"previousOutpoint":{"transactionId":i.tx_id,"index":i.index},"sequence":0,
            "signatureScript":signatures.map(|s|format!("41{}01",s[n])).unwrap_or_default(),"sigOpCount":1})).collect::<Vec<_>>(),
        "outputs":outputs.iter().map(|o|json!({"amount":o.amount,"scriptPublicKey":{"version":0,"scriptPublicKey":hex::encode(&o.script_public_key)}})).collect::<Vec<_>>()})
}
fn account_network(wallet: &WalletData) -> Result<(&'static str, &'static str), String> {
    if wallet.kpub.starts_with("ktub") {
        Ok(("testnet-10", "kaspatest"))
    } else if wallet.kpub.starts_with("kpub") {
        Ok(("mainnet", "kaspa"))
    } else {
        Err("Expected a canonical Tangem public account".into())
    }
}
pub fn prepare(wire: &str, wallet: WalletData) -> Result<Plan, String> {
    let (network, prefix) = account_network(&wallet)?;
    if wire.len() > 262144
        || wallet.receive_addresses.is_empty()
        || wallet.receive_addresses.len() > 10000
        || wallet.change_addresses.len() > 10000
        || wallet
            .receive_addresses
            .iter()
            .chain(&wallet.change_addresses)
            .any(|a| !a.starts_with(&format!("{prefix}:qy")))
    {
        return Err("Expected an ECDSA account on the selected Tangem network".into());
    }
    let account = ExtPubKey::from_kpub(&wallet.kpub)?;
    let obj = crate::vault_policy::decode(wire)?;
    let g = &obj["global"];
    if g["txVersion"] != json!(0)
        || g["fallbackLockTime"].as_u64().unwrap_or(0) != 0
        || g["gas"].as_u64().unwrap_or(0) != 0
        || g["txPayload"].as_str().is_some_and(|p| !p.is_empty())
        || !g["covenantBranch"].is_null()
        || g["subnetworkId"]
            .as_str()
            .is_some_and(|p| p != "00".repeat(20))
    {
        return Err("Tangem normal sends require an ordinary native transaction".into());
    }
    let ins = obj["inputs"]
        .as_array()
        .filter(|i| (1..=8).contains(&i.len()))
        .ok_or("Expected one to eight inputs")?;
    let outs = obj["outputs"]
        .as_array()
        .filter(|o| (1..=8).contains(&o.len()))
        .ok_or("Expected one to eight outputs")?;
    if number(&g["inputCount"], "input count")? != ins.len() as u64
        || number(&g["outputCount"], "output count")? != outs.len() as u64
    {
        return Err("Transaction counts do not match".into());
    }
    let mut inputs = Vec::new();
    let mut paths = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut total = 0u64;
    for v in ins {
        if !no_extra_input(v)
            || number(&v["sequence"], "sequence")? != 0
            || number(&v["sighashType"], "sighash type")? != 1
            || number(&v["sigOpCount"], "signature count")? != 1
        {
            return Err("Unsupported Tangem signing input".into());
        }
        let (chain, index) = path(v)?;
        let key = derive(&account, chain, index)?;
        let expected = script(&key);
        let pool = if chain == 0 {
            &wallet.receive_addresses
        } else {
            &wallet.change_addresses
        };
        if pool
            .get(index as usize)
            .map(|a| address::address_to_script_pubkey(a))
            .transpose()?
            .as_ref()
            != Some(&expected)
        {
            return Err("Input address does not match its account path".into());
        }
        let (version, spk) = pskt::parse_spk_hex(
            v["utxoEntry"]["scriptPublicKey"]
                .as_str()
                .ok_or("Missing input script")?,
        )?;
        if version != 0 || spk != expected {
            return Err("Input does not belong to the Tangem account".into());
        }
        let tx_id = v["previousOutpoint"]["transactionId"]
            .as_str()
            .ok_or("Missing outpoint")?
            .to_ascii_lowercase();
        let index_out = number(&v["previousOutpoint"]["index"], "outpoint index")?;
        if index_out > u32::MAX as u64 || !seen.insert((id(&tx_id)?, index_out)) {
            return Err("Invalid or duplicate outpoint".into());
        }
        let amount = number(&v["utxoEntry"]["amount"], "input amount")?;
        if amount == 0 {
            return Err("Empty input".into());
        }
        total = total
            .checked_add(amount)
            .filter(|v| *v <= MAX_TOTAL)
            .ok_or("Input total exceeds safe JSON range")?;
        inputs.push(UtxoEntry {
            tx_id,
            index: index_out as u32,
            amount,
            script_public_key: spk,
            block_daa_score: v["utxoEntry"]["blockDaaScore"].as_u64().unwrap_or(0),
            covenant_id: None,
            derivation_chain: Some(if chain == 0 { "receive" } else { "change" }.into()),
            derivation_index: Some(index),
        });
        paths.push(SigningPath {
            chain,
            index,
            public_key: hex::encode(key),
            hash: String::new(),
        });
    }
    let mut outputs = Vec::new();
    let mut output_total = 0u64;
    for v in outs {
        if !v["covenant"].is_null() || !v["redeemScript"].is_null() {
            return Err("Unsupported Tangem output".into());
        }
        let (version, spk) = pskt::parse_spk_hex(
            v["scriptPublicKey"]
                .as_str()
                .ok_or("Missing output script")?,
        )?;
        let standard = (spk.len() == 34 && spk[0] == 0x20 && spk[33] == 0xac)
            || (spk.len() == 35 && spk[0] == 0xaa && spk[1] == 0x20 && spk[34] == 0x87)
            || (spk.len() == 35
                && spk[0] == 0x21
                && spk[34] == 0xab
                && k256::PublicKey::from_sec1_bytes(&spk[1..34]).is_ok());
        if version != 0 || !standard {
            return Err("Unsupported destination script".into());
        }
        if !v["proprietaries"]["kasSignerDerivation"].is_null() {
            let (chain, index) = path(v)?;
            if chain != 1 || spk != script(&derive(&account, chain, index)?) {
                return Err("Change does not belong to this account".into());
            }
        }
        let amount = number(&v["amount"], "output amount")?;
        if amount < 66900 {
            return Err("Output is below the dust limit".into());
        }
        output_total = output_total
            .checked_add(amount)
            .ok_or("Output total overflow")?;
        outputs.push(Output {
            amount,
            script_public_key: spk,
        });
    }
    let fee = total
        .checked_sub(output_total)
        .ok_or("Outputs exceed inputs")?;
    let compute = 94
        + 1118 * inputs.len() as u64
        + outputs
            .iter()
            .map(|o| {
                18 + o.script_public_key.len() as u64 + 10 * (2 + o.script_public_key.len() as u64)
            })
            .sum::<u64>();
    let storage = crate::kspt::storage_mass_estimate(
        &inputs.iter().map(|i| (i.amount, 1)).collect::<Vec<_>>(),
        &outputs.iter().map(|o| (o.amount, 1)).collect::<Vec<_>>(),
    );
    if compute.max(storage) > 100000 || fee < compute * 100 {
        return Err("Transaction exceeds mass limits or minimum relay fee is not met".into());
    }
    let ids = inputs
        .iter()
        .map(|i| id(&i.tx_id))
        .collect::<Result<Vec<_>, _>>()?;
    let refs = inputs
        .iter()
        .enumerate()
        .map(|(n, i)| (&ids[n], i.index, 0u64, 1u8))
        .collect::<Vec<_>>();
    let sighash_outputs = outputs
        .iter()
        .map(|o| SighashOutput {
            value: o.amount,
            spk_version: 0,
            spk_script: o.script_public_key.clone(),
            covenant: None,
        })
        .collect::<Vec<_>>();
    let tag = Sha256::digest(b"TransactionSigningHashECDSA");
    for (n, p) in paths.iter_mut().enumerate() {
        let h = rpc::compute_sighash_all(
            0,
            &refs,
            n,
            0,
            &inputs[n].script_public_key,
            inputs[n].amount,
            &sighash_outputs,
            0,
            &[],
            &[0; 20],
            0,
        );
        p.hash = hex::encode(Sha256::digest([tag.as_slice(), h.as_slice()].concat()));
    }
    let transaction_id = hex::encode(crate::vault_discovery::transaction_id(&body(
        &inputs, &outputs, None,
    ))?);
    Ok(Plan {
        network: network.into(),
        wire: wire.into(),
        wallet,
        inputs,
        outputs,
        paths,
        fee,
        transaction_id,
    })
}
fn validate(plan: &Plan) -> Result<(), String> {
    let rebuilt = prepare(&plan.wire, plan.wallet.clone())?;
    if serde_json::to_value(plan).map_err(|e| e.to_string())?
        != serde_json::to_value(rebuilt).map_err(|e| e.to_string())?
    {
        return Err("Tangem transaction plan changed".into());
    }
    Ok(())
}
pub fn verify(plan: &Plan, signatures: &[String]) -> Result<(), String> {
    validate(plan)?;
    if signatures.len() != plan.paths.len() {
        return Err("Signature count mismatch".into());
    }
    for (p, s) in plan.paths.iter().zip(signatures) {
        let sig = Signature::from_slice(&hex::decode(s).map_err(|_| "Invalid signature")?)
            .map_err(|_| "Invalid ECDSA signature")?;
        if sig.normalize_s().is_some() {
            return Err("Noncanonical ECDSA signature".into());
        }
        let key =
            VerifyingKey::from_sec1_bytes(&hex::decode(&p.public_key).map_err(|_| "Invalid key")?)
                .map_err(|_| "Invalid key")?;
        key.verify_prehash(&hex::decode(&p.hash).map_err(|_| "Invalid hash")?, &sig)
            .map_err(|_| "Tangem signature verification failed")?;
    }
    Ok(())
}
pub fn finalize(plan: &Plan, signatures: &[String]) -> Result<Value, String> {
    verify(plan, signatures)?;
    Ok(
        json!({"transaction_id":plan.transaction_id,"body":body(&plan.inputs,&plan.outputs,Some(signatures))}),
    )
}
async fn check_live(plan: &Plan, url: &str) -> Result<(), String> {
    validate(plan)?;
    rpc::assert_tangem_network(url, &plan.network).await?;
    let mut addresses = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for p in &plan.paths {
        if seen.insert(&p.public_key) {
            let key: [u8; 33] = hex::decode(&p.public_key)
                .map_err(|_| "Invalid key")?
                .try_into()
                .map_err(|_| "Invalid key")?;
            addresses.push(address::encode_ecdsa_address(
                &key,
                account_network(&plan.wallet)?.1,
            ));
        }
    }
    let current = rpc::fetch_tangem_send_utxos(url, &addresses).await?;
    for i in &plan.inputs {
        if !current.iter().any(|u| {
            u.tx_id.eq_ignore_ascii_case(&i.tx_id)
                && u.index == i.index
                && u.amount == i.amount
                && u.script_public_key == i.script_public_key
                && u.covenant_id.is_none()
        }) {
            return Err("A reviewed input is no longer unspent. Refresh and review again.".into());
        }
    }
    Ok(())
}
fn parse<T: for<'a> Deserialize<'a>>(text: &str) -> Result<T, JsValue> {
    if text.len() > 524288 {
        return Err(JsValue::from_str("Tangem payload too large"));
    }
    serde_json::from_str(text).map_err(|e| JsValue::from_str(&e.to_string()))
}
fn err(e: String) -> JsValue {
    JsValue::from_str(&e)
}
#[wasm_bindgen]
pub fn tangem_send_prepare(wire: &str, wallet_json: &str) -> Result<String, JsValue> {
    serde_json::to_string(&prepare(wire, parse(wallet_json)?).map_err(err)?)
        .map_err(|e| err(e.to_string()))
}
#[wasm_bindgen]
pub fn tangem_send_verify(plan: &str, signatures: &str) -> Result<bool, JsValue> {
    verify(&parse(plan)?, &parse::<Vec<String>>(signatures)?).map_err(err)?;
    Ok(true)
}
#[wasm_bindgen]
pub fn tangem_send_finalize(plan: &str, signatures: &str) -> Result<String, JsValue> {
    Ok(finalize(&parse(plan)?, &parse::<Vec<String>>(signatures)?)
        .map_err(err)?
        .to_string())
}
#[wasm_bindgen]
pub async fn tangem_send_check(plan: &str, url: &str) -> Result<String, JsValue> {
    let plan: Plan = parse(plan)?;
    check_live(&plan, url).await.map_err(err)?;
    Ok(hex::encode(rpc::get_sink_hash(url).await.map_err(err)?))
}
#[wasm_bindgen]
pub async fn tangem_send_status(plan: &str, anchor: &str, url: &str) -> Result<bool, JsValue> {
    let plan: Plan = parse(plan)?;
    validate(&plan).map_err(err)?;
    rpc::assert_tangem_network(url, &plan.network)
        .await
        .map_err(err)?;
    let anchor = id(anchor).map_err(err)?;
    let transaction_id = id(&plan.transaction_id).map_err(err)?;
    rpc::transaction_is_accepted(url, anchor, transaction_id)
        .await
        .map_err(err)
}
#[wasm_bindgen]
pub async fn tangem_send_broadcast(
    plan: &str,
    signatures: &str,
    url: &str,
) -> Result<String, JsValue> {
    let p: Plan = parse(plan)?;
    let signatures: Vec<String> = parse(signatures)?;
    verify(&p, &signatures).map_err(err)?;
    check_live(&p, url).await.map_err(err)?;
    let inputs = p
        .inputs
        .iter()
        .zip(&signatures)
        .map(|(i, s)| {
            Ok(ConsensusInput {
                prev_tx_id: id(&i.tx_id)?,
                prev_index: i.index,
                sig_script: [
                    vec![0x41],
                    hex::decode(s).map_err(|_| "Invalid signature")?,
                    vec![1],
                ]
                .concat(),
                sequence: 0,
                sig_op_count: 1,
            })
        })
        .collect::<Result<Vec<_>, String>>()
        .map_err(err)?;
    let outputs = p
        .outputs
        .iter()
        .map(|o| ConsensusOutput {
            value: o.amount,
            spk_version: 0,
            spk_script: o.script_public_key.clone(),
            covenant: None,
        })
        .collect::<Vec<_>>();
    let id = rpc::submit_consensus_tx(url, 0, &inputs, &outputs, 0, &[0; 20], 0, &[])
        .await
        .map_err(err)?;
    if id != p.transaction_id {
        return Err(err("Submission response differs from reviewed transaction ID. Check status before retrying.".into()));
    }
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use k256::ecdsa::{signature::hazmat::PrehashSigner, SigningKey};
    const WORDS:&str="abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    fn run<F: std::future::Future>(future: F) -> F::Output {
        let mut future = std::pin::pin!(future);
        match future
            .as_mut()
            .poll(&mut std::task::Context::from_waker(std::task::Waker::noop()))
        {
            std::task::Poll::Ready(v) => v,
            _ => panic!("offline builder unexpectedly yielded"),
        }
    }
    fn fixture(mode: &str, send_max: bool) -> (Plan, Vec<String>) {
        let mut wallet = crate::testnet_hot_wallet::import(WORDS).unwrap().wallet;
        let account = ExtPubKey::from_kpub(&wallet.kpub).unwrap();
        wallet.receive_addresses = (0..4)
            .map(|i| address::encode_ecdsa_address(&derive(&account, 0, i).unwrap(), "kaspatest"))
            .collect();
        wallet.change_addresses = (0..4)
            .map(|i| address::encode_ecdsa_address(&derive(&account, 1, i).unwrap(), "kaspatest"))
            .collect();
        let inputs = [(0, 1), (1, 2)]
            .iter()
            .enumerate()
            .map(|(n, (chain, index))| UtxoEntry {
                tx_id: hex::encode([n as u8 + 1; 32]),
                index: 0,
                amount: 1_000_000_000,
                script_public_key: script(&derive(&account, *chain, *index).unwrap()),
                block_daa_score: 1,
                covenant_id: None,
                derivation_chain: Some(if *chain == 0 { "receive" } else { "change" }.into()),
                derivation_index: Some(*index),
            })
            .collect::<Vec<_>>();
        let recipients = vec![crate::kspt::ExplicitRecipient {
            address: address::encode_p2pk_address(&[99; 32], "kaspatest"),
            amount_sompi: 100_000_000,
        }];
        let changes = if send_max {
            vec![]
        } else {
            let count = match mode {
                "privacyFocused" => 2,
                "decoy" => 4,
                _ => 1,
            };
            let initial = wallet
                .change_addresses
                .iter()
                .take(count)
                .map(|a| crate::kspt::ExplicitChangeOutput {
                    address: a.clone(),
                    amount_sompi: if mode == "decoy" { 0 } else { 100_000_000 },
                })
                .collect::<Vec<_>>();
            let fees = crate::kspt::plan_explicit_change_fee(
                &wallet,
                mode,
                recipients.clone(),
                0,
                150.0,
                initial.clone(),
                &inputs,
            )
            .unwrap();
            initial
                .into_iter()
                .zip(fees.amounts_sompi)
                .map(|(mut c, a)| {
                    c.amount_sompi = a;
                    c
                })
                .collect()
        };
        let wire = run(crate::kspt::create_send_pskb_with_utxos(
            &wallet, mode, recipients, 0, 150.0, send_max, changes, inputs,
        ))
        .unwrap();
        let plan = prepare(&wire, wallet).unwrap();
        let signatures = plan
            .paths
            .iter()
            .map(|p| {
                let secret =
                    crate::testnet_hot_wallet::private_key_for(WORDS, p.chain, p.index).unwrap();
                let key = SigningKey::from_slice(&secret).unwrap();
                let signature: Signature =
                    key.sign_prehash(&hex::decode(&p.hash).unwrap()).unwrap();
                hex::encode(signature.to_bytes())
            })
            .collect();
        (plan, signatures)
    }
    #[test]
    fn normal_send_receive_and_change_inputs_verify() {
        let (p, s) = fixture("standard", false);
        verify(&p, &s).unwrap();
        assert_eq!(
            p.paths.iter().map(|p| p.chain).collect::<Vec<_>>(),
            vec![0, 1]
        );
        if let Ok(path) = std::env::var("KASSIGNER_TANGEM_SEND_FIXTURE") {
            std::fs::write(
                path,
                serde_json::to_vec(
                    &json!({"plan":p,"signatures":s,"finalized":finalize(&p,&s).unwrap()}),
                )
                .unwrap(),
            )
            .unwrap();
        }
    }
    #[test]
    fn send_max_and_multiple_change_modes_verify() {
        for (mode, max) in [
            ("standard", true),
            ("privacyFocused", false),
            ("decoy", false),
        ] {
            let (p, s) = fixture(mode, max);
            verify(&p, &s).unwrap();
        }
    }
    #[test]
    fn tampering_and_reordered_signatures_fail() {
        let (p, mut s) = fixture("standard", false);
        s.swap(0, 1);
        assert!(verify(&p, &s).is_err());
        for field in ["network", "fee", "transaction_id", "paths", "outputs"] {
            let (p, s) = fixture("standard", false);
            let mut v = serde_json::to_value(&p).unwrap();
            match field {
                "fee" => v[field] = json!(1),
                "paths" => v[field][0]["index"] = json!(0),
                "outputs" => v[field][0]["amount"] = json!(100_000_001),
                _ => v[field] = json!("mainnet"),
            }
            assert!(verify(&serde_json::from_value(v).unwrap(), &s).is_err());
        }
    }
    #[test]
    fn four_destinations_and_repeated_key_inputs_verify() {
        let (p, _) = fixture("standard", false);
        let mut inputs = p.inputs.clone();
        inputs[1].script_public_key = inputs[0].script_public_key.clone();
        inputs[1].derivation_chain = inputs[0].derivation_chain.clone();
        inputs[1].derivation_index = inputs[0].derivation_index;
        let recipients = (0..4)
            .map(|i| crate::kspt::ExplicitRecipient {
                address: address::encode_p2pk_address(&[90 + i; 32], "kaspatest"),
                amount_sompi: 100_000_000,
            })
            .collect::<Vec<_>>();
        let changes = vec![crate::kspt::ExplicitChangeOutput {
            address: p.wallet.change_addresses[0].clone(),
            amount_sompi: 100_000_000,
        }];
        let fee = crate::kspt::plan_explicit_change_fee(
            &p.wallet,
            "standard",
            recipients.clone(),
            0,
            150.0,
            changes.clone(),
            &inputs,
        )
        .unwrap();
        let changes = vec![crate::kspt::ExplicitChangeOutput {
            address: changes[0].address.clone(),
            amount_sompi: fee.amounts_sompi[0],
        }];
        let wire = run(crate::kspt::create_send_pskb_with_utxos(
            &p.wallet, "standard", recipients, 0, 150.0, false, changes, inputs,
        ))
        .unwrap();
        let plan = prepare(&wire, p.wallet).unwrap();
        assert_eq!(plan.outputs.len(), 5);
        let signatures = plan
            .paths
            .iter()
            .map(|p| {
                let key = SigningKey::from_slice(
                    &crate::testnet_hot_wallet::private_key_for(WORDS, p.chain, p.index).unwrap(),
                )
                .unwrap();
                let signature: Signature =
                    key.sign_prehash(&hex::decode(&p.hash).unwrap()).unwrap();
                hex::encode(signature.to_bytes())
            })
            .collect::<Vec<_>>();
        verify(&plan, &signatures).unwrap();
    }
    #[test]
    fn mainnet_and_testnet_wallets_keep_their_network_identity() {
        let (testnet, signatures) = fixture("standard", false);
        let mut payload = bs58::decode(&testnet.wallet.kpub)
            .with_check(None)
            .into_vec()
            .unwrap();
        payload[..4].copy_from_slice(&[0x03, 0x8f, 0x33, 0x2e]);
        let main_key = bs58::encode(payload).with_check().into_string();
        let empty = WalletData {
            kpub: main_key.clone(),
            receive_addresses: vec![],
            change_addresses: vec![],
            ..testnet.wallet.clone()
        };
        let wallet = extend_wallet(&empty, 4, 4).unwrap();
        assert!(wallet
            .receive_addresses
            .iter()
            .chain(&wallet.change_addresses)
            .all(|a| a.starts_with("kaspa:qy")));
        let mainnet = prepare(&testnet.wire, wallet).unwrap();
        assert_eq!(mainnet.network, "mainnet");
        verify(&mainnet, &signatures).unwrap();
        assert_eq!(mainnet.transaction_id, testnet.transaction_id); // Same scripts, independent of display prefix.
        let spoofed = WalletData {
            kpub: main_key,
            ..testnet.wallet.clone()
        };
        assert!(prepare(&testnet.wire, spoofed).is_err());
    }
    #[test]
    fn public_pool_expansion_preserves_both_branches() {
        let (p, _) = fixture("standard", false);
        let empty = WalletData {
            receive_addresses: vec![],
            change_addresses: vec![],
            ..p.wallet.clone()
        };
        let first = extend_wallet(&empty, 4, 4).unwrap();
        assert_eq!(first.receive_addresses, p.wallet.receive_addresses);
        assert_eq!(first.change_addresses, p.wallet.change_addresses);
        let expanded = extend_wallet(&first, 4, 3).unwrap();
        assert!(expanded
            .receive_addresses
            .starts_with(&first.receive_addresses));
        assert!(expanded
            .change_addresses
            .starts_with(&first.change_addresses));
        assert_eq!(expanded.receive_addresses.len(), 8);
        assert_eq!(expanded.change_addresses.len(), 7);
        assert!(extend_wallet(&first, 10000, 0).is_err());
    }
    #[test]
    fn spoofed_paths_duplicate_inputs_and_covenants_fail() {
        let (p, _) = fixture("standard", false);
        for kind in 0..4 {
            let mut obj = crate::vault_policy::decode(&p.wire).unwrap();
            match kind {
                0 => obj["inputs"][0]["proprietaries"]["kasSignerDerivation"]["index"] = json!(0),
                1 => {
                    obj["inputs"][1]["previousOutpoint"] =
                        obj["inputs"][0]["previousOutpoint"].clone()
                }
                2 => obj["inputs"][0]["utxoEntry"]["covenantId"] = json!("00".repeat(32)),
                _ => obj["global"]["txVersion"] = json!(1),
            }
            let body = serde_json::to_vec(&vec![obj]).unwrap();
            let wire = hex::encode([b"PSKB".as_slice(), hex::encode(body).as_bytes()].concat());
            assert!(prepare(&wire, p.wallet.clone()).is_err());
        }
    }
}

/// Scope uses Borsh's one-byte enum tag and the scope's direct Borsh fields.
/// Keep this separate from existing non-Tangem subscription encoders.
pub fn subscription_request(address: &str, request_id: u64) -> Result<Vec<u8>, String> {
    let mut scope = vec![1, 0, 4]; // Serializable<Scope> v1, UtxosChanged variant.
    scope.extend_from_slice(&1u32.to_le_bytes()); // Vec<Address>: one address.
    rpc::borsh_write_address_pub(&mut scope, address).map_err(|e| e.to_string())?;
    Ok(rpc::build_request_pub(request_id, 3, &scope))
}

#[wasm_bindgen]
pub fn tangem_utxo_subscribe_request(address: &str, request_id: u64) -> Result<Vec<u8>, JsValue> {
    subscription_request(address, request_id).map_err(err)
}

/// Extend public address pools in the web runtime, deriving each branch once.
pub fn extend_wallet(wallet: &WalletData, receive: u32, change: u32) -> Result<WalletData, String> {
    let (_, prefix) = account_network(wallet)?;
    let account = ExtPubKey::from_kpub(&wallet.kpub)?;
    let mut result = wallet.clone();
    for (branch, extra, addresses) in [
        (0, receive, &mut result.receive_addresses),
        (1, change, &mut result.change_addresses),
    ] {
        let end = addresses
            .len()
            .checked_add(extra as usize)
            .filter(|n| *n <= 10000)
            .ok_or("Address limit exceeded")?;
        let chain = account.derive_child(branch)?;
        for i in addresses.len()..end {
            let key: [u8; 33] = chain
                .derive_child(i as u32)?
                .key
                .to_encoded_point(true)
                .as_bytes()
                .try_into()
                .map_err(|_| "Invalid key")?;
            addresses.push(address::encode_ecdsa_address(&key, prefix));
        }
    }
    Ok(result)
}

#[wasm_bindgen]
pub fn tangem_extend_addresses(
    wallet_json: &str,
    receive: u32,
    change: u32,
) -> Result<String, JsValue> {
    serde_json::to_string(&extend_wallet(&parse(wallet_json)?, receive, change).map_err(err)?)
        .map_err(|e| err(e.to_string()))
}
