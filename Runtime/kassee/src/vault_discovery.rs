//! Read-only authentication of historical discovery candidates. Indexer labels
//! are hints; IDs are recomputed using pinned Rusty Kaspa hashing/tx.rs.
use serde::Serialize;
use serde_json::Value;

type Result<T> = std::result::Result<T, String>;
fn number(v: &Value) -> Result<u64> {
    v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok())).ok_or("Missing/invalid unsigned transaction field".into())
}
fn bytes(v: &Value, len: Option<usize>) -> Result<Vec<u8>> {
    let b = hex::decode(v.as_str().ok_or("Missing transaction hex field")?).map_err(|e| e.to_string())?;
    if len.is_some_and(|n| b.len() != n) { return Err("Invalid transaction hex length".into()); }
    Ok(b)
}
fn array<'a>(v: &'a Value, key: &str) -> Result<&'a Vec<Value>> {
    let values = v[key].as_array().ok_or("Missing transaction collection")?;
    if values.is_empty() || values.len() > 8192 { return Err("Invalid transaction collection size".into()); }
    Ok(values)
}
fn spk(v: &Value) -> Result<(u16, Vec<u8>)> {
    Ok((u16::try_from(number(&v["version"])?).map_err(|_| "Invalid script version")?, bytes(&v["scriptPublicKey"], None)?))
}
fn binding(v: &Value) -> Result<Option<(u16, Vec<u8>)>> {
    if v.is_null() { return Ok(None); }
    Ok(Some((u16::try_from(number(&v["authorizingInput"])?).map_err(|_| "Invalid authorizing input")?, bytes(&v["covenantId"], Some(32))?)))
}
fn domain_hash(domain: &[u8], data: &[u8]) -> [u8; 32] {
    let mut key = [0; 32]; key[..domain.len()].copy_from_slice(domain);
    *blake3::keyed_hash(&key, data).as_bytes()
}
/// V0 uses keyed BLAKE2b; V1 uses PayloadDigest/TransactionRest/TransactionV1Id
/// keyed BLAKE3. Signature, compute-budget and mass commitments are excluded.
pub fn transaction_id(tx: &Value) -> Result<[u8; 32]> {
    let version = u16::try_from(number(&tx["version"])?).map_err(|_| "Invalid transaction version")?;
    if version > 1 { return Err("Unsupported transaction version".into()); }
    let inputs = array(tx, "inputs")?; let outputs = array(tx, "outputs")?;
    let mut preimage = version.to_le_bytes().to_vec();
    preimage.extend_from_slice(&(inputs.len() as u64).to_le_bytes());
    for input in inputs {
        preimage.extend(bytes(&input["previousOutpoint"]["transactionId"], Some(32))?);
        preimage.extend_from_slice(&u32::try_from(number(&input["previousOutpoint"]["index"])?).map_err(|_| "Invalid outpoint index")?.to_le_bytes());
        preimage.extend_from_slice(&0u64.to_le_bytes());
        preimage.extend_from_slice(&number(&input["sequence"])?.to_le_bytes());
    }
    preimage.extend_from_slice(&(outputs.len() as u64).to_le_bytes());
    for output in outputs {
        preimage.extend_from_slice(&number(&output["amount"])?.to_le_bytes());
        let (script_version, script) = spk(&output["scriptPublicKey"])?;
        preimage.extend_from_slice(&script_version.to_le_bytes());
        preimage.extend_from_slice(&(script.len() as u64).to_le_bytes()); preimage.extend(script);
        if version >= 1 {
            // Missing binding is not accepted as proof of an absent binding.
            let cov = output.get("covenant").ok_or("Missing output covenant field")?;
            match binding(cov)? {
                None => preimage.push(0),
                Some((auth, id)) => { preimage.push(1); preimage.extend_from_slice(&auth.to_le_bytes()); preimage.extend(id); }
            }
        }
    }
    preimage.extend_from_slice(&number(&tx["lockTime"])?.to_le_bytes());
    preimage.extend(bytes(&tx["subnetworkId"], Some(20))?);
    preimage.extend_from_slice(&number(&tx["gas"])?.to_le_bytes());
    let payload = bytes(&tx["payload"], None)?;
    if version == 0 {
        preimage.extend_from_slice(&(payload.len() as u64).to_le_bytes()); preimage.extend(payload);
        let hash = blake2b_simd::Params::new().hash_length(32).key(b"TransactionID").hash(&preimage);
        Ok(hash.as_bytes().try_into().unwrap())
    } else {
        preimage.extend_from_slice(&0u64.to_le_bytes());
        let payload = domain_hash(b"PayloadDigest", &payload);
        let rest = domain_hash(b"TransactionRest", &preimage);
        Ok(domain_hash(b"TransactionV1Id", &[payload.as_slice(), rest.as_slice()].concat()))
    }
}
#[derive(Debug, Serialize)]
pub struct PendingCandidate {
    pub transaction_id: String,
    pub source_outpoint: String,
    pub destination_address: String,
    pub pending_address: String,
    pub amount: u64,
    pub script_public_key: Vec<u8>,
    pub covenant_id: String,
}
/// Authenticate transaction body and its source output. Caller must still match
/// the returned output against the configured node's exact live UTXO before use.
pub fn inspect(root_hex: &str, parent_json: &str, spend_json: &str, expected_id: &str) -> Result<Option<PendingCandidate>> {
    inspect_network(root_hex, parent_json, spend_json, expected_id, "testnet-10")
}

pub fn inspect_network(root_hex: &str, parent_json: &str, spend_json: &str, expected_id: &str, network: &str) -> Result<Option<PendingCandidate>> {
    let prefix = match network { "mainnet" => "kaspa", "testnet-10" => "kaspatest", _ => return Err("Unsupported discovery network".into()) };
    if parent_json.len() > 20_000_000 || spend_json.len() > 2_000_000 { return Err("Discovery transaction too large".into()); }
    let root = hex::decode(root_hex).map_err(|e| e.to_string())?;
    let parent: Value = serde_json::from_str(parent_json).map_err(|e| e.to_string())?;
    let spend: Value = serde_json::from_str(spend_json).map_err(|e| e.to_string())?;
    let id = hex::encode(transaction_id(&spend)?);
    if !id.eq_ignore_ascii_case(expected_id) { return Err("Discovery transaction ID mismatch".into()); }
    if number(&spend["version"])? != 1 || array(&spend,"inputs")?.len() != 1 || array(&spend,"outputs")?.len() != 1 {
        return Err("Not a single-input vault transition".into());
    }
    let input = &spend["inputs"][0];
    let parent_id = hex::encode(transaction_id(&parent)?);
    if !parent_id.eq_ignore_ascii_case(input["previousOutpoint"]["transactionId"].as_str().ok_or("Missing source transaction ID")?) {
        return Err("Discovery source transaction ID mismatch".into());
    }
    let index = usize::try_from(number(&input["previousOutpoint"]["index"])?).map_err(|_| "Invalid source index")?;
    let source = array(&parent,"outputs")?.get(index).ok_or("Discovery source index is out of range")?;
    let (source_version, source_script) = spk(&source["scriptPublicKey"])?;
    if source_version != 0 || source_script != crate::kspt::protected_vault_p2sh_script(&root) {
        return Err("Discovery source is not the saved vault".into());
    }
    let output = &spend["outputs"][0];
    let (version, script) = spk(&output["scriptPublicKey"])?;
    let (auth, covenant) = binding(&output["covenant"])?.ok_or("Pending output is not covenant-tagged")?;
    let (_, source_covenant) = binding(&source["covenant"])?.ok_or("Source output is not covenant-tagged")?;
    if version != 0 || auth != 0 || covenant != source_covenant { return Err("Discovery covenant continuation mismatch".into()); }
    let amount = number(&output["amount"])?;
    let source_amount = number(&source["amount"])?;
    if amount == 0 || amount > source_amount || source_amount - amount > crate::vault_signing::decode_script(&root, 3).map_err(|e| e.to_string())?.maximum_fee {
        return Err("Discovery vault fee/value mismatch".into());
    }
    if script.len() == 34 && script[0] == 0x20 && script[33] == 0xac { return Ok(None); }
    let destination = crate::vault_signing::pending_candidate(&root, &bytes(&input["signatureScript"], None)?, &script)?;
    let key: [u8;32] = destination[3..35].try_into().unwrap();
    let hash: [u8;32] = script[2..34].try_into().unwrap();
    Ok(Some(PendingCandidate { transaction_id: id, source_outpoint: format!("{parent_id}:{index}"),
        destination_address: crate::address::encode_p2pk_address(&key, prefix),
        pending_address: crate::address::encode_p2sh_address(&hash, prefix),
        amount, script_public_key: script, covenant_id: hex::encode(covenant) }))
}

pub fn verify(root: &str, parent: &str, spend: &str, id: &str) -> Result<PendingCandidate> {
    inspect(root,parent,spend,id)?.ok_or("Not a pending withdrawal transition".into())
}

#[derive(Debug, Serialize)]
pub struct VerifiedPending {
    #[serde(flatten)]
    pub candidate: PendingCandidate,
    pub pending_block_daa_score: u64,
}
/// Bind the authenticated body to the exact unspent output returned by the
/// configured node. Same-address deposits and indexer acceptance flags do not count.
pub fn match_live(candidate: PendingCandidate, utxos: &[crate::rpc::UtxoEntry]) -> Result<VerifiedPending> {
    let matching: Vec<_> = utxos.iter().filter(|u| u.tx_id.eq_ignore_ascii_case(&candidate.transaction_id) && u.index == 0).collect();
    if matching.len() != 1 { return Err("Verified pending outpoint is not uniquely unspent on the configured node".into()); }
    let utxo = matching[0];
    if utxo.amount != candidate.amount || utxo.script_public_key != candidate.script_public_key
        || !utxo.covenant_id.as_ref().is_some_and(|id| id.eq_ignore_ascii_case(&candidate.covenant_id))
        || utxo.block_daa_score == 0 {
        return Err("Live pending output differs from the authenticated transaction".into());
    }
    Ok(VerifiedPending { candidate, pending_block_daa_score: utxo.block_daa_score })
}

#[derive(Debug, Serialize)]
pub struct TerminalCandidate {
    pub transaction_id: String,
    pub source_outpoint: String,
    pub outcome: &'static str,
}

/// Body authentication is separate from node acceptance: a block's inclusion
/// alone does not prove Kaspa accepted its transaction.
pub fn pending_terminal(root: &str, destination: &str, parent: &str, spend: &str,
                        expected_id: &str, expected_source: &str) -> Result<TerminalCandidate> {
    if parent.len() > 20_000_000 || spend.len() > 2_000_000 { return Err("Discovery transaction too large".into()); }
    let root = hex::decode(root).map_err(|e| e.to_string())?;
    let (version, key) = crate::address::decode_address(destination)?;
    if version != 0 || key.len() != 32 { return Err("Invalid pending destination".into()); }
    let mut destination_script = [0u8;36]; destination_script[2] = 0x20;
    destination_script[3..35].copy_from_slice(&key); destination_script[35] = 0xac;
    let redeem = crate::vault_signing::pending_redeem(&root, &destination_script).map_err(str::to_owned)?;
    terminal(&redeem, 5, parent, spend, expected_id, expected_source)
}

pub fn root_terminal(root: &str, parent: &str, spend: &str, expected_id: &str, expected_source: &str) -> Result<TerminalCandidate> {
    let root = hex::decode(root).map_err(|e| e.to_string())?;
    crate::vault_signing::decode_script(&root, 2).map_err(str::to_owned)?;
    terminal(&root, 2, parent, spend, expected_id, expected_source)
}

pub fn time_locked_terminal(root: &str, parent: &str, spend: &str, expected_id: &str,
    funding_id: &str, index: Option<u32>, amount: u64, covenant_id: &str) -> Result<TerminalCandidate> {
    if parent.len() > 20_000_000 || spend.len() > 2_000_000 { return Err("Discovery transaction too large".into()); }
    let root = hex::decode(root).map_err(|e| e.to_string())?;
    crate::vault_signing::decode_script(&root, 1).map_err(str::to_owned)?;
    let body: Value = serde_json::from_str(parent).map_err(|e| e.to_string())?;
    let parent_id = hex::encode(transaction_id(&body)?);
    if !parent_id.eq_ignore_ascii_case(funding_id) || amount == 0 { return Err("Time-lock funding identity/value mismatch".into()); }
    let covenant_id = hex::decode(covenant_id).map_err(|e| e.to_string())?;
    if covenant_id.len() != 32 { return Err("Invalid saved time-lock covenant ID".into()); }
    let script = crate::kspt::protected_vault_p2sh_script(&root);
    let mut matching = Vec::new();
    for (i, output) in array(&body,"outputs")?.iter().enumerate() {
        if index.is_some_and(|index| index as usize != i) { continue; }
        if number(&output["amount"])? == amount && spk(&output["scriptPublicKey"])? == (0, script.clone())
            && binding(&output["covenant"])?.is_some_and(|(_, id)| id == covenant_id) { matching.push(i); }
    }
    if matching.len() != 1 { return Err("Saved time-lock funding output is not unique".into()); }
    terminal(&root, 1, parent, spend, expected_id, &format!("{parent_id}:{}",matching[0]))
}

fn terminal(redeem: &[u8], owner_action: u8, parent: &str, spend: &str,
            expected_id: &str, expected_source: &str) -> Result<TerminalCandidate> {
    if parent.len() > 20_000_000 || spend.len() > 2_000_000 { return Err("Discovery transaction too large".into()); }
    let parent: Value = serde_json::from_str(parent).map_err(|e| e.to_string())?;
    let spend: Value = serde_json::from_str(spend).map_err(|e| e.to_string())?;
    let id = hex::encode(transaction_id(&spend)?);
    if !id.eq_ignore_ascii_case(expected_id) || number(&spend["version"])? != 1
        || array(&spend,"inputs")?.len() != 1 || array(&spend,"outputs")?.len() != 1 {
        return Err("Invalid terminal transaction identity/shape".into());
    }
    let input = &spend["inputs"][0]["previousOutpoint"];
    let parent_id = hex::encode(transaction_id(&parent)?);
    let index = u32::try_from(number(&input["index"])?).map_err(|_| "Invalid terminal source index")?;
    let source_outpoint = format!("{parent_id}:{index}");
    if input["transactionId"].as_str().is_none_or(|v| !v.eq_ignore_ascii_case(&parent_id))
        || !source_outpoint.eq_ignore_ascii_case(expected_source) {
        return Err("Terminal source outpoint mismatch".into());
    }
    let source = array(&parent,"outputs")?.get(index as usize).ok_or("Missing vault source")?;
    if spk(&source["scriptPublicKey"])? != (0, crate::kspt::protected_vault_p2sh_script(redeem)) {
        return Err("Terminal source does not match the saved vault policy".into());
    }
    let output = &spend["outputs"][0];
    let (version, script) = spk(&output["scriptPublicKey"])?;
    let (_, source_id) = binding(&source["covenant"])?.ok_or("Missing source covenant")?;
    let output_binding = binding(&output["covenant"])?;
    // Time-lock claims terminate into an ordinary destination output. Protected
    // vault exits retain their thread; a tagged time-lock exit must also bind it
    // correctly. Source identity and configured-node acceptance remain required.
    let valid_binding = (owner_action == 1 && output_binding.is_none())
        || output_binding.as_ref() == Some(&(0, source_id));
    if version != 0 || !valid_binding {
        return Err("Terminal covenant continuation mismatch".into());
    }
    let amount = number(&output["amount"])?; let source_amount = number(&source["amount"])?;
    if amount == 0 || amount > source_amount || source_amount - amount > crate::vault_signing::decode_script(redeem, owner_action).map_err(|e| e.to_string())?.maximum_fee {
        return Err("Terminal fee/value mismatch".into());
    }
    let recovery_action = match owner_action { 5 => Some(6), 2 => Some(4), _ => None };
    let owner = crate::vault_signing::decode_script(redeem, owner_action).map_err(str::to_owned)?;
    let is_recovery = recovery_action.is_some_and(|action| crate::vault_signing::decode_script(redeem, action).is_ok_and(|signer|
        crate::vault_signing::check_output(&signer, action, &script, None)));
    let outcome = if is_recovery { "recovery" }
        else if crate::vault_signing::check_output(&owner, owner_action, &script, None) {
            match owner_action { 1 => "timeLockedClaim", 5 => "delayCompleted", _ => "approved" }
        } else { return Err("Terminal destination violates saved policy".into()); };
    Ok(TerminalCandidate { transaction_id: id, source_outpoint, outcome })
}

/// Bind an independently queried live address to an exact recognized covenant.
/// No historical body, acceptance claim or cached balance participates here.
pub fn live_output_script(root: &str, address: &str, network: &str) -> Result<Vec<u8>> {
    let prefix = match network { "mainnet" => "kaspa:", "testnet-10" => "kaspatest:", _ => return Err("Unsupported vault network".into()) };
    if !address.starts_with(prefix) { return Err("Vault address/network mismatch".into()); }
    let root = hex::decode(root).map_err(|_| "Invalid saved covenant script")?;
    if ![1,2,5].iter().any(|action| crate::vault_signing::decode_script(&root, *action).is_ok()) {
        return Err("Unrecognized vault policy".into());
    }
    let script = crate::kspt::protected_vault_p2sh_script(&root);
    if crate::address::address_to_script_pubkey(address)? != script { return Err("Vault address does not match saved policy".into()); }
    Ok(script)
}
