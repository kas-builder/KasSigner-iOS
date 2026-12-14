//! Vault transaction preflight. Mirrors production Rusty Kaspa 01b532e:
//! consensus/core/src/mass/{mod,units}.rs, config/params.rs, and
//! mining/src/mempool/check_transaction_standard.rs. This is sizing/policy,
//! not script execution, signature verification, or contextual maturity.
use serde::Serialize;
use serde_json::{json, Value};

#[derive(Debug, Serialize)]
pub struct VaultPolicy {
    pub serialized_size: u64,
    pub compute_mass: u64,
    pub transient_mass: u64,
    pub storage_mass: u64,
    pub minimum_relay_fee: u64,
    pub recommended_fee: u64,
    pub actual_fee: u64,
}

pub fn decode(wire_hex: &str) -> Result<Value, String> {
    let wire = hex::decode(wire_hex).map_err(|e| e.to_string())?;
    if wire.get(..4) != Some(b"PSKB") {
        return Err("Vault policy requires a PSKB".into());
    }
    let body = hex::decode(&wire[4..]).map_err(|e| e.to_string())?;
    let root: Value = serde_json::from_slice(&body).map_err(|e| e.to_string())?;
    let array = root.as_array().ok_or("PSKB must be an array")?;
    if array.len() != 1 {
        return Err("Vault policy requires one transaction".into());
    }
    Ok(array[0].clone())
}

pub fn applies(obj: &Value) -> bool {
    obj["global"]["proprietaries"]["vaultFunding"].as_bool() == Some(true)
        || obj["inputs"].as_array().is_some_and(|inputs| {
            inputs.iter().any(|input| {
                input["proprietaries"]["protectedVaultV2Path"].is_string()
                    || input["proprietaries"]["timeLockedClaim"].as_bool() == Some(true)
            })
        })
}

pub fn quote(wire_hex: &str, rate: f64) -> Result<VaultPolicy, String> {
    quote_object(&decode(wire_hex)?, rate)
}

pub fn validate(wire_hex: &str) -> Result<VaultPolicy, String> {
    let policy = quote(wire_hex, 100.0)?;
    if policy.actual_fee < policy.minimum_relay_fee {
        return Err(format!(
            "Fee too low. Minimum relay fee: {} sompi.",
            policy.minimum_relay_fee
        ));
    }
    Ok(policy)
}

pub fn quote_object(obj: &Value, rate: f64) -> Result<VaultPolicy, String> {
    if !rate.is_finite() || rate < 0.0 {
        return Err("Invalid vault fee rate".into());
    }
    let global = &obj["global"];
    if global["txVersion"].as_u64() != Some(1)
        || global["gas"].as_u64().unwrap_or(0) != 0
        || global["txPayload"].as_str().is_some_and(|s| !s.is_empty())
        || global["subnetworkId"]
            .as_str()
            .is_some_and(|s| !s.is_empty() && s != "00".repeat(20))
    {
        return Err("Vault policy requires a native version-1 transaction without payload".into());
    }
    let inputs = obj["inputs"].as_array().ok_or("Missing vault inputs")?;
    let outputs = obj["outputs"].as_array().ok_or("Missing vault outputs")?;
    if !(1..=8).contains(&inputs.len()) || !(1..=2).contains(&outputs.len()) {
        return Err("Unsupported vault input or output count".into());
    }
    let mut size = 94u64;
    let mut script_mass = 0u64;
    let mut total_in = 0u64;
    let mut cells_in = Vec::new();
    let mut outpoints = std::collections::HashSet::new();
    for original in inputs {
        let mut input = original.clone();
        let amount = input["utxoEntry"]["amount"]
            .as_u64()
            .filter(|n| *n > 0)
            .ok_or("Invalid vault input value")?;
        total_in = total_in
            .checked_add(amount)
            .ok_or("Vault input total overflow")?;
        let (version, spk) = crate::pskt::parse_spk_hex(
            input["utxoEntry"]["scriptPublicKey"]
                .as_str()
                .ok_or("Missing input script")?,
        )?;
        let p2pk = version == 0 && spk.len() == 34 && spk[0] == 0x20 && spk[33] == 0xac;
        let p2sh =
            version == 0 && spk.len() == 35 && spk[0] == 0xaa && spk[1] == 0x20 && spk[34] == 0x87;
        if !p2pk
            && !(p2sh
                && (input["proprietaries"]["protectedVaultV2Path"].is_string()
                    || input["proprietaries"]["timeLockedClaim"].as_bool() == Some(true)))
        {
            return Err("Unsupported vault input script".into());
        }
        if p2sh {
            let redeem = hex::decode(
                input["redeemScript"]
                    .as_str()
                    .ok_or("Missing vault redeem script")?,
            )
            .map_err(|e| e.to_string())?;
            if redeem.len() > 520 || crate::kspt::protected_vault_p2sh_script(&redeem) != spk {
                return Err("Vault redeem script does not match its input".into());
            }
        }
        if input["sigOpCount"].as_u64() != Some(1) || input["sighashType"].as_u64() != Some(1) {
            return Err("Unsupported vault compute budget or signature mode".into());
        }
        let partials = input["partialSigs"]
            .as_object()
            .ok_or("Missing signature map")?;
        if partials.is_empty() {
            // Size the actual finalizer's witness with a fixed-length Schnorr
            // placeholder. This clone never leaves preflight and is not signed.
            let key = if p2pk {
                // Some legacy funding bundles omit derivation metadata. The
                // P2PK script itself already commits the signing key.
                format!("02{}", hex::encode(&spk[1..33]))
            } else {
                let keys = input["bip32Derivations"]
                    .as_object()
                    .ok_or("Missing signer derivation")?;
                if keys.len() != 1 {
                    return Err("Vault policy requires one signer per input".into());
                }
                keys.keys().next().unwrap().clone()
            };
            input["partialSigs"] = json!({key: {"schnorr": "00".repeat(64)}});
        } else if partials.len() != 1
            || !partials.values().all(|v| {
                v["schnorr"]
                    .as_str()
                    .is_some_and(|s| s.len() == 128 && hex::decode(s).is_ok())
            })
        {
            return Err("Invalid vault signature encoding".into());
        }
        let finalized =
            crate::pskt::build_consensus_input(&input, false, false, &None, &None, false)?;
        if !outpoints.insert((finalized.prev_tx_id, finalized.prev_index)) {
            return Err("Duplicate vault input".into());
        }
        size += 36 + 8 + finalized.sig_script.len() as u64 + 8 + 2;
        // RPC serializes sigOpCount=1 as computeBudget=10 for tx version 1.
        script_mass += 10 * 100;
        let tagged = p2sh || input["utxoEntry"]["covenantId"].as_str().is_some();
        cells_in.push((
            amount,
            (63 + spk.len() as u64 + if tagged { 32 } else { 0 }).div_ceil(100),
        ));
    }
    let mut total_out = 0u64;
    let mut spk_mass = 0u64;
    let mut cells_out = Vec::new();
    for output in outputs {
        let finalized = crate::pskt::build_consensus_output(output)?;
        if finalized.value == 0 || crate::kspt::is_dust(finalized.value) {
            return Err("Vault output is below the wallet dust threshold".into());
        }
        let spk = &finalized.spk_script;
        if finalized.spk_version != 0
            || !((spk.len() == 34 && spk[0] == 0x20 && spk[33] == 0xac)
                || (spk.len() == 35 && spk[0] == 0xaa && spk[1] == 0x20 && spk[34] == 0x87))
        {
            return Err("Unsupported vault destination script".into());
        }
        if let Some((authorizing_input, _)) = finalized.covenant {
            if usize::from(authorizing_input) >= inputs.len() {
                return Err("Invalid covenant authorizing input".into());
            }
        }
        total_out = total_out
            .checked_add(finalized.value)
            .ok_or("Vault output total overflow")?;
        size += 18 + spk.len() as u64 + if finalized.covenant.is_some() { 34 } else { 0 };
        spk_mass += (2 + spk.len() as u64) * 10;
        cells_out.push((
            finalized.value,
            (63 + spk.len() as u64 + if finalized.covenant.is_some() { 32 } else { 0 })
                .div_ceil(100),
        ));
    }
    let fee = total_in
        .checked_sub(total_out)
        .ok_or("Vault outputs exceed inputs")?;
    let compute = size + spk_mass + script_mass;
    let transient = size * 4;
    let storage = crate::kspt::storage_mass_estimate(&cells_in, &cells_out);
    // Production network block limits. A transaction cannot fit a block if
    // any dimension exceeds its limit; no invented storage relay-fee floor.
    if compute > 500_000 || storage > 500_000 || transient > 1_000_000 {
        return Err(format!("Vault transaction exceeds network mass limits (compute {compute}, storage {storage}, transient {transient})"));
    }
    let relay_mass = compute.max(transient.div_ceil(2));
    let recommended = (relay_mass.max(storage) as f64 * rate.max(100.0)).ceil();
    if !recommended.is_finite() || recommended >= u64::MAX as f64 {
        return Err("Vault fee overflow".into());
    }
    Ok(VaultPolicy {
        serialized_size: size,
        compute_mass: compute,
        transient_mass: transient,
        storage_mass: storage,
        minimum_relay_fee: relay_mass * 100,
        recommended_fee: recommended as u64,
        actual_fee: fee,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    fn funding() -> Value {
        json!({"global":{"txVersion":1,"proprietaries":{"vaultFunding":true}},
          "inputs":[{"utxoEntry":{"amount":100_000_000,"scriptPublicKey":format!("000020{}ac", "07".repeat(32))},
            "previousOutpoint":{"transactionId":"11".repeat(32),"index":0},"sequence":0,
            "sigOpCount":1,"sighashType":1,"partialSigs":{},
            "bip32Derivations":{format!("02{}", "07".repeat(32)):{"path":[]}}}],
          "outputs":[{"amount":50_000_000,"scriptPublicKey":format!("0000aa20{}87", "22".repeat(32)),
            "covenantBinding":{"authorizingInput":0,"covenantId":"33".repeat(32)}},
            {"amount":49_500_000,"scriptPublicKey":format!("000020{}ac", "07".repeat(32))}]})
    }
    fn wire(object: Value) -> String {
        let mut bytes = b"PSKB".to_vec();
        bytes.extend_from_slice(hex::encode(serde_json::to_vec(&vec![object]).unwrap()).as_bytes());
        hex::encode(bytes)
    }
    #[test]
    fn funding_prices_binding_bytes_budget_and_plurality_separately_from_relay() {
        let policy = quote_object(&funding(), 100.0).unwrap();
        assert_eq!(policy.serialized_size, 353);
        assert_eq!(policy.compute_mass, 2083);
        assert_eq!(policy.transient_mass, 1412);
        assert_eq!(policy.storage_mass, 90202);
        assert_eq!(policy.minimum_relay_fee, 208300);
        assert_eq!(policy.recommended_fee, 9020200);
        assert_eq!(validate(&wire(funding())).unwrap().actual_fee, 500000);
        let mut legacy_metadata = funding();
        legacy_metadata["inputs"][0]["bip32Derivations"] = json!({});
        assert_eq!(quote_object(&legacy_metadata, 100.0).unwrap().compute_mass, 2083);

    }
    #[test]
    fn insufficient_fee_is_rejected_without_rejecting_a_valid_quote() {
        let mut object = funding();
        object["outputs"][1]["amount"] = json!(49_999_999);
        assert_eq!(quote_object(&object, 100.0).unwrap().actual_fee, 1);
        assert!(validate(&wire(object))
            .unwrap_err()
            .contains("Minimum relay fee"));
    }
    #[test]
    fn dust_excess_storage_duplicate_inputs_and_bad_budgets_are_rejected() {
        let mut object = funding();
        object["outputs"][1]["amount"] = json!(1);
        assert!(quote_object(&object, 100.0).unwrap_err().contains("dust"));
        let mut object = funding();
        object["outputs"][0]["amount"] = json!(5_000_000);
        object["outputs"][1]["amount"] = json!(500_000);
        assert!(quote_object(&object, 100.0)
            .unwrap_err()
            .contains("mass limits"));
        let mut object = funding();
        let duplicate = object["inputs"][0].clone();
        object["inputs"].as_array_mut().unwrap().push(duplicate);
        assert!(quote_object(&object, 100.0)
            .unwrap_err()
            .contains("Duplicate"));
        let mut object = funding();
        object["inputs"][0]["sigOpCount"] = json!(257);
        assert!(quote_object(&object, 100.0).is_err());
        assert!(quote_object(&funding(), f64::NAN).is_err());
        assert!(quote_object(&funding(), -1.0).is_err());
    }
}
