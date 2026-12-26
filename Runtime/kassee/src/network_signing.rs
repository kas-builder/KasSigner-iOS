//! Network-bound standard-input hardware requests. Hints are verified against
//! the public account here and independently against the active seed on M5.
use serde_json::{json, Value};
use crate::bip32::{ExtPubKey, WalletData};

pub fn prepare(wire: &str, wallet_json: &str, network: u8) -> Result<String, String> {
    if network > 1 { return Err("Invalid signing network".into()); }
    let wallet: WalletData = serde_json::from_str(wallet_json).map_err(|e| e.to_string())?;
    let account = ExtPubKey::from_kpub(&wallet.kpub)?;
    let mut obj = crate::vault_policy::decode(wire)?;
    let global = &obj["global"];
    if global["txVersion"].as_u64().filter(|v| *v <= 1).is_none()
        || global["gas"].as_u64().unwrap_or(0) != 0
        || global["txPayload"].as_str().is_some_and(|s| !s.is_empty())
        || global["subnetworkId"].as_str().is_some_and(|s| !s.is_empty() && s != "00".repeat(20)) {
        return Err("Network signing requires a native transaction without payload".into());
    }
    if let Some(existing) = global["proprietaries"].get("fundingNetwork") {
        if existing.as_u64() != Some(network as u64) { return Err("Signing network mismatch".into()); }
    }
    let inputs = obj["inputs"].as_array().ok_or("Missing inputs")?;
    let outputs = obj["outputs"].as_array().ok_or("Missing outputs")?;
    if !(1..=8).contains(&inputs.len()) || !(1..=8).contains(&outputs.len()) {
        return Err("Network signing supports one to eight inputs and outputs".into());
    }
    let mut paths = Vec::new();
    for input in inputs {
        if input["redeemScript"].as_str().is_some_and(|s| !s.is_empty())
            || input["partialSigs"].as_object().is_some_and(|s| !s.is_empty())
            || input["proprietaries"].get("vaultSigningPath").is_some()
            || input["proprietaries"].get("stealthTweak").is_some() {
            return Err("Unsupported network signing input".into());
        }
        let script = input["utxoEntry"]["scriptPublicKey"].as_str().ok_or("Missing input script")?;
        let (chain, index) = resolve(input, script, &wallet, &account, false)?
            .ok_or("Input does not belong to the signing account")?;
        paths.push(json!([chain, index]));
    }
    for output in outputs {
        let script = output["scriptPublicKey"].as_str().ok_or("Missing output script")?;
        let (version, spk) = crate::pskt::parse_spk_hex(script)?;
        if version != 0 || !((spk.len()==34 && spk[0]==0x20 && spk[33]==0xac)
            || (spk.len()==35 && spk[0]==0xaa && spk[1]==0x20 && spk[34]==0x87)
            || (spk.len()==35 && spk[0]==0x21 && spk[34]==0xab
                && k256::PublicKey::from_sec1_bytes(&spk[1..34]).is_ok())) {
            return Err("Unsupported network signing output".into());
        }
        let (chain, index) = resolve(output, script, &wallet, &account, true)?.unwrap_or((0,0));
        paths.push(json!([chain, index]));
    }
    let global = obj["global"].as_object_mut().ok_or("Missing global")?;
    let props = global.entry("proprietaries").or_insert(json!({})).as_object_mut().ok_or("Invalid global metadata")?;
    props.insert("fundingNetwork".into(), json!(network));
    props.insert("networkSigningPaths".into(), json!(paths));
    let body = serde_json::to_vec(&vec![obj]).map_err(|e| e.to_string())?;
    Ok(hex::encode([b"PSKB".as_slice(), hex::encode(body).as_bytes()].concat()))
}

fn resolve(value: &Value, script: &str, wallet: &WalletData, account: &ExtPubKey, output: bool) -> Result<Option<(u8,u32)>,String> {
    let hint = value["proprietaries"].get("kasSignerDerivation");
    let path = if let Some(hint) = hint {
        let chain = match hint["chain"].as_str() { Some("receive") if !output => 1, Some("change") => 2, _ => return Err("Invalid signing chain".into()) };
        let index = hint["index"].as_u64().filter(|i| *i < 0x8000_0000).ok_or("Invalid signing index")? as u32;
        Some((chain,index))
    } else {
        let (version, spk) = crate::pskt::parse_spk_hex(script)?;
        if version != 0 || spk.len()!=34 || spk[0]!=0x20 || spk[33]!=0xac { return Ok(None); }
        // Compare scripts derived from the supplied public account; cached address
        // strings select a candidate only and never establish ownership.
        let mut found = None;
        for (chain, addresses) in [(1,&wallet.receive_addresses),(2,&wallet.change_addresses)] {
            if output && chain != 2 { continue; }
            for index in 0..addresses.len() {
                if index >= 0x8000_0000 { return Err("Invalid signing index".into()); }
                if crate::address::address_to_script_pubkey(&addresses[index]).is_ok_and(|candidate| candidate == spk) { found=Some((chain,index as u32)); break; }
            }
            if found.is_some() { break; }
        }
        found
    };
    if let Some((chain,index)) = path {
        if !matches(account,chain,index,script)? { return Err("Signing path does not match script".into()); }
    }
    Ok(path)
}

fn matches(account: &ExtPubKey, chain: u8, index: u32, script: &str) -> Result<bool,String> {
    let (version, spk) = crate::pskt::parse_spk_hex(script)?;
    let key = account.derive_child((chain-1) as u32)?.derive_child(index)?.x_only_bytes();
    Ok(version==0 && spk.len()==34 && spk[0]==0x20 && spk[33]==0xac && spk[1..33]==key)
}

pub fn paths(obj: &Value) -> Result<Option<Vec<u8>>, String> {
    let Some(paths) = obj["global"]["proprietaries"].get("networkSigningPaths") else { return Ok(None); };
    let inputs = obj["inputs"].as_array().ok_or("Missing inputs")?.len();
    let outputs = obj["outputs"].as_array().ok_or("Missing outputs")?.len();
    let paths = paths.as_array().filter(|p| p.len()==inputs+outputs).ok_or("Invalid signing paths")?;
    let mut bytes=Vec::new();
    for path in paths {
        let pair=path.as_array().filter(|p|p.len()==2).ok_or("Invalid signing path")?;
        bytes.push(pair[0].as_u64().filter(|n|*n<=2).ok_or("Invalid signing chain")? as u8);
        bytes.extend_from_slice(&(pair[1].as_u64().filter(|n|*n<0x8000_0000).ok_or("Invalid signing index")? as u32).to_le_bytes());
    }
    validate_paths(&bytes, inputs, outputs)?;
    Ok(Some(bytes))
}

pub fn validate_paths(bytes: &[u8], inputs: usize, outputs: usize) -> Result<(),String> {
    if !(1..=8).contains(&inputs) || !(1..=8).contains(&outputs) || bytes.len() != (inputs+outputs)*5 { return Err("Invalid signing path count".into()); }
    for (n,p) in bytes.chunks_exact(5).enumerate() {
        let index=u32::from_le_bytes(p[1..5].try_into().unwrap());
        if index>=0x8000_0000 || (n<inputs && !(1..=2).contains(&p[0])) || (n>=inputs && !(p[0]==2 || (p[0]==0 && index==0))) { return Err("Invalid signing path".into()); }
    }
    Ok(())
}
