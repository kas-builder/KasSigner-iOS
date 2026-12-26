//! Bounded reader for pinned Rusty Kaspa v2.1.0 GetBlockResponse and RpcTransaction
//! workflow-serializer envelopes (rpc/core/src/model/{message,block,tx}.rs).
//! Never supplies defaults for missing fields. Transaction IDs are recomputed;
//! block membership is not used as acceptance evidence.
use serde_json::{json, Value};
type Result<T> = std::result::Result<T, String>;
struct Reader<'a> { data: &'a [u8], pos: usize }
impl<'a> Reader<'a> {
    fn new(data: &'a [u8]) -> Self { Self { data, pos: 0 } }
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let end = self.pos.checked_add(n).ok_or("Invalid body length")?;
        let bytes = self.data.get(self.pos..end).ok_or("Truncated node transaction body")?;
        self.pos = end; Ok(bytes)
    }
    fn u8(&mut self) -> Result<u8> { Ok(self.take(1)?[0]) }
    fn u16(&mut self) -> Result<u16> { Ok(u16::from_le_bytes(self.take(2)?.try_into().unwrap())) }
    fn u32(&mut self) -> Result<u32> { Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap())) }
    fn u64(&mut self) -> Result<u64> { Ok(u64::from_le_bytes(self.take(8)?.try_into().unwrap())) }
    fn bytes(&mut self) -> Result<&'a [u8]> { let len = self.u32()? as usize; self.take(len) }
    fn payload(&mut self) -> Result<Reader<'a>> { Ok(Self::new(self.bytes()?)) }
    fn version8(&mut self, expected: u8) -> Result<()> {
        if self.u8()? != expected { return Err("Unsupported node body version".into()); } Ok(())
    }
    fn version16(&mut self) -> Result<()> {
        if self.u16()? != 1 { return Err("Unsupported node body version".into()); } Ok(())
    }
    fn done(&self) -> Result<()> {
        if self.pos != self.data.len() { return Err("Trailing node body data".into()); } Ok(())
    }
    // Option<T: Serializer> itself is length-prefixed; Some contains another
    // length-prefixed payload. Verbose fields do not contribute to transaction ID.
    fn optional(&mut self) -> Result<Option<Reader<'a>>> {
        let mut option = self.payload()?;
        let value = match option.u8()? { 0 => None, 1 => Some(option.payload()?), _ => return Err("Invalid node option".into()) };
        option.done()?; Ok(value)
    }
    fn count(&mut self, limit: usize) -> Result<usize> {
        let n = self.u32()? as usize;
        if n > limit || n > self.data.len().saturating_sub(self.pos) / 4 { return Err("Invalid node collection size".into()); }
        Ok(n)
    }
}
fn transaction(mut r: Reader<'_>) -> Result<Value> {
    r.version16()?;
    let version = r.u16()?;
    if version > 1 { return Err("Unsupported transaction version".into()); }
    let mut list = r.payload()?;
    let count = list.count(8192)?;
    let mut inputs = Vec::with_capacity(count);
    for _ in 0..count {
        let mut input = list.payload()?; input.version8(2)?;
        let mut outpoint = input.payload()?; outpoint.version8(1)?;
        let id = hex::encode(outpoint.take(32)?); let index = outpoint.u32()?; outpoint.done()?;
        let signature = hex::encode(input.bytes()?); let sequence = input.u64()?.to_string();
        let sigops = input.u8()?; input.optional()?; let compute = input.u16()?; input.done()?;
        inputs.push(json!({"previousOutpoint":{"transactionId":id,"index":index},
            "signatureScript":signature,"sequence":sequence,"sigOpCount":sigops,"computeBudget":compute}));
    }
    list.done()?;
    let mut list = r.payload()?; let count = list.count(8192)?;
    let mut outputs = Vec::with_capacity(count);
    for _ in 0..count {
        let mut output = list.payload()?; output.version8(2)?;
        let amount = output.u64()?.to_string(); let version = output.u16()?;
        let script = hex::encode(output.bytes()?); output.optional()?;
        let covenant = if let Some(mut binding) = output.optional()? {
            binding.version8(1)?; let authorizing = binding.u16()?; let id = hex::encode(binding.take(32)?); binding.done()?;
            json!({"authorizingInput":authorizing,"covenantId":id})
        } else { Value::Null };
        output.done()?;
        outputs.push(json!({"amount":amount,"scriptPublicKey":{"version":version,"scriptPublicKey":script},"covenant":covenant}));
    }
    list.done()?;
    let locktime = r.u64()?.to_string(); let subnet = hex::encode(r.take(20)?);
    let gas = r.u64()?.to_string(); let payload = hex::encode(r.bytes()?);
    let mass = r.u64()?.to_string(); r.optional()?; r.done()?;
    Ok(json!({"version":version,"inputs":inputs,"outputs":outputs,"lockTime":locktime,
        "subnetworkId":subnet,"gas":gas,"payload":payload,"mass":mass}))
}
pub fn find(raw: &[u8], expected: &str) -> Result<Value> {
    if raw.len() > 20_000_000 || expected.len() != 64 || !expected.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("Invalid node body request/size".into());
    }
    let mut envelope = Reader::new(raw); envelope.version8(1)?;
    let mut response = envelope.payload()?; envelope.done()?; response.version16()?;
    let mut block = response.payload()?; response.done()?; block.version16()?;
    block.payload()?; // Header has its own envelope and does not supply transaction fields.
    let mut transactions = block.payload()?; block.optional()?; block.done()?;
    let count = transactions.count(100_000)?;
    let mut found = None;
    for _ in 0..count {
        let tx = transaction(transactions.payload()?)?;
        // Coinbase has no inputs and cannot be a vault source or spend.
        if tx["inputs"].as_array().is_some_and(|v| v.is_empty()) { continue; }
        let id = hex::encode(crate::vault_discovery::transaction_id(&tx)?);
        if id.eq_ignore_ascii_case(expected) {
            if found.is_some() { return Err("Duplicate node transaction identity".into()); }
            found = Some(tx);
        }
    }
    transactions.done()?;
    found.ok_or("Requested transaction is absent from node block".into())
}

/// Canonical public body only: strip transport metadata and any unrelated fields.
/// Hash authentication never substitutes values for missing/null fields.
pub fn authenticate(body: &str, expected: &str) -> Result<String> {
    if body.len() > 20_000_000 { return Err("History body is too large".into()); }
    let source: Value = serde_json::from_str(body).map_err(|e| e.to_string())?;
    let id = hex::encode(crate::vault_discovery::transaction_id(&source)?);
    if !id.eq_ignore_ascii_case(expected) { return Err("History transaction ID mismatch".into()); }
    fn integer(v: &Value) -> Result<u64> { v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok())).ok_or("Invalid history integer".into()) }
    fn hex_field(v: &Value) -> Result<String> {
        let text = v.as_str().ok_or("Missing history hex field")?;
        hex::decode(text).map(hex::encode).map_err(|_| "Invalid history hex field".into())
    }
    let mut inputs = Vec::new();
    for i in source["inputs"].as_array().ok_or("Missing history inputs")? {
        let sigops = integer(&i["sigOpCount"])?; let budget = integer(&i["computeBudget"])?;
        if sigops > 255 || budget > 65535 { return Err("Invalid history input budget".into()); }
        inputs.push(json!({"previousOutpoint":{"transactionId":hex_field(&i["previousOutpoint"]["transactionId"])?,
            "index":integer(&i["previousOutpoint"]["index"])?.to_string()},
            "signatureScript":hex_field(&i["signatureScript"])?, "sequence":integer(&i["sequence"])?.to_string(),
            "sigOpCount":sigops.to_string(),"computeBudget":budget.to_string()}));
    }
    let mut outputs = Vec::new();
    for o in source["outputs"].as_array().ok_or("Missing history outputs")? {
        let covenant = if o["covenant"].is_null() { Value::Null } else {
            json!({"authorizingInput":integer(&o["covenant"]["authorizingInput"])?.to_string(),"covenantId":hex_field(&o["covenant"]["covenantId"]) ?})
        };
        outputs.push(json!({"amount":integer(&o["amount"])?.to_string(),"scriptPublicKey":{
            "version":integer(&o["scriptPublicKey"]["version"])?.to_string(),
            "scriptPublicKey":hex_field(&o["scriptPublicKey"]["scriptPublicKey"]) ?},"covenant":covenant}));
    }
    let canonical = json!({"version":integer(&source["version"])?.to_string(),"inputs":inputs,"outputs":outputs,
        "lockTime":integer(&source["lockTime"])?.to_string(),"subnetworkId":hex_field(&source["subnetworkId"])?,
        "gas":integer(&source["gas"])?.to_string(),"payload":hex_field(&source["payload"]) ?});
    if hex::encode(crate::vault_discovery::transaction_id(&canonical)?) != id { return Err("Canonical history identity mismatch".into()); }
    serde_json::to_string(&canonical).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    const ID: &str = "4a6fba2fcc1f5eb7c5a7599aaa5cdb6212e56d48d7f302f894c981f1f9209be3";
    const BLOCK: &[u8] = include_bytes!("../tests/fixtures/node-time-lock-block.bin");
    #[test]
    fn live_node_fixture_preserves_nonzero_locktime_and_exact_identity() {
        let body = find(BLOCK, ID).unwrap();
        assert_eq!(body["lockTime"], "637453829");
        assert_eq!(hex::encode(crate::vault_discovery::transaction_id(&body).unwrap()), ID);
        let mut altered = body.clone(); altered["lockTime"] = "0".into();
        assert_ne!(crate::vault_discovery::transaction_id(&body).unwrap(), crate::vault_discovery::transaction_id(&altered).unwrap());
        // REST's null fields are incomplete, not permission to invent zeroes.
        let rest: Value = serde_json::from_str(include_str!("../tests/fixtures/indexer-null-time-lock.json")).unwrap();
        assert!(crate::vault_discovery::transaction_id(&rest["parent"]).is_err());
        assert!(crate::vault_discovery::transaction_id(&rest["spend"]).is_err());
    }
    #[test]
    fn exact_live_claim_passes_policy_and_forged_value_fails() {
        let body = find(BLOCK, ID).unwrap();
        let parent = include_str!("../tests/fixtures/node-time-lock-parent.json");
        let funding: Value = serde_json::from_str(parent).unwrap();
        let signature = hex::decode(body["inputs"][0]["signatureScript"].as_str().unwrap()).unwrap();
        assert_eq!(&signature[66..68], &[0x4c,121]);
        let root = hex::encode(&signature[68..]);
        let funding_id = "6396a62fb138f37cd5b3f2aad2b86a321e41166b7ff558e4ab92522dd89a586e";
        let covenant = funding["outputs"][0]["covenant"]["covenantId"].as_str().unwrap();
        let check = |spend: &Value| crate::vault_discovery::time_locked_terminal(&root, parent, &spend.to_string(), ID,
            funding_id, Some(0), 2_500_000_000, covenant);
        let result = check(&body).unwrap();
        assert_eq!(result.outcome, "timeLockedClaim");
        assert_eq!(result.source_outpoint, format!("{funding_id}:0"));
        let mut forged = body.clone(); forged["outputs"][0]["amount"] = "2499825101".into();
        assert!(check(&forged).is_err());
    }
    #[test]
    fn canonical_history_drops_metadata_preserves_identity_and_rejects_forgery() {
        let body = find(BLOCK, ID).unwrap();
        let canonical = authenticate(&body.to_string(), ID).unwrap();
        let value: Value = serde_json::from_str(&canonical).unwrap();
        assert!(value.get("mass").is_none());
        assert_eq!(value["lockTime"], "637453829");
        assert_eq!(authenticate(&canonical, ID).unwrap(), canonical);
        let mut annotated = body.clone(); annotated["privateMetadata"] = "must not be stored".into();
        annotated["verboseData"] = json!({"transactionId":"untrusted"});
        assert_eq!(authenticate(&annotated.to_string(), ID).unwrap(), canonical);
        let mut forged = body.clone(); forged["outputs"][0]["amount"] = "1".into();
        assert!(authenticate(&forged.to_string(), ID).is_err());
        let mut incomplete = body.clone(); incomplete["inputs"][0].as_object_mut().unwrap().remove("signatureScript");
        assert!(authenticate(&incomplete.to_string(), ID).is_err());
    }
    #[test]
    fn rejects_missing_identity_truncation_and_corrupt_envelopes() {
        assert!(find(BLOCK, &"00".repeat(32)).is_err());
        assert!(find(BLOCK, "bad").is_err());
        for n in [0,1,4,5,6,10,20,100,1000,BLOCK.len()-1] { assert!(find(&BLOCK[..n], ID).is_err()); }
        let mut trailing = BLOCK.to_vec(); trailing.push(0); assert!(find(&trailing, ID).is_err());
        let mut corrupt = BLOCK.to_vec(); corrupt[1..5].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(find(&corrupt, ID).is_err());
    }
}
