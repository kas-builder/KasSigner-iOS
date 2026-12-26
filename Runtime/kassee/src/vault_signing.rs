// Exact recognition of the generated covenant templates. Unknown or altered
// rules are rejected; this is not a general script interpreter.

pub struct ScriptSigner<'a> {
    pub key: [u8; 32],
    pub sequence: u64,
    pub locktime: u64,
    pub destination: Option<&'a [u8]>,
    pub delay_daa: u64,
    pub version: u8,
    pub maximum_fee: u64,
    approved: [Option<&'a [u8]>; 5],
    pending: Option<(&'a [u8], &'a [u8])>,
}

const COUNTS: &[u8] = &[0x51, 0xb3, 0x88, 0x51, 0xb4, 0x88, 0xb9, 0, 0x88];
const AUTH: &[u8] = &[0, 0xcb, 0x51, 0x88, 0, 0, 0xcc, 0, 0x88];
const LEGACY_FEE: &[u8] = &[
    0, 0xbe, 4, 0x80, 0x96, 0x98, 0, 0xa2, 0x69, 0, 0xc2, 0, 0xbe, 4, 0x80, 0x96, 0x98, 0, 0x94,
    0xa2, 0x69,
];
const CORRECTED_FEE: &[u8] = &[
    0, 0xc2, 0x51, 0xa2, 0x69, 0, 0xbe, 0, 0xc2, 0x94, 0x76, 0, 0xa2, 0x69, 4, 0x80, 0x96, 0x98, 0,
    0xa1, 0x69,
];
const CURRENT_FEE: &[u8] = &[
    0, 0xc2, 0x51, 0xa2, 0x69, 0, 0xbe, 0, 0xc2, 0x94, 0x76, 0, 0xa2, 0x69,
    4, 0x00, 0xca, 0x9a, 0x3b, 0xa1, 0x69,
];
type RuleResult<T> = Result<T, &'static str>;
struct Reader<'a> {
    script: &'a [u8],
    at: usize,
    maximum_fee: u64,
}
impl<'a> Reader<'a> {
    fn new(script: &'a [u8]) -> Self {
        Self { script, at: 0, maximum_fee: 10_000_000 }
    }
    fn take(&mut self, n: usize) -> RuleResult<&'a [u8]> {
        let bytes = self
            .script
            .get(self.at..self.at.checked_add(n).ok_or("Invalid rule length")?)
            .ok_or("Truncated vault rule")?;
        self.at += n;
        Ok(bytes)
    }
    fn starts(&self, expected: &[u8]) -> bool {
        self.script[self.at..].starts_with(expected)
    }
    fn expect(&mut self, expected: &[u8]) -> RuleResult<()> {
        if self.take(expected.len())? != expected {
            return Err("Unknown or altered vault rule");
        }
        Ok(())
    }
    fn data(&mut self) -> RuleResult<&'a [u8]> {
        let op = self.take(1)?[0];
        let n = match op {
            1..=75 => op as usize,
            0x4c => {
                let n = self.take(1)?[0] as usize;
                if n <= 75 {
                    return Err("Nonminimal data push");
                }
                n
            }
            0x4d => {
                let n = u16::from_le_bytes(self.take(2)?.try_into().unwrap()) as usize;
                if n <= 255 {
                    return Err("Nonminimal data push");
                }
                n
            }
            _ => return Err("Expected canonical data push"),
        };
        self.take(n)
    }
    fn integer(&mut self) -> RuleResult<u64> {
        let op = self.take(1)?[0];
        if (0x51..=0x60).contains(&op) {
            return Ok((op - 0x50) as u64);
        }
        if !(1..=6).contains(&op) {
            return Err("Invalid positive DAA integer");
        }
        let bytes = self.take(op as usize)?;
        let last = bytes[bytes.len() - 1];
        if last & 0x80 != 0
            || (last & 0x7f == 0 && (bytes.len() == 1 || bytes[bytes.len() - 2] & 0x80 == 0))
            || (bytes.len() == 1 && bytes[0] <= 16)
        {
            return Err("Nonminimal or negative DAA integer");
        }
        let mut value = 0;
        for (i, b) in bytes.iter().enumerate() {
            value |= (*b as u64) << (8 * i);
        }
        if value == 0 {
            return Err("Zero DAA integer");
        }
        Ok(value)
    }
    fn fee(&mut self) -> RuleResult<bool> {
        if self.starts(CURRENT_FEE) {
            self.expect(CURRENT_FEE)?;
            self.maximum_fee = 1_000_000_000;
            return Ok(true);
        }
        let corrected = self.starts(CORRECTED_FEE);
        self.expect(if corrected { CORRECTED_FEE } else { LEGACY_FEE })?;
        self.maximum_fee = 10_000_000;
        Ok(corrected)
    }
    fn done(&self) -> RuleResult<()> {
        if self.at != self.script.len() {
            return Err("Unexpected trailing vault rules");
        }
        Ok(())
    }
}
fn valid_key(key: &[u8]) -> bool {
    if key.len() != 32 {
        return false;
    }
    let mut sec1 = [0u8; 33];
    sec1[0] = 2;
    sec1[1..].copy_from_slice(key);
    k256::PublicKey::from_sec1_bytes(&sec1).is_ok()
}
fn p2pk_destination(script: &[u8]) -> bool {
    script.len() == 36
        && script[..3] == [0, 0, 0x20]
        && script[35] == 0xac
        && valid_key(&script[3..35])
}
fn address<'a>(reader: &mut Reader<'a>) -> RuleResult<&'a [u8]> {
    let value = reader.data()?;
    if !p2pk_destination(value) {
        return Err("Invalid vault destination");
    }
    Ok(value)
}
fn prefix<'a>(reader: &mut Reader<'a>) -> RuleResult<(&'a [u8], Option<&'a [u8]>)> {
    let recovery = if reader.starts(&[0x63]) {
        reader.expect(&[0x63])?;
        let recovery = address(reader)?;
        reader.expect(&[0x7c, 0x78, 0x53, 1, 35, 0x7f, 0xad, 0x67])?;
        Some(recovery)
    } else {
        None
    };
    reader.expect(&[32])?;
    let owner = reader.take(32)?;
    reader.expect(&[0xad])?;
    if !valid_key(owner) {
        return Err("Invalid owner key");
    }
    if recovery.is_some_and(|r| &r[3..35] == owner) {
        return Err("Recovery key equals owner");
    }
    Ok((owner, recovery))
}
fn pending_suffix(reader: &mut Reader<'_>) -> RuleResult<(u64, bool, u64)> {
    let delay = reader.integer()?;
    if delay > u32::MAX as u64 {
        return Err("Invalid relative DAA delay");
    }
    reader.expect(&[0xb1, 0x68])?;
    reader.expect(COUNTS)?;
    reader.expect(AUTH)?;
    let corrected = reader.fee()?;
    reader.expect(&[0, 0xc3, 0x88, 0x51])?;
    reader.done()?;
    Ok((delay, corrected, reader.maximum_fee))
}

pub fn decode_script(script: &[u8], action: u8) -> RuleResult<ScriptSigner<'_>> {
    if script.len() > 520 {
        return Err("Vault redeem exceeds consensus push limit");
    }
    let mut r = Reader::new(script);
    let mut result = ScriptSigner {
        key: [0; 32],
        sequence: 0,
        locktime: 0,
        destination: None,
        delay_daa: 0,
        version: 0,
        maximum_fee: 0,
        approved: [None; 5],
        pending: None,
    };
    if action == 1 {
        let (owner, recovery) = prefix(&mut r)?;
        if recovery.is_some() {
            return Err("Unknown time-lock prefix");
        }
        let lock = r.integer()?;
        if lock >= 500_000_000_000 {
            return Err("Invalid absolute DAA lock");
        }
        r.expect(&[0xb0])?;
        if r.data()?.len() != 8 {
            return Err("Invalid time-lock nonce");
        }
        r.expect(&[0x75])?;
        r.expect(COUNTS)?;
        let corrected = r.fee()?;
        r.expect(&[0, 0xc3])?;
        let destination = address(&mut r)?;
        r.expect(&[0x88, 0x51])?;
        r.done()?;
        result.key = owner.try_into().unwrap();
        result.locktime = lock;
        result.destination = Some(destination);
        result.maximum_fee = r.maximum_fee;
        result.version = if r.maximum_fee == 1_000_000_000 { 3 } else if corrected { 2 } else { 1 };
        return Ok(result);
    }
    if !(2..=6).contains(&action) {
        return Err("Unsupported vault action");
    }
    let (owner, recovery) = prefix(&mut r)?;
    let (delay, corrected, maximum_fee) = if action == 5 || action == 6 {
        if recovery.is_none() {
            return Err("Unknown pending prefix");
        }
        let destination = address(&mut r)?;
        let values = pending_suffix(&mut r)?;
        if action == 5 {
            result.sequence = values.0;
            result.destination = Some(destination);
        }
        values
    } else {
        r.expect(&[0x63])?;
        let mut count = 0;
        while r.starts(&[0, 0xc3]) {
            if count == 5 {
                return Err("Too many approved addresses");
            }
            r.expect(&[0, 0xc3])?;
            let value = address(&mut r)?;
            if result.approved[..count].contains(&Some(value)) {
                return Err("Duplicate approved address");
            }
            result.approved[count] = Some(value);
            r.expect(&[0x87])?;
            if count > 0 {
                r.expect(&[0x9b])?;
            }
            count += 1;
        }
        if count == 0 {
            return Err("Missing approved addresses");
        }
        r.expect(&[0x69, 0, 0xc3, 0x67, 0x82, 1, 36, 0x88])?;
        let pending_prefix = r.data()?;
        let mut p = Reader::new(pending_prefix);
        let (pending_owner, pending_recovery) = prefix(&mut p)?;
        p.done()?;
        if pending_owner != owner
            || pending_recovery.is_none()
            || (recovery.is_some() && recovery != pending_recovery)
        {
            return Err("Pending signer rules differ");
        }
        r.expect(&[0x7c, 1, 36, 0x7c, 0x7e, 0x7e])?;
        let suffix = r.data()?;
        let (delay, pending_corrected, pending_maximum_fee) = pending_suffix(&mut Reader::new(suffix))?;
        r.expect(&[
            0x7e, 0xaa, 4, 0, 0, 0xaa, 0x20, 0x7c, 0x7e, 1, 0x87, 0x7e, 0x68,
        ])?;
        if recovery.is_some() {
            r.expect(&[0x68])?;
        }
        r.expect(COUNTS)?;
        r.expect(AUTH)?;
        let corrected = r.fee()?;
        r.expect(&[0, 0xc3, 0x88, 0x51])?;
        r.done()?;
        if r.maximum_fee != pending_maximum_fee
            || corrected != pending_corrected
            || (corrected && recovery.is_none())
            || (corrected && result.approved.contains(&pending_recovery))
        {
            return Err("Inconsistent vault policy");
        }
        result.pending = Some((pending_prefix, suffix));
        (delay, corrected, r.maximum_fee)
    };
    result.delay_daa = delay;
    result.maximum_fee = maximum_fee;
    result.version = if maximum_fee == 1_000_000_000 { 4 } else if corrected { 3 } else { 2 };
    if action == 4 || action == 6 {
        let recovery = recovery.ok_or("Immediate recovery is absent from this legacy vault")?;
        result.key = recovery[3..35].try_into().unwrap();
        result.destination = Some(recovery);
    } else {
        result.key = owner.try_into().unwrap();
    }
    Ok(result)
}

pub fn check_output(
    signer: &ScriptSigner<'_>,
    action: u8,
    output: &[u8],
    pending_destination: Option<&[u8]>,
) -> bool {
    if action != 3 && pending_destination.is_some() {
        return false;
    }
    if action == 2 {
        return signer.approved.iter().flatten().any(|a| &a[2..] == output);
    }
    if action == 3 {
        let Some(destination) = pending_destination.filter(|s| p2pk_destination(s)) else {
            return false;
        };
        let Some((prefix, suffix)) = signer.pending else {
            return false;
        };
        let hash = pending_hash(prefix, destination, suffix);
        return output.len() == 35
            && output[..2] == [0xaa, 0x20]
            && output[34] == 0x87
            && output[2..34] == hash[..];
    }
    signer.destination.is_some_and(|d| &d[2..] == output)
}
fn pending_hash(prefix: &[u8], destination: &[u8], suffix: &[u8]) -> [u8; 32] {
    let mut state = blake2b_simd::Params::new().hash_length(32).to_state();
    state
        .update(prefix)
        .update(&[36])
        .update(destination)
        .update(suffix);
    state.finalize().as_bytes().try_into().unwrap()
}

/// Reconstruct the exact pending redeem from the saved root and committed address.
pub fn pending_redeem(root: &[u8], destination: &[u8; 36]) -> RuleResult<Vec<u8>> {
    if !p2pk_destination(destination) { return Err("Invalid pending destination"); }
    let signer = decode_script(root, 3)?;
    let (prefix, suffix) = signer.pending.ok_or("Missing pending policy")?;
    Ok([prefix, &[36], destination, suffix].concat())
}

use serde_json::{json, Value};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SigningPath {
    pub action: u8,
    pub chain: u8,
    pub index: u32,
    pub network: u8,
    pub pending_destination: Option<[u8; 36]>,
}

pub(crate) fn action(input: &Value) -> Result<u8, String> {
    let props = &input["proprietaries"];
    let path = props["protectedVaultV2Path"].as_str();
    if props["timeLockedClaim"].as_bool() == Some(true) {
        if path.is_some() {
            return Err("Conflicting vault signing actions".into());
        }
        return Ok(1);
    }
    match path {
        Some("approved") => Ok(2),
        Some("beginDelay") => Ok(3),
        Some("emergency") => Ok(4),
        Some("mature") => Ok(5),
        Some("cancel") => Ok(6),
        _ => Err("Unsupported vault signing action".into()),
    }
}

pub(crate) fn pending_destination(input: &Value) -> Result<Option<[u8; 36]>, String> {
    if action(input)? != 3 {
        return Ok(None);
    }
    let address = input["proprietaries"]["protectedVaultV2Destination"]
        .as_str()
        .ok_or("Missing delayed destination")?;
    let (kind, payload) = crate::address::decode_address(address)?;
    if kind != 0 || payload.len() != 32 {
        return Err("Invalid delayed destination".into());
    }
    let mut spk = [0u8; 36];
    spk[2] = 32;
    spk[3..35].copy_from_slice(&payload);
    spk[35] = 0xac;
    Ok(Some(spk))
}

pub fn input_context(input: &Value) -> Result<Option<SigningPath>, String> {
    let Some(value) = input["proprietaries"].get("vaultSigningPath") else {
        return Ok(None);
    };
    if value.as_object().map(|o| o.len()) != Some(4) {
        return Err("Invalid vault signing context".into());
    }
    let path = SigningPath {
        pending_destination: pending_destination(input)?,
        network: value["network"]
            .as_u64()
            .and_then(|v| u8::try_from(v).ok())
            .filter(|v| *v <= 1)
            .ok_or("Invalid vault network")?,
        action: value["action"]
            .as_u64()
            .and_then(|v| u8::try_from(v).ok())
            .ok_or("Invalid vault action")?,
        chain: value["chain"]
            .as_u64()
            .and_then(|v| u8::try_from(v).ok())
            .ok_or("Invalid vault chain")?,
        index: value["index"]
            .as_u64()
            .and_then(|v| u32::try_from(v).ok())
            .ok_or("Invalid vault index")?,
    };
    if path.action != action(input)? || path.chain > 1 || path.index >= 0x8000_0000 {
        return Err("Vault signing context does not match its path".into());
    }
    if let Some(destination) = input["proprietaries"]["protectedVaultV2Destination"].as_str() {
        let prefix = if path.network == 0 {
            "kaspa:"
        } else {
            "kaspatest:"
        };
        if !destination.starts_with(prefix) {
            return Err("Vault destination network mismatch".into());
        }
    }
    let redeem = hex::decode(
        input["redeemScript"]
            .as_str()
            .ok_or("Missing vault redeem")?,
    )
    .map_err(|e| e.to_string())?;
    let signer = decode_script(&redeem, path.action)?;
    let (version, spk) = crate::pskt::parse_spk_hex(
        input["utxoEntry"]["scriptPublicKey"]
            .as_str()
            .ok_or("Missing vault input script")?,
    )?;
    if version != 0 || spk != crate::kspt::protected_vault_p2sh_script(&redeem) {
        return Err("Vault signing redeem does not match its input".into());
    }
    if path.action != 1
        && input["proprietaries"]["protectedVaultV2Signer"].as_str()
            != Some(hex::encode(signer.key).as_str())
    {
        return Err("Vault path signer does not match its redeem".into());
    }
    Ok(Some(path))
}

pub fn prepare(
    wire: &str,
    chain: u32,
    index: u32,
    network: &str,
    kpub: &str,
) -> Result<String, String> {
    let network = match network {
        "mainnet" => 0,
        "testnet-10" => 1,
        _ => return Err("Unsupported vault network".into()),
    };
    if chain > 1 || index >= 0x8000_0000 {
        return Err("Invalid non-hardened vault signing path".into());
    }
    let policy = crate::vault_policy::validate(wire)?;
    if policy.actual_fee == 0 {
        return Err("Vault fee exceeds its signing limit".into());
    }
    let mut object = crate::vault_policy::decode(wire)?;
    if object["inputs"].as_array().map(Vec::len) != Some(1)
        || object["outputs"].as_array().map(Vec::len) != Some(1)
    {
        return Err("Vault signing requires one input and one output".into());
    }
    if object["global"]["proprietaries"]["kasSignerKSPTV4"].as_bool() == Some(true)
        || object["inputs"][0]["proprietaries"]
            .get("stealthTweak")
            .is_some()
    {
        return Err("Vault signing cannot use standard-send or stealth signing context".into());
    }
    let selected_action = action(&object["inputs"][0])?;
    let redeem = hex::decode(
        object["inputs"][0]["redeemScript"]
            .as_str()
            .ok_or("Missing vault redeem")?,
    )
    .map_err(|e| e.to_string())?;
    let signer = decode_script(&redeem, selected_action)?;
    if policy.actual_fee > signer.maximum_fee { return Err("Vault fee exceeds its signing limit".into()); }
    let derived = crate::bip32::ExtPubKey::from_kpub(kpub)?
        .derive_child(chain)?
        .derive_child(index)?;
    if derived.x_only_bytes() != signer.key {
        return Err("Selected account or path does not match the covenant signer".into());
    }

    if object["inputs"][0]["sequence"].as_u64() != Some(signer.sequence)
        || object["global"]["fallbackLockTime"].as_u64().unwrap_or(0) != signer.locktime
    {
        return Err("Vault sequence or locktime does not match its signing action".into());
    }
    let (version, script) = crate::pskt::parse_spk_hex(
        object["outputs"][0]["scriptPublicKey"]
            .as_str()
            .ok_or("Missing vault destination")?,
    )?;
    let destination = pending_destination(&object["inputs"][0])?;
    if version != 0
        || !check_output(
            &signer,
            selected_action,
            &script,
            destination.as_ref().map(|d| d.as_slice()),
        )
    {
        return Err("Vault destination does not match its signing action".into());
    }
    let input = &mut object["inputs"][0];
    if input["partialSigs"]
        .as_object()
        .map(|o| !o.is_empty())
        .unwrap_or(true)
    {
        return Err("Vault hardware signing requires an unsigned input".into());
    }
    let selected =
        json!({"action": selected_action, "chain": chain, "index": index, "network":network});
    if let Some(existing) = input["proprietaries"].get("vaultSigningPath") {
        if existing != &selected {
            return Err("Refusing to replace a vault signing context".into());
        }
    }
    input["proprietaries"]["vaultSigningPath"] = selected;
    input_context(input)?.ok_or("Missing prepared vault signing context")?;
    let mut bytes = b"PSKB".to_vec();
    bytes.extend_from_slice(
        hex::encode(serde_json::to_vec(&vec![object]).map_err(|e| e.to_string())?).as_bytes(),
    );
    Ok(hex::encode(bytes))
}

/// Decode a *candidate* external delay-start destination. The trusted caller
/// supplies the saved root script and must separately verify transaction body,
/// ancestry, acceptance and the live pending outpoint. This does not authenticate
/// the signature or establish that any funds exist.
///
/// Unlike request encoding, discovery accepts every push encoding and false
/// representation accepted by the pinned engine, so alternate encodings or
/// sighash modes cannot conceal a withdrawal from the scanner.
pub fn pending_candidate(root: &[u8], unlocking: &[u8], output: &[u8]) -> RuleResult<[u8; 36]> {
    use std::borrow::Cow;
    let signer = decode_script(root, 3)?;
    let mut reader = Reader::new(unlocking);
    let mut stack: Vec<Cow<'_, [u8]>> = Vec::new();
    while reader.at < unlocking.len() {
        if stack.len() == 5 { return Err("Unexpected extra unlocking value"); }
        let opcode = reader.take(1)?[0];
        let value = match opcode {
            0 => Cow::Borrowed(&[][..]),
            1..=75 | 0x4c..=0x4e => {
                let length = match opcode {
                    1..=75 => opcode as usize,
                    0x4c => reader.take(1)?[0] as usize,
                    0x4d => u16::from_le_bytes(reader.take(2)?.try_into().unwrap()) as usize,
                    _ => u32::from_le_bytes(reader.take(4)?.try_into().unwrap()) as usize,
                };
                // crypto/txscript/src/lib.rs MAX_SCRIPT_ELEMENT_SIZE.
                if length > 1_000_000 { return Err("Unlocking element exceeds consensus limit"); }
                Cow::Borrowed(reader.take(length)?)
            }
            0x4f => Cow::Owned(vec![0x81]),
            0x51..=0x60 => Cow::Owned(vec![opcode - 0x50]),
            _ => return Err("Unlocking script is not push-only"),
        };
        stack.push(value);
    }
    let recovery_selector = root.first() == Some(&0x63);
    if stack.len() != if recovery_selector { 5 } else { 4 } {
        return Err("Not a delay-start unlocking stack");
    }
    if stack.pop().unwrap().as_ref() != root { return Err("Unlocking redeem differs from saved vault"); }
    let is_false = |value: &[u8]| value.iter().enumerate()
        .all(|(i, b)| *b == 0 || (i + 1 == value.len() && *b == 0x80));
    if recovery_selector && !is_false(&stack.pop().unwrap()) { return Err("Recovery is not delay creation"); }
    let signature = stack.pop().unwrap();
    if signature.len() != 65 || ![1, 2, 4, 0x81, 0x82, 0x84].contains(&signature[64]) {
        return Err("Unknown Schnorr unlocking signature format");
    }
    if !is_false(&stack.pop().unwrap()) { return Err("Approved withdrawal is not delay creation"); }
    let destination: [u8; 36] = stack.pop().unwrap().as_ref().try_into()
        .map_err(|_| "Invalid committed destination length")?;
    if !check_output(&signer, 3, output, Some(&destination)) {
        return Err("Pending output does not commit to the discovered destination");
    }
    Ok(destination)
}
