//! Isolated two-input ECDSA self-sweep experiment. Testnet 10 only.
use crate::rpc::{self, UtxoEntry, SighashOutput, ConsensusInput, ConsensusOutput};
use k256::ecdsa::{Signature, VerifyingKey, signature::hazmat::PrehashVerifier};
use serde::{Serialize, Deserialize};
use sha2::{Sha256, Digest};
use wasm_bindgen::prelude::*;

const MAX_TOTAL: u64 = 9_007_199_254_740_991; // Exact integer range across the JS bridge.
const MAX_FEE: u64 = 5_000_000;
const COMPUTE_MASS: u64 = 94 + 2 * 1118 + 18 + 35 + 10 * (2 + 35);

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Plan {
    pub network: String,
    pub public_keys: [String; 3],
    pub inputs: Vec<UtxoEntry>,
    pub fee_rate: f64,
    pub fee: u64,
    pub output_amount: u64,
    pub destination: String,
    pub hashes: Vec<String>,
    pub transaction_id: String,
}

fn keys(values: &[String; 3]) -> Result<[[u8; 33]; 3], String> {
    let mut result = [[0; 33]; 3];
    for (i, value) in values.iter().enumerate() {
        result[i] = hex::decode(value).map_err(|_| "Invalid public key")?.try_into().map_err(|_| "Expected compressed public key")?;
        k256::PublicKey::from_sec1_bytes(&result[i]).map_err(|_| "Invalid public key point")?;
    }
    if result[0] == result[1] || result[0] == result[2] || result[1] == result[2] {
        return Err("Expected three distinct derived keys".into());
    }
    Ok(result)
}
fn script(key: &[u8; 33]) -> Vec<u8> {
    [vec![0x21], key.to_vec(), vec![0xab]].concat()
}
fn txid(input: &UtxoEntry) -> Result<[u8; 32], String> {
    hex::decode(&input.tx_id).map_err(|_| "Invalid transaction ID")?.try_into().map_err(|_| "Invalid transaction ID length".into())
}
fn check_input(input: &UtxoEntry, key: &[u8; 33]) -> Result<(), String> {
    txid(input)?;
    if input.amount == 0 || input.covenant_id.is_some() || input.script_public_key != script(key) {
        return Err("Input does not match the derived ECDSA address".into());
    }
    Ok(())
}

pub fn prepare(public_keys: [String; 3], inputs: Vec<UtxoEntry>, fee_rate: f64) -> Result<Plan, String> {
    if inputs.len() != 2 { return Err("Fund both derived addresses first".into()); }
    let points = keys(&public_keys)?;
    for (i, input) in inputs.iter().enumerate() { check_input(input, &points[i + 1])?; }
    if (txid(&inputs[0])?, inputs[0].index) == (txid(&inputs[1])?, inputs[1].index) {
        return Err("Duplicate input".into());
    }
    let total = inputs[0].amount.checked_add(inputs[1].amount).filter(|v| *v <= MAX_TOTAL).ok_or("Test input total exceeds the safe JSON amount range")?;
    if !fee_rate.is_finite() || !(0.0..=100_000.0).contains(&fee_rate) { return Err("Invalid fee estimate".into()); }
    let fee = (COMPUTE_MASS as f64 * fee_rate.max(100.0)).ceil() as u64;
    if fee > MAX_FEE { return Err("Estimated fee exceeds the experiment limit of 0.05 test KAS".into()); }
    let output_amount = total.checked_sub(fee).filter(|v| *v >= 66_900).ok_or("Inputs cannot cover the fee and minimum output")?;
    let storage = crate::kspt::storage_mass_estimate(&[(inputs[0].amount, 1), (inputs[1].amount, 1)], &[(output_amount, 1)]);
    if storage > COMPUTE_MASS { return Err("Unexpected self-sweep storage mass".into()); }
    let ids = [txid(&inputs[0])?, txid(&inputs[1])?];
    let refs = [(&ids[0], inputs[0].index, 0, 1), (&ids[1], inputs[1].index, 0, 1)];
    let outputs = [SighashOutput { value: output_amount, spk_version: 0, spk_script: script(&points[0]), covenant: None }];
    let tag = Sha256::digest(b"TransactionSigningHashECDSA");
    let hashes = inputs.iter().enumerate().map(|(i, input)| {
        let schnorr = rpc::compute_sighash_all(0, &refs, i, 0, &input.script_public_key, input.amount, &outputs, 0, &[], &[0;20], 0);
        hex::encode(Sha256::digest([tag.as_slice(), schnorr.as_slice()].concat()))
    }).collect();
    let destination = crate::address::encode_ecdsa_address(&points[0], "kaspatest");
    let body = serde_json::json!({"version":0,"lockTime":0,"subnetworkId":"00".repeat(20),"gas":0,"payload":"",
        "inputs":inputs.iter().map(|i|serde_json::json!({"previousOutpoint":{"transactionId":i.tx_id,"index":i.index},"sequence":0})).collect::<Vec<_>>(),
        "outputs":[{"amount":output_amount,"scriptPublicKey":{"version":0,"scriptPublicKey":hex::encode(script(&points[0]))}}]});
    let transaction_id = hex::encode(crate::vault_discovery::transaction_id(&body)?);
    Ok(Plan { network: "testnet-10".into(), public_keys, inputs, fee_rate, fee, output_amount, destination, hashes, transaction_id })
}

fn validate(plan: &Plan) -> Result<(), String> {
    let rebuilt = prepare(plan.public_keys.clone(), plan.inputs.clone(), plan.fee_rate)?;
    if serde_json::to_value(plan).map_err(|e| e.to_string())? != serde_json::to_value(rebuilt).map_err(|e| e.to_string())? {
        return Err("Transaction review no longer matches its inputs, destination, fee, or hashes".into());
    }
    Ok(())
}

pub fn verify_signatures(plan: &Plan, signatures: &[String]) -> Result<(), String> {
    validate(plan)?;
    if signatures.len() != 2 { return Err("Expected two signatures".into()); }
    for i in 0..2 {
        let bytes = hex::decode(&signatures[i]).map_err(|_| "Invalid signature")?;
        let sig = Signature::from_slice(&bytes).map_err(|_| "Invalid compact ECDSA signature")?;
        if sig.normalize_s().is_some() { return Err("Non-canonical ECDSA signature".into()); }
        let key = VerifyingKey::from_sec1_bytes(&hex::decode(&plan.public_keys[i+1]).map_err(|_| "Invalid key")?).map_err(|_| "Invalid key")?;
        key.verify_prehash(&hex::decode(&plan.hashes[i]).map_err(|_| "Invalid digest")?, &sig).map_err(|_| "ECDSA signature verification failed")?;
    }
    Ok(())
}

fn parse<T: for<'a> Deserialize<'a>>(value: &str) -> Result<T, JsValue> {
    if value.len() > 32_768 { return Err(JsValue::from_str("Experiment payload is too large")); }
    serde_json::from_str(value).map_err(|e| JsValue::from_str(&e.to_string()))
}
fn js_error(value: String) -> JsValue { JsValue::from_str(&value) }

#[wasm_bindgen]
pub fn tangem_test_prepare(keys_json: &str, inputs_json: &str, rate: f64) -> Result<String, JsValue> {
    let plan = prepare(parse(keys_json)?, parse(inputs_json)?, rate).map_err(js_error)?;
    serde_json::to_string(&plan).map_err(|e| js_error(e.to_string()))
}

#[wasm_bindgen]
pub fn tangem_test_verify(plan_json: &str, signatures_json: &str) -> Result<bool, JsValue> {
    verify_signatures(&parse(plan_json)?, &parse::<Vec<String>>(signatures_json)?).map_err(js_error)?;
    Ok(true)
}

#[wasm_bindgen]
pub async fn tangem_test_scan(keys_json: &str, ws_url: &str) -> Result<String, JsValue> {
    rpc::assert_testnet10(ws_url).await.map_err(js_error)?;
    let points = keys(&parse(keys_json)?).map_err(js_error)?;
    let mut balances = Vec::new(); let mut counts = Vec::new(); let mut selected = Vec::new();
    for point in points.iter().skip(1) {
        let mut entries = rpc::fetch_tangem_test_utxos(ws_url, point).await.map_err(js_error)?;
        let mut balance = 0u64;
        for entry in &entries {
            check_input(entry, point).map_err(js_error)?;
            balance = balance.checked_add(entry.amount).ok_or_else(|| js_error("Balance overflow".into()))?;
        }
        if balance > 9_007_199_254_740_991 { return Err(js_error("Balance exceeds safe JSON range".into())); }
        entries.sort_by(|a,b| b.amount.cmp(&a.amount).then_with(|| (&a.tx_id,a.index).cmp(&(&b.tx_id,b.index))));
        balances.push(balance); counts.push(entries.len());
        if let Some(entry) = entries.first() { selected.push(entry.clone()); }
    }
    if counts.contains(&0) { selected.clear(); }
    let anchor = hex::encode(rpc::get_sink_hash(ws_url).await.map_err(js_error)?);
    let rate = rpc::get_fee_estimate(ws_url).await.map_err(js_error)?.normal_sompi_per_gram;
    Ok(serde_json::json!({"balances":balances,"counts":counts,"selected":selected,"rate":rate,"anchor":anchor}).to_string())
}

async fn check_live(plan: &Plan, ws_url: &str) -> Result<(), JsValue> {
    validate(plan).map_err(js_error)?;
    rpc::assert_testnet10(ws_url).await.map_err(js_error)?;
    let points = keys(&plan.public_keys).map_err(js_error)?;
    for (i, input) in plan.inputs.iter().enumerate() {
        let current = rpc::fetch_tangem_test_utxos(ws_url, &points[i+1]).await.map_err(js_error)?;
        if !current.iter().any(|u| u.tx_id.eq_ignore_ascii_case(&input.tx_id) && u.index == input.index && u.amount == input.amount && u.script_public_key == input.script_public_key && u.covenant_id.is_none()) {
            return Err(js_error("A reviewed input is no longer unspent. Refresh funds.".into()));
        }
    }
    Ok(())
}

#[wasm_bindgen]
pub async fn tangem_test_check_inputs(plan_json: &str, ws_url: &str) -> Result<bool, JsValue> {
    check_live(&parse(plan_json)?, ws_url).await?;
    Ok(true)
}

#[wasm_bindgen]
pub async fn tangem_test_broadcast(plan_json: &str, signatures_json: &str, ws_url: &str) -> Result<String, JsValue> {
    let plan: Plan = parse(plan_json)?;
    let signatures: Vec<String> = parse(signatures_json)?;
    verify_signatures(&plan, &signatures).map_err(js_error)?;
    check_live(&plan, ws_url).await?;
    let points = keys(&plan.public_keys).map_err(js_error)?;
    let inputs = plan.inputs.iter().zip(&signatures).map(|(input,sig)| {
        let mut witness = vec![0x41];
        witness.extend(hex::decode(sig).unwrap()); witness.push(1);
        Ok(ConsensusInput { prev_tx_id: txid(input)?, prev_index: input.index, sig_script: witness, sequence: 0, sig_op_count: 1 })
    }).collect::<Result<Vec<_>,String>>().map_err(js_error)?;
    let outputs = [ConsensusOutput { value: plan.output_amount, spk_version: 0, spk_script: script(&points[0]), covenant: None }];
    let id = rpc::submit_consensus_tx(ws_url, 0, &inputs, &outputs, 0, &[0;20], 0, &[]).await.map_err(js_error)?;
    if id != plan.transaction_id { return Err(js_error("Node response did not match the reviewed transaction ID. Check status before retrying.".into())); }
    Ok(id)
}

#[wasm_bindgen]
pub async fn tangem_test_status(plan_json: &str, anchor: &str, ws_url: &str) -> Result<bool, JsValue> {
    let plan: Plan = parse(plan_json)?;
    validate(&plan).map_err(js_error)?;
    rpc::assert_testnet10(ws_url).await.map_err(js_error)?;
    let anchor: [u8;32] = hex::decode(anchor).map_err(|_| js_error("Invalid status anchor".into()))?.try_into().map_err(|_| js_error("Invalid status anchor".into()))?;
    let id: [u8;32] = hex::decode(&plan.transaction_id).map_err(|_| js_error("Invalid transaction ID".into()))?.try_into().map_err(|_| js_error("Invalid transaction ID".into()))?;
    rpc::transaction_is_accepted(ws_url, anchor, id).await.map_err(js_error)
}

#[cfg(test)]
mod tests {
    use super::*;
    use k256::ecdsa::{SigningKey, signature::hazmat::PrehashSigner};
    fn fixture() -> Plan {
        let signing = [1u8,2,3].map(|n| SigningKey::from_slice(&[n;32]).unwrap());
        let keys = signing.each_ref().map(|k| hex::encode(k.verifying_key().to_encoded_point(true).as_bytes()));
        let inputs = (0..2).map(|i| UtxoEntry { tx_id: hex::encode([i as u8+1;32]), index: i as u32, amount: 100_000_000,
            script_public_key: script(&hex::decode(&keys[i+1]).unwrap().try_into().unwrap()), block_daa_score: 1, covenant_id: None, derivation_chain: None, derivation_index: None }).collect();
        prepare(keys, inputs, 100.0).unwrap()
    }
    fn signatures(p: &Plan) -> Vec<String> {
        p.hashes.iter().enumerate().map(|(i,h)| { let key=SigningKey::from_slice(&[i as u8+2;32]).unwrap(); let sig:Signature=key.sign_prehash(&hex::decode(h).unwrap()).unwrap(); hex::encode(sig.to_bytes()) }).collect()
    }
    #[test] fn two_path_signatures_verify() { let p=fixture(); assert!(verify_signatures(&p,&signatures(&p)).is_ok()); }
    #[test] fn swapped_signatures_rejected() { let p=fixture();let mut s=signatures(&p);s.swap(0,1);assert!(verify_signatures(&p,&s).is_err()); }
    #[test] fn changed_destination_fee_amount_or_hash_rejected() {
        for field in ["destination","fee","output_amount","hashes","network"] {
            let p=fixture();let sig=signatures(&p);let mut v=serde_json::to_value(&p).unwrap();
            match field { "fee"|"output_amount"=>v[field]=serde_json::json!(1), "hashes"=>v[field]=serde_json::json!(["00".repeat(32),"00".repeat(32)]), _=>v[field]=serde_json::json!("mainnet") }
            assert!(verify_signatures(&serde_json::from_value(v).unwrap(),&sig).is_err());
        }
    }
    #[test] fn wrong_script_duplicate_input_and_fee_cap_rejected() {
        let mut p=fixture();p.inputs[0].script_public_key[0]=0x20;assert!(prepare(p.public_keys.clone(),p.inputs.clone(),100.0).is_err());
        let mut p=fixture();p.inputs[1].tx_id=p.inputs[0].tx_id.clone();p.inputs[1].index=p.inputs[0].index;assert!(prepare(p.public_keys,p.inputs,100.0).is_err());
        let p=fixture();assert!(prepare(p.public_keys,p.inputs,100_000.0).is_err());
    }
}
