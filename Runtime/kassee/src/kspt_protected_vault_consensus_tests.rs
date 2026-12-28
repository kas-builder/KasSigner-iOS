#![cfg(test)]

use kaspa_consensus_core::{
    hashing::{
        sighash::{calc_schnorr_signature_hash, SigHashReusedValuesUnsync},
        sighash_type::SIG_HASH_ALL,
    },
    subnets::SubnetworkId,
    tx::{
        CovenantBinding, GenesisCovenantGroup, MutableTransaction, PopulatedTransaction,
        ScriptPublicKey, Transaction, TransactionInput, TransactionOutpoint, TransactionOutput,
        UtxoEntry,
    },
};
use kaspa_hashes::Hash;
use kaspa_txscript::{
    caches::Cache,
    covenants::CovenantsContext,
    opcodes::codes::{OpFalse, OpTrue},
    pay_to_script_hash_script,
    script_builder::ScriptBuilder,
    EngineCtx, EngineFlags, TxScriptEngine,
};
use kaspa_txscript_errors::TxScriptError;
use kassee_web::{
    build_protected_vault_pending_script, build_protected_vault_pending_script_v3,
    build_protected_vault_pending_script_with_recovery, build_protected_vault_script,
    build_protected_vault_script_v3, build_protected_vault_script_with_destinations,
    build_protected_vault_script_with_recovery, build_time_locked_destination_script,
    build_time_locked_destination_script_v2,
};
use secp256k1::{Keypair, Message, SecretKey};

const INPUT_VALUE: u64 = 500_000_000;
const FEE: u64 = 100_000;
const MAX_FEE: u64 = 200_000;
const DELAY_DAA: u64 = 600;
const UNLOCK_DAA: u64 = 10_000;

fn recovery_keypair() -> Keypair {
    Keypair::from_secret_key(
        secp256k1::SECP256K1,
        &SecretKey::from_slice(&[31; 32]).unwrap(),
    )
}

#[test]
fn versioned_transaction_builders_sign_and_execute_both_contract_generations() {
    // Public test vector, with distinct derivation keys for the signing paths.
    let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    let key = |index| {
        let secret = kassee_web::testnet_test_vector_private_key(mnemonic, 0, index).unwrap();
        Keypair::from_secret_key(secp256k1::SECP256K1, &SecretKey::from_slice(&secret).unwrap())
    };
    let owner = key(0).x_only_public_key().0.serialize();
    let recovery = key(1).x_only_public_key().0.serialize();
    let recovery_spk = p2pk_spk_from_key(&recovery);
    let approved_spk = p2pk_spk_from_key(&key(2).x_only_public_key().0.serialize());
    let destination_spk = p2pk_spk_from_key(&key(3).x_only_public_key().0.serialize());
    let address = |spk: &ScriptPublicKey| kassee_web::encode_p2pk_address(
        &hex::encode(&versioned(spk)[3..35]), Some("testnet-10".into())).unwrap();
    let approved = address(&approved_spk);
    let destination = address(&destination_spk);
    let recovery_address = address(&recovery_spk);
    let approved_json = serde_json::to_string(&vec![&approved]).unwrap();
    let covenant_id = Hash::from_u64_word(42);
    let fee = 500_000;
    let cap = 10_000_000;
    let utxo = |entry: &UtxoEntry, amount| serde_json::json!({
        "tx_id": Hash::from_u64_word(1).to_string(), "index": 0, "amount": amount,
        "script_public_key": entry.script_public_key.script(),
        "block_daa_score": 1_000, "covenant_id": covenant_id.to_string(),
    }).to_string();
    for version in [2, 3] {
        let amount = if version == 3 { 10_100_000 } else { 30_000_000 };
        let script = if version == 3 {
            build_protected_vault_script_v3(&owner, &[versioned(&approved_spk)],
                &versioned(&recovery_spk), DELAY_DAA, cap).unwrap()
        } else {
            build_protected_vault_script_with_recovery(&owner, &[versioned(&approved_spk)],
                &versioned(&recovery_spk), DELAY_DAA, cap, true).unwrap()
        };
        let pending = if version == 3 {
            build_protected_vault_pending_script_v3(&owner, &versioned(&destination_spk),
                &versioned(&recovery_spk), DELAY_DAA, cap).unwrap()
        } else {
            build_protected_vault_pending_script_with_recovery(&owner, &versioned(&destination_spk),
                &versioned(&recovery_spk), DELAY_DAA, cap).unwrap()
        };
        let entry = UtxoEntry::new(amount, pay_to_script_hash_script(&script), 1_000, false, Some(covenant_id));
        for (path, target, output, signer_index) in [
            ("approved", &approved, approved_spk.clone(), 0),
            ("emergency", &recovery_address, recovery_spk.clone(), 1),
            ("beginDelay", &destination, pay_to_script_hash_script(&pending), 0),
        ] {
            let wire = kassee_web::create_protected_vault_versioned_spend_pskb(&utxo(&entry, amount),
                &hex::encode(owner), &approved_json, &recovery_address, target, DELAY_DAA,
                true, path, fee, version).unwrap();
            let signed = kassee_web::sign_testnet10_vault_v2_pskb(&wire, mnemonic, 0, signer_index).unwrap();
            assert!(kassee_web::pskt_verify_protected_vault_approved_signature(&signed).unwrap());
            let mut tx = transaction(output, amount - fee, 0, covenant_id);
            tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&signed).unwrap();
            tx.finalize();
            assert_policy_matches_production(&wire, &signed, &tx, &entry);
            assert!(run_vm(&tx, &entry).is_ok(), "version {version}, path {path}");
            if path != "beginDelay" { assert_recipient_can_spend_terminal_output(&tx, if path == "approved" { 2 } else { 1 }); }
            else { assert_external_pending_candidate(&tx, &entry, &script, &versioned(&destination_spk)); }
        }
        let entry = UtxoEntry::new(amount - fee, pay_to_script_hash_script(&pending), 1_000, false, Some(covenant_id));
        for (path, output, sequence, signer_index) in [
            ("mature", destination_spk.clone(), DELAY_DAA, 0),
            ("cancel", recovery_spk.clone(), 0, 1),
        ] {
            let wire = kassee_web::create_protected_vault_versioned_pending_spend_pskb(
                &utxo(&entry, amount - fee), &hex::encode(owner), &recovery_address,
                &destination, DELAY_DAA, path, fee, version).unwrap();
            let signed = kassee_web::sign_testnet10_vault_v2_pskb(&wire, mnemonic, 0, signer_index).unwrap();
            assert!(kassee_web::pskt_verify_protected_vault_approved_signature(&signed).unwrap());
            let mut tx = transaction(output, amount - 2 * fee, sequence, covenant_id);
            tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&signed).unwrap();
            tx.finalize();
            assert_policy_matches_production(&wire, &signed, &tx, &entry);
            assert!(run_vm(&tx, &entry).is_ok(), "version {version}, path {path}");
            assert_recipient_can_spend_terminal_output(&tx, if path == "mature" { 3 } else { 1 });
        }
    }
    for version in [1, 2] {
        let amount = if version == 2 { 5_000_000 } else { 30_000_000 };
        let script = if version == 2 {
            build_time_locked_destination_script_v2(&owner, &versioned(&destination_spk), UNLOCK_DAA, cap, &[3; 8]).unwrap()
        } else {
            build_time_locked_destination_script(&owner, &versioned(&destination_spk), UNLOCK_DAA, cap, &[3; 8]).unwrap()
        };
        let entry = UtxoEntry::new(amount, pay_to_script_hash_script(&script), 1_000, false, Some(covenant_id));
        let wire = kassee_web::create_time_locked_claim_pskb_versioned(&utxo(&entry, amount),
            &hex::encode(owner), &destination, UNLOCK_DAA, &hex::encode([3; 8]), fee, version).unwrap();
        let signed = kassee_web::sign_testnet10_time_locked_claim_pskb(&wire, mnemonic, 0).unwrap();
        assert!(kassee_web::pskt_verify_protected_vault_approved_signature(&signed).unwrap());
        let mut tx = transaction(destination_spk.clone(), amount - fee, 0, covenant_id);
        tx.lock_time = UNLOCK_DAA;
        tx.outputs[0].covenant = None;
        tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&signed).unwrap();
        tx.finalize();
        assert_policy_matches_production(&wire, &signed, &tx, &entry);
        assert!(run_vm(&tx, &entry).is_ok(), "time-lock version {version}");
        assert_recipient_can_spend_terminal_output(&tx, 3);
    }
}

// A linked second transaction consumes the actual terminal output/outpoint.
// Its ordinary signature must work with the real tagged UTXO and no new binding.
fn assert_recipient_can_spend_terminal_output(parent: &Transaction, recipient_index: u32) {
    let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    let output = &parent.outputs[0];
    let entry = UtxoEntry::new(output.value, output.script_public_key.clone(), 2_000, false,
        output.covenant.as_ref().map(|c| c.covenant_id));
    let outpoint = TransactionOutpoint::new(parent.id(), 0);
    let target = p2pk_spk_from_key(&recovery_keypair().x_only_public_key().0.serialize());
    let amount = output.value - 100_000;
    let object = serde_json::json!([{
        "global":{"version":0,"txVersion":0,"inputCount":1,"outputCount":1,"fallbackLockTime":0,"proprietaries":{}},
        "inputs":[{"utxoEntry":{"amount":entry.amount,"scriptPublicKey":hex::encode(versioned(&entry.script_public_key)),
            "blockDaaScore":entry.block_daa_score,"isCoinbase":false,"covenantId":entry.covenant_id.map(|id|id.to_string())},
            "previousOutpoint":{"transactionId":parent.id().to_string(),"index":0},"sequence":0,"sigOpCount":1,
            "sighashType":1,"partialSigs":{},"redeemScript":null,
            "proprietaries":{"kasSignerDerivation":{"chain":"receive","index":recipient_index}}}],
        "outputs":[{"amount":amount,"scriptPublicKey":hex::encode(versioned(&target)),"proprietaries":{}}]
    }]);
    let mut wire = b"PSKB".to_vec();
    wire.extend_from_slice(hex::encode(serde_json::to_vec(&object).unwrap()).as_bytes());
    let signed = kassee_web::sign_testnet10_funding_pskb(&hex::encode(wire), mnemonic).unwrap();
    kassee_web::verify_standard_p2pk_signatures_native(&signed).unwrap();
    let input = TransactionInput::new(outpoint, kassee_web::finalized_v2_sigscript_native(&signed).unwrap(), 0, 1);
    let next = Transaction::new(0, vec![input], vec![TransactionOutput::new(amount, target)],
        0, SubnetworkId::default(), 0, vec![]);
    assert!(run_vm(&next, &entry).is_ok(), "Recipient cannot spend terminal vault output");
    let mut wrong = next.clone();
    wrong.inputs[0].signature_script[1] ^= 1;
    wrong.finalize();
    assert!(run_vm(&wrong, &entry).is_err(), "Bad recipient signature must fail");
}

fn assert_external_pending_candidate(tx: &Transaction, entry: &UtxoEntry, root: &[u8], destination: &[u8]) {
    let original = &tx.inputs[0].signature_script;
    let output = tx.outputs[0].script_public_key.script();
    let inspect = |script: &[u8], output: &[u8]| kassee_web::inspect_pending_candidate_native(root, script, output);
    assert_eq!(inspect(original, output).unwrap(), destination);
    // OP_PUSHDATA4 and nonminimal OP_PUSHDATA1 both preserve the real VM stack.
    assert_eq!(original[0], 36);
    for header in [vec![0x4c, 36], vec![0x4d, 36, 0], vec![0x4e, 36, 0, 0, 0]] {
        let mut alternative = header;
        alternative.extend_from_slice(&original[1..]);
        let mut altered_tx = tx.clone();
        altered_tx.inputs[0].signature_script = alternative.clone();
        altered_tx.finalize();
        assert!(run_vm(&altered_tx, entry).is_ok(), "Push encoding must execute in pinned engine");
        assert_eq!(inspect(&alternative, output).unwrap(), destination);
    }
    // Negative zero is false under the pinned engine's stack boolean rules.
    let mut negative_zero = original[..37].to_vec();
    assert_eq!(original[37], 0);
    negative_zero.extend_from_slice(&[1, 0x80]);
    negative_zero.extend_from_slice(&original[38..]);
    let mut altered_tx = tx.clone();
    altered_tx.inputs[0].signature_script = negative_zero.clone();
    altered_tx.finalize();
    assert!(run_vm(&altered_tx, entry).is_ok());
    assert_eq!(inspect(&negative_zero, output).unwrap(), destination);
    for kind in [1, 2, 4, 0x81, 0x82, 0x84] {
        // A candidate decoder must not filter valid sighash modes. These bytes
        // are intentionally not authenticated here; acceptance is a later gate.
        let mut alternative = original.clone();
        assert_eq!(alternative[38], 65);
        alternative[103] = kind;
        assert_eq!(inspect(&alternative, output).unwrap(), destination);
    }
    for malformed in [vec![], original[..original.len()-1].to_vec(), [vec![0x61], original.clone()].concat(),
        [vec![0], original.clone()].concat(), vec![0x4e, 0xff, 0xff, 0xff, 0xff]] {
        assert!(inspect(&malformed, output).is_err());
    }
    let mut wrong = output.to_vec(); wrong[2] ^= 1;
    assert!(inspect(original, &wrong).is_err());
    let mut wrong = original.clone(); wrong[1] ^= 1;
    assert!(inspect(&wrong, output).is_err());
    let mut wrong = original.clone(); wrong[37] = 0x51;
    assert!(inspect(&wrong, output).is_err());
}

fn discovery_body(tx: &Transaction) -> serde_json::Value {
    serde_json::json!({"version":tx.version,"lockTime":tx.lock_time,"subnetworkId":hex::encode(tx.subnetwork_id),
        "gas":tx.gas,"payload":hex::encode(&tx.payload),
        "inputs":tx.inputs.iter().map(|i|serde_json::json!({"previousOutpoint":{
            "transactionId":i.previous_outpoint.transaction_id.to_string(),"index":i.previous_outpoint.index},
            "sequence":i.sequence.to_string(),"signatureScript":hex::encode(&i.signature_script)})).collect::<Vec<_>>(),
        "outputs":tx.outputs.iter().map(|o|serde_json::json!({"amount":o.value,"scriptPublicKey":{
            "version":o.script_public_key.version(),"scriptPublicKey":hex::encode(o.script_public_key.script())},
            "covenant":o.covenant.as_ref().map(|c|serde_json::json!({"authorizingInput":c.authorizing_input,"covenantId":c.covenant_id.to_string()}))})).collect::<Vec<_>>()})
}

#[test]
fn discovery_transaction_ids_match_pinned_v0_and_v1_hashing() {
    for version in [0,1] {
        for sequence in [0,1,u64::MAX] {
            for payload in [vec![],vec![1,2,3,4,255]] {
                let mut tx = transaction(p2pk_spk(11), INPUT_VALUE-FEE, sequence, Hash::from_u64_word(42));
                tx.version=version;tx.lock_time=12345;tx.payload=payload;
                tx.inputs.push(TransactionInput::new(TransactionOutpoint::new(Hash::from_u64_word(5),7),vec![9;65],u64::MAX,1));
                tx.outputs.push(TransactionOutput::new(100_000,p2pk_spk(12)));
                if version==0 {tx.outputs[0].covenant=None;}
                tx.finalize();
                assert_eq!(kassee_web::discovery_transaction_id_native(&discovery_body(&tx).to_string()).unwrap(),tx.id().to_string());
                let mut body=discovery_body(&tx);body["inputs"][0]["sequence"]=serde_json::json!(sequence);
                assert_eq!(kassee_web::discovery_transaction_id_native(&body.to_string()).unwrap(),tx.id().to_string());
                body.as_object_mut().unwrap().remove("lockTime");
                assert!(kassee_web::discovery_transaction_id_native(&body.to_string()).is_err());
            }
        }
    }
    if let Ok(path)=std::env::var("KASSIGNER_PUBLIC_BLOCK") {
        let block:serde_json::Value=serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        let mut checked=0;
        for tx in block["transactions"].as_array().unwrap() {
            if tx["inputs"].as_array().is_some_and(|i| !i.is_empty()) {
                assert_eq!(kassee_web::discovery_transaction_id_native(&tx.to_string()).unwrap(),
                    tx["verboseData"]["transactionId"].as_str().unwrap());
                checked+=1;
            }
        }
        assert!(checked>0,"Live fixture must contain non-coinbase transactions");
        println!("Verified {checked} public live Testnet transaction bodies");
    }

}

#[test]
fn actual_time_lock_builder_claim_is_discoverable_without_output_covenant() {
    let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    let secret = kassee_web::testnet_test_vector_private_key(mnemonic, 0, 0).unwrap();
    let owner = Keypair::from_secret_key(secp256k1::SECP256K1, &SecretKey::from_slice(&secret).unwrap());
    let owner_key = owner.x_only_public_key().0.serialize();
    let destination_key = recovery_keypair().x_only_public_key().0.serialize();
    let destination = p2pk_spk_from_key(&destination_key);
    let address = kassee_web::encode_p2pk_address(&hex::encode(destination_key),Some("testnet-10".into())).unwrap();
    for version in [1,2] {
        let root = if version == 1 {
            build_time_locked_destination_script(&owner_key,&versioned(&destination),UNLOCK_DAA,10_000_000,&[3;8]).unwrap()
        } else {
            build_time_locked_destination_script_v2(&owner_key,&versioned(&destination),UNLOCK_DAA,10_000_000,&[3;8]).unwrap()
        };
        let mut parent = transaction(pay_to_script_hash_script(&root),INPUT_VALUE,0,Hash::from_u64_word(42));
        parent.outputs[0].covenant=None;
        parent.populate_genesis_covenants(&[GenesisCovenantGroup::new(0,vec![0])]).unwrap(); parent.finalize();
        let covenant=parent.outputs[0].covenant.as_ref().unwrap().covenant_id;
        let entry=UtxoEntry::new(INPUT_VALUE,parent.outputs[0].script_public_key.clone(),1000,false,Some(covenant));
        let source=serde_json::json!({"tx_id":parent.id().to_string(),"index":0,"amount":INPUT_VALUE,
            "script_public_key":entry.script_public_key.script(),"block_daa_score":1000,"covenant_id":covenant.to_string()});
        let wire=kassee_web::create_time_locked_claim_pskb_versioned(&source.to_string(),&hex::encode(owner_key),
            &address,UNLOCK_DAA,&hex::encode([3;8]),FEE,version).unwrap();
        let signed=kassee_web::sign_testnet10_time_locked_claim_pskb(&wire,mnemonic,0).unwrap();
        let bytes=hex::decode(&wire).unwrap();
        let object:serde_json::Value=serde_json::from_slice(&hex::decode(&bytes[4..]).unwrap()).unwrap();
        assert!(object[0]["outputs"][0]["covenantBinding"].is_null());
        let mut claim=transaction(destination.clone(),INPUT_VALUE-FEE,0,covenant);
        claim.inputs[0].previous_outpoint=TransactionOutpoint::new(parent.id(),0);
        claim.lock_time=UNLOCK_DAA; claim.outputs[0].covenant=None;
        claim.inputs[0].signature_script=kassee_web::finalized_v2_sigscript_native(&signed).unwrap(); claim.finalize();
        assert!(run_vm(&claim,&entry).is_ok());
        let result=kassee_web::verify_time_locked_terminal_native(&hex::encode(root),&discovery_body(&parent).to_string(),
            &discovery_body(&claim).to_string(),&claim.id().to_string(),&parent.id().to_string(),Some(0),INPUT_VALUE,&covenant.to_string()).unwrap();
        assert_eq!(serde_json::from_str::<serde_json::Value>(&result).unwrap()["outcome"],"timeLockedClaim");
    }
}

#[test]
fn external_time_lock_claim_binds_saved_funding_and_committed_destination() {
    let fixture=Fixture::new();
    let destination=p2pk_spk_from_key(&recovery_keypair().x_only_public_key().0.serialize());
    for version in [1,2] {
        let root=if version==1 {build_time_locked_destination_script(&fixture.owner_pubkey,&versioned(&destination),UNLOCK_DAA,10_000_000,&[3;8]).unwrap()}
            else {build_time_locked_destination_script_v2(&fixture.owner_pubkey,&versioned(&destination),UNLOCK_DAA,10_000_000,&[3;8]).unwrap()};
        let mut parent=transaction(pay_to_script_hash_script(&root),INPUT_VALUE,0,fixture.covenant_id);
        parent.outputs[0].covenant=None;
        parent.populate_genesis_covenants(&[GenesisCovenantGroup::new(0,vec![0])]).unwrap();parent.finalize();
        let covenant=parent.outputs[0].covenant.as_ref().unwrap().covenant_id;
        let entry=UtxoEntry::new(INPUT_VALUE,parent.outputs[0].script_public_key.clone(),1000,false,Some(covenant));
        let mut ambiguous=parent.clone();
        ambiguous.outputs.push(ambiguous.outputs[0].clone());
        for output in &mut ambiguous.outputs { output.covenant=None; }
        ambiguous.populate_genesis_covenants(&[GenesisCovenantGroup::new(0,vec![0,1])]).unwrap();ambiguous.finalize();
        let ambiguous_cov=ambiguous.outputs[0].covenant.as_ref().unwrap().covenant_id;
        let ambiguous_entry=UtxoEntry::new(INPUT_VALUE,ambiguous.outputs[0].script_public_key.clone(),1000,false,Some(ambiguous_cov));
        let mut known_claim=transaction(destination.clone(),INPUT_VALUE-FEE,0,ambiguous_cov);
        known_claim.inputs[0].previous_outpoint=TransactionOutpoint::new(ambiguous.id(),0);
        known_claim.lock_time=UNLOCK_DAA;
        known_claim.outputs[0].covenant=None;
        sign_pending(&mut known_claim,&ambiguous_entry,&fixture.owner,&root);
        assert!(run_vm(&known_claim,&ambiguous_entry).is_ok());
        let verify_index=|index|kassee_web::verify_time_locked_terminal_native(&hex::encode(&root),&discovery_body(&ambiguous).to_string(),
            &discovery_body(&known_claim).to_string(),&known_claim.id().to_string(),&ambiguous.id().to_string(),index,INPUT_VALUE,&ambiguous_cov.to_string());
        assert!(verify_index(None).unwrap_err().contains("not unique"));
        assert!(verify_index(Some(0)).is_ok());
        for fee in [0,FEE] {
            let mut claim=transaction(destination.clone(),INPUT_VALUE-fee,0,covenant);
            claim.inputs[0].previous_outpoint=TransactionOutpoint::new(parent.id(),0);
            claim.lock_time=UNLOCK_DAA;
            claim.outputs[0].covenant=None;
            sign_pending(&mut claim,&entry,&fixture.owner,&root);
            assert!(run_vm(&claim,&entry).is_ok());
            let parent_body=discovery_body(&parent);let body=discovery_body(&claim);
            let verify=|body:&serde_json::Value,id:&str,index,amount,cov:&str|
                kassee_web::verify_time_locked_terminal_native(&hex::encode(&root),&parent_body.to_string(),&body.to_string(),id,
                    &parent.id().to_string(),index,amount,cov);
            for index in [None,Some(0)] {
                let result:serde_json::Value=serde_json::from_str(&verify(&body,&claim.id().to_string(),index,INPUT_VALUE,&covenant.to_string()).unwrap()).unwrap();
                assert_eq!(result["transaction_id"],claim.id().to_string());
                assert_eq!(result["source_outpoint"],format!("{}:0",parent.id()));
                assert_eq!(result["outcome"],"timeLockedClaim");
            }
            let mut tagged = claim.clone();
            tagged.outputs[0].covenant = parent.outputs[0].covenant.clone();
            sign_pending(&mut tagged,&entry,&fixture.owner,&root);
            assert!(run_vm(&tagged,&entry).is_ok());
            assert!(verify(&discovery_body(&tagged),&tagged.id().to_string(),Some(0),INPUT_VALUE,&covenant.to_string()).is_ok());
            assert!(verify(&body,&"00".repeat(32),Some(0),INPUT_VALUE,&covenant.to_string()).is_err());
            assert!(verify(&body,&claim.id().to_string(),Some(1),INPUT_VALUE,&covenant.to_string()).is_err());
            assert!(verify(&body,&claim.id().to_string(),None,INPUT_VALUE+1,&covenant.to_string()).is_err());
            assert!(verify(&body,&claim.id().to_string(),None,INPUT_VALUE,&"00".repeat(32)).is_err());
            for mutation in 0..5 {
                let mut changed=body.clone();
                match mutation {
                    0=>changed["outputs"][0]["scriptPublicKey"]["scriptPublicKey"]=serde_json::json!(hex::encode(fixture.approved_spk.script())),
                    1=>changed["outputs"][0]["covenant"]=serde_json::json!({"authorizingInput":0,"covenantId":"00".repeat(32)}),
                    2=>changed["outputs"][0]["covenant"]=serde_json::json!({"authorizingInput":1,"covenantId":covenant.to_string()}),
                    3=>changed["outputs"][0]["amount"]=serde_json::json!(1),
                    _=>changed["inputs"][0]["previousOutpoint"]["index"]=serde_json::json!(1),
                }
                let id=kassee_web::discovery_transaction_id_native(&changed.to_string()).unwrap();
                assert!(verify(&changed,&id,None,INPUT_VALUE,&covenant.to_string()).is_err(),"time-lock mutation {mutation}");
            }
        }
    }
}

#[test]
fn external_discovery_binds_real_source_and_transition_ids() {
    let fixture=Fixture::new();
    let mut fixtures=Vec::new();
    let recipient = |n| p2pk_spk_from_key(&Keypair::from_secret_key(secp256k1::SECP256K1,
        &SecretKey::from_slice(&[n;32]).unwrap()).x_only_public_key().0.serialize());
    let approved=recipient(32);let destination=recipient(33);let recovery=recipient(31);
    for (version,emergency) in [(2,false),(2,true),(3,true)] {
        let root=if version==3 {build_protected_vault_script_v3(&fixture.owner_pubkey,&[versioned(&approved)],
            &versioned(&recovery),DELAY_DAA,10_000_000).unwrap()}
        else {build_protected_vault_script_with_recovery(&fixture.owner_pubkey,&[versioned(&approved)],
            &versioned(&recovery),DELAY_DAA,10_000_000,emergency).unwrap()};
        let pending=if version==3 {build_protected_vault_pending_script_v3(&fixture.owner_pubkey,
            &versioned(&destination),&versioned(&recovery),DELAY_DAA,10_000_000).unwrap()}
        else {build_protected_vault_pending_script_with_recovery(&fixture.owner_pubkey,
            &versioned(&destination),&versioned(&recovery),DELAY_DAA,10_000_000).unwrap()};
        let mut parent=transaction(pay_to_script_hash_script(&root),INPUT_VALUE,0,fixture.covenant_id);
        parent.payload=vec![1,2,3];parent.outputs[0].covenant=None;
        parent.populate_genesis_covenants(&[GenesisCovenantGroup::new(0,vec![0])]).unwrap();parent.finalize();
        let covenant=parent.outputs[0].covenant.as_ref().unwrap().covenant_id;
        let source=UtxoEntry::new(INPUT_VALUE,parent.outputs[0].script_public_key.clone(),1000,false,Some(covenant));
        let mut spend=transaction(pay_to_script_hash_script(&pending),INPUT_VALUE-FEE,u64::MAX,covenant);
        spend.inputs[0].previous_outpoint=TransactionOutpoint::new(parent.id(),0);
        spend.payload=vec![7,8];spend.lock_time=123;
        sign_v2_vault(&mut spend,&source,&fixture.owner,&root,Some(false),Some(&versioned(&destination)),emergency);
        assert!(run_vm(&spend,&source).is_ok());
        let parent_body=discovery_body(&parent);let body=discovery_body(&spend);
        let verify=|p:&serde_json::Value,s:&serde_json::Value,id:&str|
            kassee_web::verify_external_pending_native(&hex::encode(&root),&p.to_string(),&s.to_string(),id);
        let found:serde_json::Value=serde_json::from_str(&verify(&parent_body,&body,&spend.id().to_string()).unwrap()).unwrap();
        assert_eq!(found["transaction_id"],spend.id().to_string());
        assert_eq!(found["source_outpoint"],format!("{}:0",parent.id()));
        assert_eq!(found["covenant_id"],covenant.to_string());
        assert_eq!(found["amount"],INPUT_VALUE-FEE);
        fixtures.push(serde_json::json!({"root":hex::encode(&root),"parent":parent_body,"spend":body,
            "id":spend.id().to_string(),"expected":found}));
        for (recover,terminal_fee) in [(false,0),(false,FEE),(true,0),(true,FEE)] {
            if recover && !emergency { continue; }
            let recovery_key=Keypair::from_secret_key(secp256k1::SECP256K1,&SecretKey::from_slice(&[31;32]).unwrap());
            let mut terminal=transaction(if recover {recovery.clone()} else {approved.clone()},INPUT_VALUE-terminal_fee,u64::MAX,covenant);
            terminal.inputs[0].previous_outpoint=TransactionOutpoint::new(parent.id(),0);
            sign_v2_vault(&mut terminal,&source,if recover {&recovery_key} else {&fixture.owner},&root,
                if recover {None} else {Some(true)},None,emergency);
            assert!(run_vm(&terminal,&source).is_ok());
            let terminal_body=discovery_body(&terminal);
            let source_id=format!("{}:0",parent.id());
            let verify_root=|p:&serde_json::Value,t:&serde_json::Value,id:&str,source_id:&str|
                kassee_web::verify_root_terminal_native(&hex::encode(&root),&p.to_string(),&t.to_string(),id,source_id);
            let result:serde_json::Value=serde_json::from_str(&verify_root(&parent_body,&terminal_body,&terminal.id().to_string(),&source_id).unwrap()).unwrap();
            assert_eq!(result["outcome"],if recover {"recovery"} else {"approved"});
            let receipt:serde_json::Value=serde_json::from_str(&kassee_web::inspect_external_root_terminal(
                &hex::encode(&root),&parent_body.to_string(),&terminal_body.to_string(),
                &terminal.id().to_string(),&source_id).unwrap()).unwrap();
            assert_eq!(receipt,result,"Historical receipt inspection must use the same pinned body authentication");
            assert!(verify_root(&parent_body,&terminal_body,&"00".repeat(32),&source_id).is_err());
            assert!(verify_root(&parent_body,&terminal_body,&terminal.id().to_string(),&format!("{}:1",parent.id())).is_err());
            for mutation in 0..7 {
                let mut changed=terminal_body.clone();
                match mutation {
                    0=>changed["outputs"][0]["amount"]=serde_json::json!(INPUT_VALUE+1),
                    1=>changed["outputs"][0]["covenant"]=serde_json::Value::Null,
                    2=>changed["outputs"][0]["covenant"]["covenantId"]=serde_json::json!("00".repeat(32)),
                    3=>changed["outputs"][0]["scriptPublicKey"]["scriptPublicKey"]=serde_json::json!(hex::encode(destination.script())),
                    4=>changed["inputs"][0]["previousOutpoint"]["index"]=serde_json::json!(1),
                    5=>changed["outputs"][0]["covenant"]["authorizingInput"]=serde_json::json!(1),
                    _=>changed["outputs"][0]["amount"]=serde_json::json!(1),
                }
                let id=kassee_web::discovery_transaction_id_native(&changed.to_string()).unwrap();
                assert!(verify_root(&parent_body,&changed,&id,&source_id).is_err(),"root terminal mutation {mutation}");
            }
        }
        // A terminal body is authenticated independently of its mutable witness.
        // Node acceptance is still required by the production async gate.
        let pending_entry=UtxoEntry::new(INPUT_VALUE-FEE,spend.outputs[0].script_public_key.clone(),1200,false,Some(covenant));
        let recovery_key=Keypair::from_secret_key(secp256k1::SECP256K1,&SecretKey::from_slice(&[31;32]).unwrap());
        for (recover,terminal_fee) in [(false,0),(true,0),(false,FEE),(true,FEE)] {
            let mut terminal=transaction(if recover {recovery.clone()} else {destination.clone()},INPUT_VALUE-FEE-terminal_fee,
                if recover {u64::MAX} else {DELAY_DAA},covenant);
            terminal.inputs[0].previous_outpoint=TransactionOutpoint::new(spend.id(),0);
            sign_v2_pending(&mut terminal,&pending_entry,if recover {&recovery_key} else {&fixture.owner},&pending,recover);
            assert!(run_vm(&terminal,&pending_entry).is_ok());
            let terminal_body=discovery_body(&terminal);
            let source=format!("{}:0",spend.id());
            let verify_terminal=|p:&serde_json::Value,t:&serde_json::Value,id:&str,source:&str|
                kassee_web::verify_pending_terminal_native(&hex::encode(&root),found["destination_address"].as_str().unwrap(),
                    &p.to_string(),&t.to_string(),id,source);
            let result:serde_json::Value=serde_json::from_str(&verify_terminal(&body,&terminal_body,&terminal.id().to_string(),&source).unwrap()).unwrap();
            assert_eq!(result["outcome"],if recover {"recovery"} else {"delayCompleted"});
            assert!(verify_terminal(&body,&terminal_body,&"00".repeat(32),&source).is_err());
            assert!(verify_terminal(&body,&terminal_body,&terminal.id().to_string(),&format!("{}:1",spend.id())).is_err());
            for mutation in 0..6 {
                let mut changed=terminal_body.clone();
                match mutation {
                    0=>changed["outputs"][0]["amount"]=serde_json::json!(INPUT_VALUE),
                    1=>changed["outputs"][0]["covenant"]=serde_json::Value::Null,
                    2=>changed["outputs"][0]["covenant"]["covenantId"]=serde_json::json!("00".repeat(32)),
                    3=>changed["outputs"][0]["scriptPublicKey"]["scriptPublicKey"]=serde_json::json!(hex::encode(approved.script())),
                    4=>changed["inputs"][0]["previousOutpoint"]["index"]=serde_json::json!(1),
                    _=>changed["outputs"][0]["amount"]=serde_json::json!(1),
                }
                let id=kassee_web::discovery_transaction_id_native(&changed.to_string()).unwrap();
                assert!(verify_terminal(&body,&changed,&id,&source).is_err(),"terminal mutation {mutation}");
            }
        }
        let live=serde_json::json!({"tx_id":spend.id().to_string(),"index":0,"amount":INPUT_VALUE-FEE,
            "script_public_key":spend.outputs[0].script_public_key.script(),"block_daa_score":1200,
            "covenant_id":covenant.to_string()});
        let match_live=|entries:serde_json::Value|kassee_web::match_external_pending_native(&hex::encode(&root),
            &parent_body.to_string(),&body.to_string(),&spend.id().to_string(),&entries.to_string());
        let verified:serde_json::Value=serde_json::from_str(&match_live(serde_json::json!([live.clone()])).unwrap()).unwrap();
        assert_eq!(verified["pending_block_daa_score"],1200);
        assert!(match_live(serde_json::json!([])).is_err());
        assert!(match_live(serde_json::json!([live.clone(),live.clone()])).is_err());
        for (field,value) in [("tx_id",serde_json::json!("00".repeat(32))),("index",serde_json::json!(1)),
            ("amount",serde_json::json!(1)),("script_public_key",serde_json::json!([])),
            ("block_daa_score",serde_json::json!(0)),("covenant_id",serde_json::Value::Null),
            ("covenant_id",serde_json::json!("00".repeat(32)))] {
            let mut wrong=live.clone();wrong[field]=value;
            assert!(match_live(serde_json::json!([wrong])).is_err(),"Live match must reject {field}");
        }

        assert!(verify(&parent_body,&body,&"00".repeat(32)).is_err());
        let mut changed=parent_body.clone();changed["outputs"][0]["amount"]=serde_json::json!(INPUT_VALUE+1);
        assert!(verify(&changed,&body,&spend.id().to_string()).is_err());
        for mutation in 0..7 {
            let mut changed=body.clone();
            match mutation {
                0=>changed["outputs"][0]["covenant"]["covenantId"]=serde_json::json!("00".repeat(32)),
                1=>changed["outputs"][0]["covenant"]["authorizingInput"]=serde_json::json!(1),
                2=>changed["outputs"][0]["amount"]=serde_json::json!(INPUT_VALUE+1),
                3=>changed["outputs"][0]["amount"]=serde_json::json!(1),
                4=>changed["outputs"][0]["scriptPublicKey"]["scriptPublicKey"]=serde_json::json!("aa20".to_owned()+&"00".repeat(32)+"87"),
                5=>changed["inputs"][0]["previousOutpoint"]["index"]=serde_json::json!(7),
                _=>changed["inputs"][0]["signatureScript"]=serde_json::json!("00"),
            }
            // Recompute the claimed ID so semantic checks, not only hash mismatch,
            // reject the mutated candidate. A live node must still anchor the ID.
            let id=kassee_web::discovery_transaction_id_native(&changed.to_string()).unwrap();
            assert!(verify(&parent_body,&changed,&id).is_err(),"mutation {mutation}");
        }
    }
    if let Ok(path)=std::env::var("KASSIGNER_DISCOVERY_FIXTURES") {
        std::fs::write(path,serde_json::to_vec(&fixtures).unwrap()).unwrap();
    }

}

fn assert_policy_matches_production(wire: &str, signed: &str, tx: &Transaction, entry: &UtxoEntry) {
    use kaspa_consensus_core::mass::{MassCalculator, transaction_estimated_serialized_size};
    let quote: serde_json::Value = serde_json::from_str(
        &kassee_web::vault_transaction_policy(wire, 100.0, false).unwrap()).unwrap();
    let signed_quote: serde_json::Value = serde_json::from_str(
        &kassee_web::vault_transaction_policy(signed, 100.0, false).unwrap()).unwrap();
    assert_eq!(quote, signed_quote, "Unsigned witness sizing must match the signed finalizer");
    let calculator = MassCalculator::new(1, 10, 1_000_000_000_000);
    let non_contextual = calculator.calc_non_contextual_masses(tx);
    let populated = PopulatedTransaction::new(tx, vec![entry.clone()]);
    let contextual = calculator.calc_contextual_masses(&populated).unwrap();
    assert_eq!(quote["serialized_size"].as_u64(), Some(transaction_estimated_serialized_size(tx)));
    assert_eq!(quote["compute_mass"].as_u64(), Some(non_contextual.compute_mass));
    assert_eq!(quote["transient_mass"].as_u64(), Some(non_contextual.transient_mass));
    assert_eq!(quote["storage_mass"].as_u64(), Some(contextual.storage_mass));
    assert_eq!(quote["minimum_relay_fee"].as_u64(),
        Some(non_contextual.compute_mass.max(non_contextual.transient_mass / 2) * 100));
}

/// Requires the public-vector outputs generated by hardware-vault-context.mjs.
/// Ignored by default rather than reporting success without actual firmware results.
#[test]
#[ignore = "Generate actual firmware host-signing results and set KASSIGNER_HARDWARE_CONTEXT_RESULTS"]
fn actual_firmware_context_signatures_execute_in_production_consensus() {
    let file = std::env::var("KASSIGNER_HARDWARE_CONTEXT_RESULTS")
        .expect("Run hardware-vault-context.mjs first and supply its result file");
    let fixtures: Vec<serde_json::Value> = serde_json::from_slice(&std::fs::read(file).unwrap()).unwrap();
    assert_eq!(fixtures.len(), 123, "All hardware context cases must be present");
    let hash = |s: &str| Hash::from_slice(&hex::decode(s).unwrap());
    let spk = |s: &str| {
        let bytes = hex::decode(s).unwrap();
        ScriptPublicKey::from_vec(u16::from_be_bytes(bytes[..2].try_into().unwrap()), bytes[2..].to_vec())
    };
    let mut ids = std::collections::HashSet::new();
    for fixture in fixtures {
        assert!(ids.insert(fixture["id"].as_str().unwrap().to_owned()), "Duplicate hardware fixture");
        let merged = fixture["merged"].as_str().unwrap();
        let wire = hex::decode(merged).unwrap();
        let root: serde_json::Value = serde_json::from_slice(&hex::decode(&wire[4..]).unwrap()).unwrap();
        let object = &root[0]; let input = &object["inputs"][0]; let output = &object["outputs"][0];
        let entry = &input["utxoEntry"];
        let source = UtxoEntry::new(entry["amount"].as_u64().unwrap(), spk(entry["scriptPublicKey"].as_str().unwrap()),
            entry["blockDaaScore"].as_u64().unwrap(), false, Some(hash(entry["covenantId"].as_str().unwrap())));
        let sequence = input["sequence"].as_u64().unwrap();
        let mut tx = transaction(spk(output["scriptPublicKey"].as_str().unwrap()), output["amount"].as_u64().unwrap(),
            sequence, hash(entry["covenantId"].as_str().unwrap()));
        tx.inputs[0].previous_outpoint = TransactionOutpoint::new(hash(input["previousOutpoint"]["transactionId"].as_str().unwrap()),
            input["previousOutpoint"]["index"].as_u64().unwrap() as u32);
        tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(merged).unwrap();
        tx.lock_time = object["global"]["fallbackLockTime"].as_u64().unwrap_or(0);
        tx.outputs[0].covenant = if output["covenantBinding"].is_null() { None } else {
            Some(CovenantBinding::new(output["covenantBinding"]["authorizingInput"].as_u64().unwrap() as u16,
                hash(output["covenantBinding"]["covenantId"].as_str().unwrap())))
        };
        tx.finalize();
        let history: serde_json::Value = serde_json::from_str(&kassee_web::finalized_history_body_native(merged).unwrap()).unwrap();
        assert_eq!(history["transactionID"].as_str().unwrap(), tx.id().to_string(), "History/broadcast identity for {}", fixture["id"]);
        assert_eq!(history["body"]["inputs"][0]["signatureScript"].as_str().unwrap(), hex::encode(&tx.inputs[0].signature_script));
        assert!(run_vm(&tx, &source).is_ok(), "Actual firmware signature failed for {}", fixture["id"]);
        if input["proprietaries"]["protectedVaultV2Path"].as_str() == Some("beginDelay") {
            let root = hex::decode(input["redeemScript"].as_str().unwrap()).unwrap();
            let destination = tx.inputs[0].signature_script[1..37].to_vec();
            assert_external_pending_candidate(&tx, &source, &root, &destination);
        }
    }
}

#[test]
fn corrected_time_lock_spends_small_balances_without_relaxing_the_lock_or_destination() {
    let fixture = Fixture::new();
    let max_fee = 10_000_000;
    let script = build_time_locked_destination_script_v2(
        &fixture.owner_pubkey,
        &versioned(&fixture.approved_spk),
        UNLOCK_DAA,
        max_fee,
        &[3; 8],
    )
    .unwrap();
    let legacy = build_time_locked_destination_script(
        &fixture.owner_pubkey,
        &versioned(&fixture.approved_spk),
        UNLOCK_DAA,
        max_fee,
        &[3; 8],
    )
    .unwrap();
    for amount in [100_000, max_fee - 1, max_fee, max_fee + 1] {
        let entry = UtxoEntry::new(
            amount,
            pay_to_script_hash_script(&script),
            1_000,
            false,
            None,
        );
        let mut tx = transaction(
            fixture.approved_spk.clone(),
            amount - 10_000,
            0,
            fixture.covenant_id,
        );
        tx.outputs[0].covenant = None;
        tx.lock_time = UNLOCK_DAA;
        sign_pending(&mut tx, &entry, &fixture.owner, &script);
        assert!(run_vm(&tx, &entry).is_ok(), "amount {amount}");

        tx.lock_time = UNLOCK_DAA - 1;
        sign_pending(&mut tx, &entry, &fixture.owner, &script);
        assert!(run_vm(&tx, &entry).is_err());
        tx.lock_time = UNLOCK_DAA;
        tx.outputs[0].script_public_key = fixture.other_spk.clone();
        sign_pending(&mut tx, &entry, &fixture.owner, &script);
        assert!(run_vm(&tx, &entry).is_err());
        tx.outputs[0].script_public_key = fixture.approved_spk.clone();
        tx.inputs[0].sequence = u64::MAX;
        sign_pending(&mut tx, &entry, &fixture.owner, &script);
        assert!(run_vm(&tx, &entry).is_err());

        let old_entry = UtxoEntry::new(
            amount,
            pay_to_script_hash_script(&legacy),
            1_000,
            false,
            None,
        );
        tx.inputs[0].sequence = 0;
        sign_pending(&mut tx, &old_entry, &fixture.owner, &legacy);
        assert_eq!(run_vm(&tx, &old_entry).is_ok(), amount >= max_fee);
    }
}

#[test]
fn corrected_vault_small_balances_support_every_path_and_both_pending_exits() {
    let fixture = Fixture::new();
    let recovery = recovery_keypair();
    let recovery_spk = p2pk_spk_from_key(&recovery.x_only_public_key().0.serialize());
    let destination = versioned(&fixture.other_spk);
    let max_fee = 10_000_000;
    let fee = 10_000;
    let script = build_protected_vault_script_v3(
        &fixture.owner_pubkey,
        &[versioned(&fixture.approved_spk)],
        &versioned(&recovery_spk),
        DELAY_DAA,
        max_fee,
    )
    .unwrap();
    let pending = build_protected_vault_pending_script_v3(
        &fixture.owner_pubkey,
        &destination,
        &versioned(&recovery_spk),
        DELAY_DAA,
        max_fee,
    )
    .unwrap();
    // Includes the reported 0.101 -> 0.096 KAS pending-output regression.
    for (amount, first_fee) in [
        (100_000, fee),
        (9_999_999, fee),
        (10_000_000, fee),
        (10_100_000, 500_000),
    ] {
        let entry = UtxoEntry::new(
            amount,
            pay_to_script_hash_script(&script),
            1_000,
            false,
            Some(fixture.covenant_id),
        );
        let mut approved = transaction(
            fixture.approved_spk.clone(),
            amount - first_fee,
            0,
            fixture.covenant_id,
        );
        sign_v2_vault(
            &mut approved,
            &entry,
            &fixture.owner,
            &script,
            Some(true),
            None,
            true,
        );
        assert!(run_vm(&approved, &entry).is_ok());
        let mut emergency = transaction(
            recovery_spk.clone(),
            amount - first_fee,
            0,
            fixture.covenant_id,
        );
        sign_v2_vault(&mut emergency, &entry, &recovery, &script, None, None, true);
        assert!(run_vm(&emergency, &entry).is_ok());
        let mut delayed = transaction(
            pay_to_script_hash_script(&pending),
            amount - first_fee,
            0,
            fixture.covenant_id,
        );
        sign_v2_vault(
            &mut delayed,
            &entry,
            &fixture.owner,
            &script,
            Some(false),
            Some(&destination),
            true,
        );
        assert!(run_vm(&delayed, &entry).is_ok());

        let pending_entry = UtxoEntry::new(
            amount - first_fee,
            pay_to_script_hash_script(&pending),
            2_000,
            false,
            Some(fixture.covenant_id),
        );
        let mut mature = transaction(
            fixture.other_spk.clone(),
            amount - first_fee - fee,
            DELAY_DAA,
            fixture.covenant_id,
        );
        sign_v2_pending(&mut mature, &pending_entry, &fixture.owner, &pending, false);
        assert!(run_vm(&mature, &pending_entry).is_ok());
        mature.inputs[0].sequence = DELAY_DAA - 1;
        sign_v2_pending(&mut mature, &pending_entry, &fixture.owner, &pending, false);
        assert!(run_vm(&mature, &pending_entry).is_err());
        mature.inputs[0].sequence = 1 << 63;
        sign_v2_pending(&mut mature, &pending_entry, &fixture.owner, &pending, false);
        assert!(run_vm(&mature, &pending_entry).is_err());

        let mut cancel = transaction(
            recovery_spk.clone(),
            amount - first_fee - fee,
            0,
            fixture.covenant_id,
        );
        sign_v2_pending(&mut cancel, &pending_entry, &recovery, &pending, true);
        assert!(run_vm(&cancel, &pending_entry).is_ok());
        cancel.outputs[0].script_public_key = fixture.other_spk.clone();
        sign_v2_pending(&mut cancel, &pending_entry, &recovery, &pending, true);
        assert!(run_vm(&cancel, &pending_entry).is_err());
    }
}

#[test]
fn corrected_fee_check_accepts_the_exact_cap_and_rejects_burning_or_creating_value() {
    let fixture = Fixture::new();
    let recovery = recovery_keypair();
    let recovery_spk = p2pk_spk_from_key(&recovery.x_only_public_key().0.serialize());
    let amount = 30_000_000;
    let cap = 10_000_000;
    let vault = build_protected_vault_script_v3(
        &fixture.owner_pubkey,
        &[versioned(&fixture.approved_spk)],
        &versioned(&recovery_spk),
        DELAY_DAA,
        cap,
    )
    .unwrap();
    let pending = build_protected_vault_pending_script_v3(
        &fixture.owner_pubkey,
        &versioned(&fixture.other_spk),
        &versioned(&recovery_spk),
        DELAY_DAA,
        cap,
    )
    .unwrap();
    let time = build_time_locked_destination_script_v2(
        &fixture.owner_pubkey,
        &versioned(&fixture.approved_spk),
        UNLOCK_DAA,
        cap,
        &[3; 8],
    )
    .unwrap();
    for (output_amount, accepted) in [
        (amount, true),
        (amount - cap, true),
        (amount - cap - 1, false),
        (0, false),
        (amount + 1, false),
    ] {
        for path in 0..6 {
            let (redeem, destination, sequence) = match path {
                0 => (&vault, fixture.approved_spk.clone(), 0),
                1 => (&vault, recovery_spk.clone(), 0),
                2 => (&vault, pay_to_script_hash_script(&pending), 0),
                3 => (&pending, fixture.other_spk.clone(), DELAY_DAA),
                4 => (&pending, recovery_spk.clone(), 0),
                _ => (&time, fixture.approved_spk.clone(), 0),
            };
            let entry = UtxoEntry::new(
                amount,
                pay_to_script_hash_script(redeem),
                1_000,
                false,
                Some(fixture.covenant_id),
            );
            let mut tx = transaction(destination, output_amount, sequence, fixture.covenant_id);
            match path {
                0 => sign_v2_vault(
                    &mut tx,
                    &entry,
                    &fixture.owner,
                    redeem,
                    Some(true),
                    None,
                    true,
                ),
                1 => sign_v2_vault(&mut tx, &entry, &recovery, redeem, None, None, true),
                2 => sign_v2_vault(
                    &mut tx,
                    &entry,
                    &fixture.owner,
                    redeem,
                    Some(false),
                    Some(&versioned(&fixture.other_spk)),
                    true,
                ),
                3 => sign_v2_pending(&mut tx, &entry, &fixture.owner, redeem, false),
                4 => sign_v2_pending(&mut tx, &entry, &recovery, redeem, true),
                _ => {
                    tx.outputs[0].covenant = None;
                    tx.lock_time = UNLOCK_DAA;
                    sign_pending(&mut tx, &entry, &fixture.owner, redeem);
                }
            }
            assert_eq!(
                run_vm(&tx, &entry).is_ok(),
                accepted,
                "path {path}, output {output_amount}"
            );
        }
    }
}

#[test]
fn corrected_vault_rejects_wrong_keys_destinations_bindings_and_transaction_shapes() {
    let fixture = Fixture::new();
    let recovery = recovery_keypair();
    let recovery_spk = p2pk_spk_from_key(&recovery.x_only_public_key().0.serialize());
    let approved: Vec<_> = (11..16).map(p2pk_spk).collect();
    let script = build_protected_vault_script_v3(
        &fixture.owner_pubkey,
        &approved.iter().map(versioned).collect::<Vec<_>>(),
        &versioned(&recovery_spk),
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let entry = UtxoEntry::new(
        INPUT_VALUE,
        pay_to_script_hash_script(&script),
        1_000,
        false,
        Some(fixture.covenant_id),
    );
    for destination in &approved {
        let mut tx = transaction(
            destination.clone(),
            INPUT_VALUE - FEE,
            0,
            fixture.covenant_id,
        );
        sign_v2_vault(
            &mut tx,
            &entry,
            &fixture.owner,
            &script,
            Some(true),
            None,
            true,
        );
        assert!(run_vm(&tx, &entry).is_ok());
    }
    for mutation in 0..5 {
        let mut tx = transaction(
            approved[0].clone(),
            INPUT_VALUE - FEE,
            0,
            fixture.covenant_id,
        );
        match mutation {
            0 => tx.outputs[0].script_public_key = p2pk_spk(99),
            1 => tx.outputs[0].covenant = None,
            2 => tx.outputs.push(TransactionOutput::new(1, p2pk_spk(99))),
            3 => tx.inputs.push(tx.inputs[0].clone()),
            _ => {}
        }
        sign_v2_vault(
            &mut tx,
            &entry,
            if mutation == 4 {
                &recovery
            } else {
                &fixture.owner
            },
            &script,
            Some(true),
            None,
            true,
        );
        // The script checks input count before reading any extra UTXO.
        let populated = PopulatedTransaction::new(&tx, vec![entry.clone(); tx.inputs.len()]);
        let covenants = CovenantsContext::from_tx(&populated).unwrap();
        let cache = Cache::new(10_000);
        let reused = SigHashReusedValuesUnsync::new();
        let ctx = EngineCtx::new(&cache)
            .with_reused(&reused)
            .with_covenants_ctx(&covenants);
        let mut vm = TxScriptEngine::from_transaction_input(
            &populated,
            &tx.inputs[0],
            0,
            &entry,
            ctx,
            EngineFlags::default(),
        );
        assert!(vm.execute().is_err(), "mutation {mutation}");
    }
    let destination = versioned(&p2pk_spk(99));
    let substituted = build_protected_vault_pending_script_v3(
        &fixture.owner_pubkey,
        &versioned(&p2pk_spk(98)),
        &versioned(&recovery_spk),
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let mut tx = transaction(
        pay_to_script_hash_script(&substituted),
        INPUT_VALUE - FEE,
        0,
        fixture.covenant_id,
    );
    sign_v2_vault(
        &mut tx,
        &entry,
        &fixture.owner,
        &script,
        Some(false),
        Some(&destination),
        true,
    );
    assert!(run_vm(&tx, &entry).is_err());
}

#[test]
fn time_locked_destination_rejects_early_wrong_destination_and_excess_fee() {
    let secret = SecretKey::from_slice(&[7u8; 32]).unwrap();
    let owner = Keypair::from_secret_key(secp256k1::SECP256K1, &secret);
    let owner_pubkey = owner.x_only_public_key().0.serialize();
    let destination = p2pk_spk(11);
    let other = p2pk_spk(12);
    let script = build_time_locked_destination_script(
        &owner_pubkey, &versioned(&destination), UNLOCK_DAA, MAX_FEE, &[1u8; 8],
    ).unwrap();
    let covenant_id = Hash::from_u64_word(42);
    let entry = UtxoEntry::new(INPUT_VALUE, pay_to_script_hash_script(&script),
        1_000, false, Some(covenant_id));

    let mut valid = transaction(destination.clone(), INPUT_VALUE - FEE, 0, covenant_id);
    valid.lock_time = UNLOCK_DAA;
    sign_pending(&mut valid, &entry, &owner, &script);
    assert!(run_vm(&valid, &entry).is_ok());

    let mut early = transaction(destination.clone(), INPUT_VALUE - FEE, 0, covenant_id);
    early.lock_time = UNLOCK_DAA - 1;
    sign_pending(&mut early, &entry, &owner, &script);
    assert!(run_vm(&early, &entry).is_err());

    let mut redirected = transaction(other, INPUT_VALUE - FEE, 0, covenant_id);
    redirected.lock_time = UNLOCK_DAA;
    sign_pending(&mut redirected, &entry, &owner, &script);
    assert!(run_vm(&redirected, &entry).is_err());

    let mut excessive_fee = transaction(destination, INPUT_VALUE - MAX_FEE - 1, 0, covenant_id);
    excessive_fee.lock_time = UNLOCK_DAA;
    sign_pending(&mut excessive_fee, &entry, &owner, &script);
    assert!(run_vm(&excessive_fee, &entry).is_err());

    let mut extra_output = transaction(p2pk_spk(11), INPUT_VALUE - FEE - 1, 0, covenant_id);
    extra_output.lock_time = UNLOCK_DAA;
    extra_output.outputs.push(TransactionOutput::new(1, p2pk_spk(12)));
    extra_output.finalize();
    sign_pending(&mut extra_output, &entry, &owner, &script);
    assert!(run_vm(&extra_output, &entry).is_err());

    let mut unsigned = transaction(p2pk_spk(11), INPUT_VALUE - FEE, 0, covenant_id);
    unsigned.lock_time = UNLOCK_DAA;
    unsigned.finalize();
    assert!(run_vm(&unsigned, &entry).is_err());
}

#[test]
fn time_locked_claim_builder_and_hot_signer_execute_in_consensus_vm() {
    let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    let secret = kassee_web::testnet_test_vector_private_key(mnemonic, 0, 0).unwrap();
    let keypair = Keypair::from_secret_key(
        secp256k1::SECP256K1, &SecretKey::from_slice(&secret).unwrap()
    );
    let owner = keypair.x_only_public_key().0.serialize();
    let destination = p2pk_spk_from_key(&recovery_keypair().x_only_public_key().0.serialize());
    let destination_address = kassee_web::encode_p2pk_address(
        &hex::encode(&versioned(&destination)[3..35]), Some("testnet-10".into())
    ).unwrap();
    let nonce = [3u8; 8];
    let script = build_time_locked_destination_script(
        &owner, &versioned(&destination), UNLOCK_DAA, 10_000_000, &nonce,
    ).unwrap();
    let covenant_id = Hash::from_u64_word(42);
    let entry = UtxoEntry::new(
        INPUT_VALUE, pay_to_script_hash_script(&script), 1_000, false, Some(covenant_id)
    );
    let utxo = serde_json::json!({
        "tx_id": Hash::from_u64_word(1).to_string(), "index": 0,
        "amount": INPUT_VALUE,
        "script_public_key": entry.script_public_key.script(),
        "block_daa_score": 1_000,
        "covenant_id": covenant_id.to_string(),
    });
    let pskb = kassee_web::create_time_locked_claim_pskb(
        &utxo.to_string(), &hex::encode(owner), &destination_address,
        UNLOCK_DAA, &hex::encode(nonce), FEE,
    ).unwrap();
    let signed = kassee_web::sign_testnet10_time_locked_claim_pskb(
        &pskb, mnemonic, 0,
    ).unwrap();
    let mut tx = transaction(destination, INPUT_VALUE - FEE, 0, covenant_id);
    tx.lock_time = UNLOCK_DAA;
    tx.outputs[0].covenant = None;
    tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&signed).unwrap();
    tx.finalize();
    let result = run_vm(&tx, &entry);
    assert!(result.is_ok(), "claim VM result: {result:?}");
}

#[test]
fn funding_pskb_signatures_match_pinned_consensus_sighash() {
    let secret = SecretKey::from_slice(&[21u8; 32]).unwrap();
    let owner = Keypair::from_secret_key(secp256k1::SECP256K1, &secret);
    let owner_pubkey = owner.x_only_public_key().0.serialize();
    let input_spk = ScriptPublicKey::from_vec(0, {
        let mut script = vec![0x20];
        script.extend_from_slice(&owner_pubkey);
        script.push(0xac);
        script
    });
    let output_spk = p2pk_spk(33);
    let outpoint_hash = Hash::from_u64_word(9);
    let input = TransactionInput::new(
        TransactionOutpoint::new(outpoint_hash, 2),
        vec![],
        0,
        1,
    );
    let mut tx = Transaction::new(
        0,
        vec![input],
        vec![TransactionOutput::new(99_999_000, output_spk.clone())],
        0,
        SubnetworkId::default(),
        0,
        vec![],
    );
    tx.finalize();
    let entry = UtxoEntry::new(100_000_000, input_spk.clone(), 10, false, None);
    let sig = signature(&tx, &entry, &owner);
    let sig_hex = hex::encode(&sig[..64]);
    let key_hex = format!("02{}", hex::encode(owner_pubkey));
    let body = serde_json::json!([{
        "global": {"version":0,"txVersion":0,"fallbackLockTime":null,"inputsModifiable":false,"outputsModifiable":false,"inputCount":1,"outputCount":1,"xpubs":{},"id":null,"proprietaries":{}},
        "inputs": [{
            "utxoEntry":{"amount":100_000_000u64,"scriptPublicKey":hex::encode(versioned(&input_spk)),"blockDaaScore":10,"isCoinbase":false},
            "previousOutpoint":{"transactionId":outpoint_hash.to_string(),"index":2},"sequence":0,"minTime":null,
            "partialSigs":{key_hex:{"schnorr":sig_hex}},"sighashType":1,"redeemScript":null,"sigOpCount":1,
            "bip32Derivations":{},"finalScriptSig":null,"proprietaries":{}
        }],
        "outputs":[{"amount":99_999_000u64,"scriptPublicKey":hex::encode(versioned(&output_spk)),"redeemScript":null,"bip32Derivations":{},"proprietaries":{}}]
    }]);
    let mut wire = b"PSKB".to_vec();
    wire.extend_from_slice(hex::encode(serde_json::to_vec(&body).unwrap()).as_bytes());
    let wire_hex = hex::encode(wire);
    kassee_web::verify_standard_p2pk_signatures_native(&wire_hex).unwrap();

    let encoded_sig = hex::encode(hex::encode(sig_hex.as_bytes()).as_bytes());
    let replacement = if sig_hex.starts_with("ff") { "00" } else { "ff" };
    let forged_text = format!("{}{}", replacement, &sig_hex[2..]);
    let forged_sig = hex::encode(hex::encode(forged_text.as_bytes()).as_bytes());
    let forged = wire_hex.replacen(&encoded_sig, &forged_sig, 1);
    assert!(kassee_web::verify_standard_p2pk_signatures_native(&forged).is_err());
}

struct Fixture {
    owner: Keypair,
    owner_pubkey: [u8; 32],
    approved_spk: ScriptPublicKey,
    other_spk: ScriptPublicKey,
    covenant_id: Hash,
    vault_script: Vec<u8>,
    vault_entry: UtxoEntry,
}

impl Fixture {
    fn new() -> Self {
        let secret = SecretKey::from_slice(&[7u8; 32]).unwrap();
        let owner = Keypair::from_secret_key(secp256k1::SECP256K1, &secret);
        let owner_pubkey = owner.x_only_public_key().0.serialize();
        let approved_spk = p2pk_spk(11);
        let other_spk = p2pk_spk(12);
        let vault_script = build_protected_vault_script(
            &owner_pubkey,
            &versioned(&approved_spk),
            DELAY_DAA,
            MAX_FEE,
        )
        .unwrap();
        let covenant_id = Hash::from_u64_word(42);
        let vault_entry = UtxoEntry::new(
            INPUT_VALUE,
            pay_to_script_hash_script(&vault_script),
            1_000,
            false,
            Some(covenant_id),
        );
        Self {
            owner,
            owner_pubkey,
            approved_spk,
            other_spk,
            covenant_id,
            vault_script,
            vault_entry,
        }
    }

    fn vault_tx(&self, output_spk: ScriptPublicKey, output_value: u64) -> Transaction {
        transaction(output_spk, output_value, 0, self.covenant_id)
    }
}

#[test]
fn approved_destination_executes_immediately() {
    let fixture = Fixture::new();
    let mut tx = fixture.vault_tx(fixture.approved_spk.clone(), INPUT_VALUE - FEE);
    sign_vault_branch(
        &mut tx,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        true,
        None,
    );
    assert!(run_vm(&tx, &fixture.vault_entry).is_ok());
}

#[test]
fn each_committed_destination_is_immediate_and_an_unlisted_one_is_rejected() {
    let fixture = Fixture::new();
    let second = p2pk_spk(13);
    let vault_script = build_protected_vault_script_with_destinations(
        &fixture.owner_pubkey,
        &[versioned(&fixture.approved_spk), versioned(&second)],
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let vault_entry = UtxoEntry::new(
        INPUT_VALUE,
        pay_to_script_hash_script(&vault_script),
        1_000,
        false,
        Some(fixture.covenant_id),
    );
    for destination in [&fixture.approved_spk, &second] {
        let mut tx = fixture.vault_tx(destination.clone(), INPUT_VALUE - FEE);
        sign_vault_branch(&mut tx, &vault_entry, &fixture.owner, &vault_script, true, None);
        assert!(run_vm(&tx, &vault_entry).is_ok());
    }
    let mut unlisted = fixture.vault_tx(fixture.other_spk.clone(), INPUT_VALUE - FEE);
    sign_vault_branch(&mut unlisted, &vault_entry, &fixture.owner, &vault_script, true, None);
    assert!(run_vm(&unlisted, &vault_entry).is_err());
}

#[test]
fn five_committed_destinations_all_remain_spendable() {
    let fixture = Fixture::new();
    let destinations: Vec<_> = (20..25).map(p2pk_spk).collect();
    let approved_spks: Vec<_> = destinations.iter().map(versioned).collect();
    let vault_script = build_protected_vault_script_with_destinations(
        &fixture.owner_pubkey, &approved_spks, DELAY_DAA, MAX_FEE,
    )
    .unwrap();
    assert!(vault_script.len() <= 520);
    let vault_entry = UtxoEntry::new(
        INPUT_VALUE,
        pay_to_script_hash_script(&vault_script),
        1_000,
        false,
        Some(fixture.covenant_id),
    );
    for destination in destinations {
        let mut tx = fixture.vault_tx(destination, INPUT_VALUE - FEE);
        sign_vault_branch(&mut tx, &vault_entry, &fixture.owner, &vault_script, true, None);
        assert!(run_vm(&tx, &vault_entry).is_ok());
    }
}

#[test]
fn untagged_funding_utxo_cannot_enter_approved_path() {
    let fixture = Fixture::new();
    let untagged_entry = UtxoEntry::new(
        INPUT_VALUE,
        pay_to_script_hash_script(&fixture.vault_script),
        1_000,
        false,
        None,
    );
    let mut tx = fixture.vault_tx(fixture.approved_spk.clone(), INPUT_VALUE - FEE);
    tx.outputs[0].covenant = None;
    tx.populate_genesis_covenants(&[GenesisCovenantGroup::new(0, vec![0])])
        .unwrap();
    tx.finalize();
    sign_vault_branch(
        &mut tx,
        &untagged_entry,
        &fixture.owner,
        &fixture.vault_script,
        true,
        None,
    );
    assert!(run_vm(&tx, &untagged_entry).is_err());
}

#[test]
fn untagged_funding_utxo_cannot_enter_pending_path() {
    let fixture = Fixture::new();
    let untagged_entry = UtxoEntry::new(
        INPUT_VALUE,
        pay_to_script_hash_script(&fixture.vault_script),
        1_000,
        false,
        None,
    );
    let destination = versioned(&fixture.other_spk);
    let pending_script = build_protected_vault_pending_script(
        &fixture.owner_pubkey,
        &destination,
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let mut tx = fixture.vault_tx(
        pay_to_script_hash_script(&pending_script),
        INPUT_VALUE - FEE,
    );
    tx.outputs[0].covenant = None;
    tx.populate_genesis_covenants(&[GenesisCovenantGroup::new(0, vec![0])])
        .unwrap();
    tx.finalize();
    sign_vault_branch(
        &mut tx,
        &untagged_entry,
        &fixture.owner,
        &fixture.vault_script,
        false,
        Some(&destination),
    );
    assert!(run_vm(&tx, &untagged_entry).is_err());
}

#[test]
fn unapproved_destination_cannot_bypass_pending_stage() {
    let fixture = Fixture::new();
    let destination = versioned(&fixture.other_spk);
    let mut tx = fixture.vault_tx(fixture.other_spk.clone(), INPUT_VALUE - FEE);
    sign_vault_branch(
        &mut tx,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        false,
        Some(&destination),
    );
    assert!(run_vm(&tx, &fixture.vault_entry).is_err());
}

#[test]
fn delayed_stage_commits_destination_and_rejects_substitution() {
    let fixture = Fixture::new();
    let destination = versioned(&fixture.other_spk);
    let pending_script = build_protected_vault_pending_script(
        &fixture.owner_pubkey,
        &destination,
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let mut tx = fixture.vault_tx(
        pay_to_script_hash_script(&pending_script),
        INPUT_VALUE - FEE,
    );
    sign_vault_branch(
        &mut tx,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        false,
        Some(&destination),
    );
    assert!(run_vm(&tx, &fixture.vault_entry).is_ok());

    let substituted = versioned(&p2pk_spk(99));
    let substituted_pending = build_protected_vault_pending_script(
        &fixture.owner_pubkey,
        &substituted,
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let mut bad_tx = fixture.vault_tx(
        pay_to_script_hash_script(&substituted_pending),
        INPUT_VALUE - FEE,
    );
    sign_vault_branch(
        &mut bad_tx,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        false,
        Some(&destination),
    );
    assert!(run_vm(&bad_tx, &fixture.vault_entry).is_err());
}

#[test]
fn pending_stage_rejects_early_sequence_and_accepts_boundary() {
    let fixture = Fixture::new();
    let destination = versioned(&fixture.other_spk);
    let pending_script = build_protected_vault_pending_script(
        &fixture.owner_pubkey,
        &destination,
        DELAY_DAA,
        MAX_FEE,
    )
    .unwrap();
    let pending_entry = UtxoEntry::new(
        INPUT_VALUE - FEE,
        pay_to_script_hash_script(&pending_script),
        2_000,
        false,
        Some(fixture.covenant_id),
    );

    let mut early = transaction(
        fixture.other_spk.clone(),
        INPUT_VALUE - (2 * FEE),
        DELAY_DAA - 1,
        fixture.covenant_id,
    );
    sign_pending(&mut early, &pending_entry, &fixture.owner, &pending_script);
    assert!(run_vm(&early, &pending_entry).is_err());

    let mut boundary = transaction(
        fixture.other_spk.clone(),
        INPUT_VALUE - (2 * FEE),
        DELAY_DAA,
        fixture.covenant_id,
    );
    sign_pending(
        &mut boundary,
        &pending_entry,
        &fixture.owner,
        &pending_script,
    );
    assert!(run_vm(&boundary, &pending_entry).is_ok());
}

#[test]
fn approved_branch_rejects_excessive_fee_and_extra_output() {
    let fixture = Fixture::new();
    let mut excessive_fee =
        fixture.vault_tx(fixture.approved_spk.clone(), INPUT_VALUE - MAX_FEE - 1);
    sign_vault_branch(
        &mut excessive_fee,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        true,
        None,
    );
    assert!(run_vm(&excessive_fee, &fixture.vault_entry).is_err());

    let mut extra_output = fixture.vault_tx(fixture.approved_spk.clone(), INPUT_VALUE - FEE - 1);
    extra_output
        .outputs
        .push(TransactionOutput::new(1, p2pk_spk(13)));
    extra_output.finalize();
    sign_vault_branch(
        &mut extra_output,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        true,
        None,
    );
    assert!(run_vm(&extra_output, &fixture.vault_entry).is_err());
}

#[test]
fn spend_without_authorized_covenant_binding_is_rejected() {
    let fixture = Fixture::new();
    let mut tx = fixture.vault_tx(fixture.approved_spk.clone(), INPUT_VALUE - FEE);
    tx.outputs[0].covenant = None;
    tx.finalize();
    sign_vault_branch(
        &mut tx,
        &fixture.vault_entry,
        &fixture.owner,
        &fixture.vault_script,
        true,
        None,
    );
    assert!(run_vm(&tx, &fixture.vault_entry).is_err());
}

#[test]
fn recovery_paths_execute_and_keep_the_delay_for_the_owner() {
    let fixture = Fixture::new();
    let recovery_secret = SecretKey::from_slice(&[31u8; 32]).unwrap();
    let recovery = Keypair::from_secret_key(secp256k1::SECP256K1, &recovery_secret);
    let recovery_pubkey = recovery.x_only_public_key().0.serialize();
    let recovery_spk = ScriptPublicKey::from_vec(0, {
        let mut script = vec![0x20];
        script.extend_from_slice(&recovery_pubkey);
        script.push(0xac);
        script
    });
    let destination = versioned(&fixture.other_spk);
    let pending_script = build_protected_vault_pending_script_with_recovery(
        &fixture.owner_pubkey, &destination, &versioned(&recovery_spk),
        DELAY_DAA, MAX_FEE,
    ).unwrap();
    let pending_spk = pay_to_script_hash_script(&pending_script);

    for emergency in [false, true] {
        let vault_script = build_protected_vault_script_with_recovery(
            &fixture.owner_pubkey, &[versioned(&fixture.approved_spk)],
            &versioned(&recovery_spk), DELAY_DAA, MAX_FEE, emergency,
        ).unwrap();
        let vault_entry = UtxoEntry::new(
            INPUT_VALUE, pay_to_script_hash_script(&vault_script),
            1_000, false, Some(fixture.covenant_id),
        );
        let mut approved = fixture.vault_tx(fixture.approved_spk.clone(), INPUT_VALUE - FEE);
        sign_v2_vault(
            &mut approved, &vault_entry, &fixture.owner, &vault_script,
            Some(true), None, emergency,
        );
        assert!(run_vm(&approved, &vault_entry).is_ok());

        let mut delayed = fixture.vault_tx(pending_spk.clone(), INPUT_VALUE - FEE);
        sign_v2_vault(
            &mut delayed, &vault_entry, &fixture.owner, &vault_script,
            Some(false), Some(&destination), emergency,
        );
        assert!(run_vm(&delayed, &vault_entry).is_ok());

        let mut recovery_spend = fixture.vault_tx(recovery_spk.clone(), INPUT_VALUE - FEE);
        sign_v2_vault(
            &mut recovery_spend, &vault_entry, &recovery, &vault_script,
            None, None, true,
        );
        let recovery_result = run_vm(&recovery_spend, &vault_entry);
        assert_eq!(recovery_result.is_ok(), emergency, "{recovery_result:?}");

        let mut recovery_to_other = fixture.vault_tx(fixture.other_spk.clone(), INPUT_VALUE - FEE);
        sign_v2_vault(
            &mut recovery_to_other, &vault_entry, &recovery, &vault_script,
            None, None, true,
        );
        assert!(run_vm(&recovery_to_other, &vault_entry).is_err());
    }

    let pending_entry = UtxoEntry::new(
        INPUT_VALUE - FEE, pending_spk, 2_000, false, Some(fixture.covenant_id),
    );
    let mut early = transaction(
        fixture.other_spk.clone(), INPUT_VALUE - 2 * FEE, DELAY_DAA - 1,
        fixture.covenant_id,
    );
    sign_v2_pending(&mut early, &pending_entry, &fixture.owner, &pending_script, false);
    assert!(run_vm(&early, &pending_entry).is_err());

    let mut mature = transaction(
        fixture.other_spk.clone(), INPUT_VALUE - 2 * FEE, DELAY_DAA,
        fixture.covenant_id,
    );
    sign_v2_pending(&mut mature, &pending_entry, &fixture.owner, &pending_script, false);
    assert!(run_vm(&mature, &pending_entry).is_ok());

    let mut cancel = transaction(
        recovery_spk.clone(), INPUT_VALUE - 2 * FEE, 0, fixture.covenant_id,
    );
    sign_v2_pending(&mut cancel, &pending_entry, &recovery, &pending_script, true);
    assert!(run_vm(&cancel, &pending_entry).is_ok());

    let mut cancel_elsewhere = transaction(
        fixture.other_spk.clone(), INPUT_VALUE - 2 * FEE, 0, fixture.covenant_id,
    );
    sign_v2_pending(
        &mut cancel_elsewhere, &pending_entry, &recovery, &pending_script, true,
    );
    assert!(run_vm(&cancel_elsewhere, &pending_entry).is_err());
}

#[test]
fn every_approved_destination_executes_with_five_address_recovery_vault() {
    let fixture = Fixture::new();
    let recovery_spk = p2pk_spk(50);
    let approved = (60..65).map(p2pk_spk).collect::<Vec<_>>();
    let approved_versioned = approved.iter().map(versioned).collect::<Vec<_>>();
    for emergency in [false, true] {
        let script = build_protected_vault_script_with_recovery(
            &fixture.owner_pubkey, &approved_versioned,
            &versioned(&recovery_spk), DELAY_DAA, MAX_FEE, emergency,
        ).unwrap();
        let entry = UtxoEntry::new(
            INPUT_VALUE, pay_to_script_hash_script(&script),
            1_000, false, Some(fixture.covenant_id),
        );
        for destination in &approved {
            let mut tx = fixture.vault_tx(destination.clone(), INPUT_VALUE - FEE);
            sign_v2_vault(&mut tx, &entry, &fixture.owner, &script, Some(true), None, emergency);
            assert!(run_vm(&tx, &entry).is_ok());
        }
        let mut unapproved = fixture.vault_tx(fixture.other_spk.clone(), INPUT_VALUE - FEE);
        sign_v2_vault(&mut unapproved, &entry, &fixture.owner, &script, Some(true), None, emergency);
        assert!(run_vm(&unapproved, &entry).is_err());
    }
}

#[test]
fn testnet_hot_owner_can_sign_and_spend_the_built_v2_pskb() {
    let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    let recovery_mnemonic = "zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong";
    let owner_secret = kassee_web::testnet_test_vector_private_key(mnemonic, 0, 0).unwrap();
    let owner_keypair = Keypair::from_secret_key(
        secp256k1::SECP256K1, &SecretKey::from_slice(&owner_secret).unwrap()
    );
    let owner = owner_keypair.x_only_public_key().0.serialize();
    let approved_spk = p2pk_spk(11);
    let approved_address = kassee_web::encode_p2pk_address(
        &hex::encode(&versioned(&approved_spk)[3..35]), Some("testnet-10".into())
    ).unwrap();
    let recovery_secret_bytes = kassee_web::testnet_test_vector_private_key(
        recovery_mnemonic, 0, 0
    ).unwrap();
    let recovery_secret = SecretKey::from_slice(&recovery_secret_bytes).unwrap();
    let recovery_key = Keypair::from_secret_key(secp256k1::SECP256K1, &recovery_secret);
    let recovery_pubkey = recovery_key.x_only_public_key().0.serialize();
    let recovery_spk = p2pk_spk_from_key(&recovery_pubkey);
    let recovery_address = kassee_web::encode_p2pk_address(
        &hex::encode(recovery_pubkey), Some("testnet-10".into())
    ).unwrap();
    let vault_script = build_protected_vault_script_with_recovery(
        &owner, &[versioned(&approved_spk)], &versioned(&recovery_spk),
        DELAY_DAA, 10_000_000, true,
    ).unwrap();
    let covenant_id = Hash::from_u64_word(42);
    let vault_entry = UtxoEntry::new(INPUT_VALUE,
        pay_to_script_hash_script(&vault_script), 1_000, false,
        Some(covenant_id));
    let vault_utxo = serde_json::json!({
        "tx_id": Hash::from_u64_word(1).to_string(), "index": 0,
        "amount": INPUT_VALUE,
        "script_public_key": vault_entry.script_public_key.script(),
        "block_daa_score": 1000,
        "covenant_id": covenant_id.to_string(),
    });
    let pskb = kassee_web::create_protected_vault_v2_spend_pskb(
        &vault_utxo.to_string(), &hex::encode(owner),
        &serde_json::json!([approved_address]).to_string(),
        &recovery_address, &approved_address, DELAY_DAA, true,
        "approved", FEE,
    ).unwrap();
    let signed = kassee_web::sign_testnet10_vault_v2_pskb(
        &pskb, mnemonic, 0, 0,
    ).unwrap();
    assert!(!kassee_web::finalize_protected_vault_test_pskb(&signed).unwrap().is_empty());
    let mut tx = transaction(approved_spk, INPUT_VALUE - FEE, 0, covenant_id);
    tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&signed).unwrap();
    tx.finalize();
    assert!(run_vm(&tx, &vault_entry).is_ok());

    let other_spk = p2pk_spk(12);
    let other_address = kassee_web::encode_p2pk_address(
        &hex::encode(&versioned(&other_spk)[3..35]), Some("testnet-10".into())
    ).unwrap();
    let pending_script = build_protected_vault_pending_script_with_recovery(
        &owner, &versioned(&other_spk), &versioned(&recovery_spk),
        DELAY_DAA, 10_000_000,
    ).unwrap();
    let pending_spk = pay_to_script_hash_script(&pending_script);
    let begin = kassee_web::create_protected_vault_v2_spend_pskb(
        &vault_utxo.to_string(), &hex::encode(owner),
        &serde_json::json!([approved_address]).to_string(),
        &recovery_address, &other_address, DELAY_DAA, true,
        "beginDelay", FEE,
    ).unwrap();
    let begin_signed = kassee_web::sign_testnet10_vault_v2_pskb(
        &begin, mnemonic, 0, 0,
    ).unwrap();
    assert!(!kassee_web::finalize_protected_vault_test_pskb(&begin_signed).unwrap().is_empty());
    let mut begin_tx = transaction(pending_spk.clone(), INPUT_VALUE - FEE, 0, covenant_id);
    begin_tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&begin_signed).unwrap();
    begin_tx.finalize();
    assert!(run_vm(&begin_tx, &vault_entry).is_ok());

    let pending_entry = UtxoEntry::new(INPUT_VALUE - FEE, pending_spk.clone(),
        2_000, false, Some(covenant_id));
    let pending_utxo = serde_json::json!({
        "tx_id": Hash::from_u64_word(1).to_string(), "index": 0,
        "amount": INPUT_VALUE - FEE,
        "script_public_key": pending_spk.script(),
        "block_daa_score": 2000,
        "covenant_id": covenant_id.to_string(),
    });
    let mature = kassee_web::create_protected_vault_v2_pending_spend_pskb(
        &pending_utxo.to_string(), &hex::encode(owner), &recovery_address,
        &other_address, DELAY_DAA, "mature", FEE,
    ).unwrap();
    let mature_signed = kassee_web::sign_testnet10_vault_v2_pskb(
        &mature, mnemonic, 0, 0,
    ).unwrap();
    assert!(!kassee_web::finalize_protected_vault_test_pskb(&mature_signed).unwrap().is_empty());
    let mut mature_tx = transaction(other_spk, INPUT_VALUE - 2 * FEE,
        DELAY_DAA, covenant_id);
    mature_tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&mature_signed).unwrap();
    mature_tx.finalize();
    assert!(run_vm(&mature_tx, &pending_entry).is_ok());

    let cancel = kassee_web::create_protected_vault_v2_pending_spend_pskb(
        &pending_utxo.to_string(), &hex::encode(owner), &recovery_address,
        &other_address, DELAY_DAA, "cancel", FEE,
    ).unwrap();
    let cancel_signed = kassee_web::sign_testnet10_vault_v2_pskb(
        &cancel, recovery_mnemonic, 0, 0,
    ).unwrap();
    assert!(!kassee_web::finalize_protected_vault_test_pskb(&cancel_signed).unwrap().is_empty());
    let mut cancel_tx = transaction(recovery_spk.clone(), INPUT_VALUE - 2 * FEE,
        0, covenant_id);
    cancel_tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&cancel_signed).unwrap();
    cancel_tx.finalize();
    assert!(run_vm(&cancel_tx, &pending_entry).is_ok());

    let emergency = kassee_web::create_protected_vault_v2_spend_pskb(
        &vault_utxo.to_string(), &hex::encode(owner),
        &serde_json::json!([approved_address]).to_string(),
        &recovery_address, &recovery_address, DELAY_DAA, true,
        "emergency", FEE,
    ).unwrap();
    let emergency_signed = kassee_web::sign_testnet10_vault_v2_pskb(
        &emergency, recovery_mnemonic, 0, 0,
    ).unwrap();
    assert!(!kassee_web::finalize_protected_vault_test_pskb(&emergency_signed).unwrap().is_empty());
    let mut emergency_tx = transaction(recovery_spk, INPUT_VALUE - FEE, 0, covenant_id);
    emergency_tx.inputs[0].signature_script = kassee_web::finalized_v2_sigscript_native(&emergency_signed).unwrap();
    emergency_tx.finalize();
    assert!(run_vm(&emergency_tx, &vault_entry).is_ok());
}

fn p2pk_spk_from_key(key: &[u8; 32]) -> ScriptPublicKey {
    let mut script = vec![0x20];
    script.extend_from_slice(key);
    script.push(0xac);
    ScriptPublicKey::from_vec(0, script)
}

fn sign_v2_vault(
    tx: &mut Transaction,
    entry: &UtxoEntry,
    signer: &Keypair,
    redeem_script: &[u8],
    approved: Option<bool>,
    destination: Option<&[u8]>,
    emergency: bool,
) {
    let signature = signature(tx, entry, signer);
    let mut builder = ScriptBuilder::new();
    if let Some(destination) = destination {
        builder.add_data(destination).unwrap();
    }
    if let Some(approved) = approved {
        builder.add_op(if approved { OpTrue } else { OpFalse }).unwrap();
    }
    builder.add_data(&signature).unwrap();
    if emergency {
        builder.add_op(if approved.is_none() { OpTrue } else { OpFalse }).unwrap();
    }
    builder.add_data(redeem_script).unwrap();
    tx.inputs[0].signature_script = builder.drain();
    tx.finalize();
}

fn sign_v2_pending(
    tx: &mut Transaction,
    entry: &UtxoEntry,
    signer: &Keypair,
    redeem_script: &[u8],
    recovery: bool,
) {
    let signature = signature(tx, entry, signer);
    tx.inputs[0].signature_script = ScriptBuilder::new()
        .add_data(&signature).unwrap()
        .add_op(if recovery { OpTrue } else { OpFalse }).unwrap()
        .add_data(redeem_script).unwrap()
        .drain();
    tx.finalize();
}

fn transaction(
    output_spk: ScriptPublicKey,
    output_value: u64,
    sequence: u64,
    covenant_id: Hash,
) -> Transaction {
    let input = TransactionInput::new_with_compute_budget(
        TransactionOutpoint::new(Hash::from_u64_word(1), 0),
        vec![],
        sequence,
        10,
    );
    let mut output = TransactionOutput::new(output_value, output_spk);
    output.covenant = Some(CovenantBinding::new(0, covenant_id));
    let mut tx = Transaction::new(
        1,
        vec![input],
        vec![output],
        0,
        SubnetworkId::default(),
        0,
        vec![],
    );
    tx.finalize();
    tx
}

fn sign_vault_branch(
    tx: &mut Transaction,
    entry: &UtxoEntry,
    owner: &Keypair,
    redeem_script: &[u8],
    approved: bool,
    destination: Option<&[u8]>,
) {
    let signature = signature(tx, entry, owner);
    let mut builder = ScriptBuilder::new();
    if let Some(destination) = destination {
        builder.add_data(destination).unwrap();
    }
    if approved {
        builder.add_op(OpTrue).unwrap();
    } else {
        builder.add_op(OpFalse).unwrap();
    }
    builder.add_data(&signature).unwrap();
    builder.add_data(redeem_script).unwrap();
    tx.inputs[0].signature_script = builder.drain();
    tx.finalize();
}

fn sign_pending(tx: &mut Transaction, entry: &UtxoEntry, owner: &Keypair, redeem_script: &[u8]) {
    let signature = signature(tx, entry, owner);
    tx.inputs[0].signature_script = ScriptBuilder::new()
        .add_data(&signature)
        .unwrap()
        .add_data(redeem_script)
        .unwrap()
        .drain();
    tx.finalize();
}

fn signature(tx: &Transaction, entry: &UtxoEntry, owner: &Keypair) -> Vec<u8> {
    let reused = SigHashReusedValuesUnsync::new();
    let mutable = MutableTransaction::with_entries(tx.clone(), vec![entry.clone(); tx.inputs.len()]);
    let hash = calc_schnorr_signature_hash(&mutable.as_verifiable(), 0, SIG_HASH_ALL, &reused);
    let message = Message::from_digest_slice(hash.as_bytes().as_slice()).unwrap();
    let mut signature = owner.sign_schnorr(message).as_ref().to_vec();
    signature.push(SIG_HASH_ALL.to_u8());
    signature
}

fn run_vm(tx: &Transaction, entry: &UtxoEntry) -> Result<(), TxScriptError> {
    let populated = PopulatedTransaction::new(tx, vec![entry.clone()]);
    let covenants = CovenantsContext::from_tx(&populated).unwrap();
    let sig_cache = Cache::new(10_000);
    let reused = SigHashReusedValuesUnsync::new();
    let ctx = EngineCtx::new(&sig_cache)
        .with_reused(&reused)
        .with_covenants_ctx(&covenants);
    let flags = EngineFlags::default();
    let mut vm =
        TxScriptEngine::from_transaction_input(&populated, &tx.inputs[0], 0, entry, ctx, flags);
    vm.execute()
}

fn p2pk_spk(byte: u8) -> ScriptPublicKey {
    let mut script = vec![0x20];
    script.extend_from_slice(&[byte; 32]);
    script.push(0xac);
    ScriptPublicKey::from_vec(0, script)
}

fn versioned(spk: &ScriptPublicKey) -> Vec<u8> {
    let mut bytes = spk.version().to_be_bytes().to_vec();
    bytes.extend_from_slice(spk.script());
    bytes
}

/// Check every path at the cap and one sompi above it in production consensus.
#[test]
fn ten_kas_ceiling_is_enforced_on_all_six_paths() {
    let owner=Keypair::from_secret_key(secp256k1::SECP256K1,&SecretKey::from_slice(&[7;32]).unwrap());
    let recovery=recovery_keypair();let key=owner.x_only_public_key().0.serialize();
    let approved=p2pk_spk(32);let target=p2pk_spk(33);
    let recovery_spk=p2pk_spk_from_key(&recovery.x_only_public_key().0.serialize());
    let cap=1_000_000_000;let amount=3_000_000_000;let id=Hash::from_u64_word(42);
    let root=build_protected_vault_script_v3(&key,&[versioned(&approved)],&versioned(&recovery_spk),DELAY_DAA,cap).unwrap();
    let pending=build_protected_vault_pending_script_v3(&key,&versioned(&target),&versioned(&recovery_spk),DELAY_DAA,cap).unwrap();
    let time=build_time_locked_destination_script_v2(&key,&versioned(&target),UNLOCK_DAA,cap,&[3;8]).unwrap();
    for fee in [cap,cap+1] {for action in 1..=6 {
        let script=if action==1 {&time}else if action>=5 {&pending}else {&root};
        let entry=UtxoEntry::new(amount,pay_to_script_hash_script(script),1000,false,Some(id));
        let output=match action {2=>approved.clone(),3=>pay_to_script_hash_script(&pending),4|6=>recovery_spk.clone(),_=>target.clone()};
        let mut tx=transaction(output,amount-fee,if action==5 {DELAY_DAA}else{0},id);
        match action {
            1=>{tx.lock_time=UNLOCK_DAA;tx.outputs[0].covenant=None;
                let sig=signature(&tx,&entry,&owner);tx.inputs[0].signature_script=ScriptBuilder::new().add_data(&sig).unwrap().add_data(script).unwrap().drain();tx.finalize();},
            2=>sign_v2_vault(&mut tx,&entry,&owner,script,Some(true),None,true),
            3=>sign_v2_vault(&mut tx,&entry,&owner,script,Some(false),Some(&versioned(&target)),true),
            4=>sign_v2_vault(&mut tx,&entry,&recovery,script,None,None,true),
            5=>sign_v2_pending(&mut tx,&entry,&owner,script,false),
            6=>sign_v2_pending(&mut tx,&entry,&recovery,script,true),_=>unreachable!(),
        }
        assert_eq!(run_vm(&tx,&entry).is_ok(),fee==cap,"action {action}, fee {fee}");
    }}
}

#[test]
fn tangem_two_address_ecdsa_sweep_matches_consensus_and_executes() {
    use kaspa_consensus_core::hashing::sighash::calc_ecdsa_signature_hash;
    use kaspa_consensus_core::mass::MassCalculator;
    let secrets = [1u8,2,3].map(|n| SecretKey::from_slice(&[n;32]).unwrap());
    let keys = secrets.each_ref().map(|s| hex::encode(secp256k1::PublicKey::from_secret_key(secp256k1::SECP256K1,s).serialize()));
    let spk = |i:usize| ScriptPublicKey::from_vec(0, [vec![0x21],hex::decode(&keys[i]).unwrap(),vec![0xab]].concat());
    let entries = (1..=2).map(|i|UtxoEntry::new(100_000_000,spk(i),1_000,false,None)).collect::<Vec<_>>();
    let inputs_json = (0..2).map(|i|serde_json::json!({"tx_id":hex::encode([i as u8+1;32]),"index":i,"amount":100_000_000,
        "script_public_key":entries[i].script_public_key.script(),"block_daa_score":1_000,"covenant_id":null})).collect::<Vec<_>>();
    let plan = kassee_web::tangem_test::prepare(keys.clone(),serde_json::from_value(serde_json::json!(inputs_json)).unwrap(),100.0).unwrap();
    let inputs = (0..2).map(|i|TransactionInput::new(TransactionOutpoint::new(Hash::from_slice(&[i as u8+1;32]),i as u32),vec![],0,1)).collect();
    let mut tx = Transaction::new(0,inputs,vec![TransactionOutput::new(plan.output_amount,spk(0))],0,SubnetworkId::default(),0,vec![]);
    let mut signatures = Vec::new();
    {
        let populated = PopulatedTransaction::new(&tx,entries.clone());
        let reused = SigHashReusedValuesUnsync::new();
        for i in 0..2 {
            let hash = calc_ecdsa_signature_hash(&populated,i,SIG_HASH_ALL,&reused);
            assert_eq!(plan.hashes[i],hash.to_string());
            let sig=secp256k1::SECP256K1.sign_ecdsa(&Message::from_digest_slice(&hash.as_bytes()).unwrap(),&secrets[i+1]);
            signatures.push(hex::encode(sig.serialize_compact()));
        }
    }
    kassee_web::tangem_test::verify_signatures(&plan,&signatures).unwrap();
    if let Ok(path)=std::env::var("KASSIGNER_TANGEM_FIXTURE") {
        std::fs::write(path,serde_json::to_vec(&serde_json::json!({"plan":plan,"signatures":signatures})).unwrap()).unwrap();
    }

    for i in 0..2 { tx.inputs[i].signature_script=[vec![0x41],hex::decode(&signatures[i]).unwrap(),vec![1]].concat(); }
    tx.finalize();
    assert_eq!(plan.transaction_id,tx.id().to_string());
    let populated=PopulatedTransaction::new(&tx,entries.clone());
    let masses=MassCalculator::new(1,10,1_000_000_000_000).calc_non_contextual_masses(&tx);
    assert!(plan.fee>=masses.compute_mass.max(masses.transient_mass/2)*100);
    let covenants=CovenantsContext::from_tx(&populated).unwrap();
    let cache=Cache::new(10_000);let reused=SigHashReusedValuesUnsync::new();
    for i in 0..2 {
        let ctx=EngineCtx::new(&cache).with_reused(&reused).with_covenants_ctx(&covenants);
        TxScriptEngine::from_transaction_input(&populated,&tx.inputs[i],i,&entries[i],ctx,EngineFlags::default()).execute().unwrap();
    }
    let mut wrong=tx.clone();wrong.inputs.swap(0,1);wrong.finalize();
    let bad=PopulatedTransaction::new(&wrong,vec![entries[1].clone(),entries[0].clone()]);
    let bad_ctx=CovenantsContext::from_tx(&bad).unwrap();let reused=SigHashReusedValuesUnsync::new();
    let ctx=EngineCtx::new(&cache).with_reused(&reused).with_covenants_ctx(&bad_ctx);
    assert!(TxScriptEngine::from_transaction_input(&bad,&wrong.inputs[0],0,&entries[1],ctx,EngineFlags::default()).execute().is_err());
}

#[test]
fn standard_send_to_ecdsa_matches_consensus_and_executes() {
    // Generated by Tests/ECDSADestinationChecks.mjs using a public BIP39 vector.
    let fixture:serde_json::Value=serde_json::from_str(include_str!("../../../Tests/Fixtures/StandardECDSASend.json")).unwrap();
    let signed=fixture["signed"].as_str().unwrap();
    kassee_web::verify_standard_p2pk_signatures_native(signed).unwrap();
    let envelope:serde_json::Value=serde_json::from_str(&kassee_web::finalized_history_body_native(signed).unwrap()).unwrap();
    let body=&envelope["body"];
    let outputs=body["outputs"].as_array().unwrap().iter().map(|o|TransactionOutput::new(
        o["amount"].as_str().unwrap().parse().unwrap(),ScriptPublicKey::from_vec(o["scriptPublicKey"]["version"].as_u64().unwrap() as u16,
        hex::decode(o["scriptPublicKey"]["scriptPublicKey"].as_str().unwrap()).unwrap()))).collect::<Vec<_>>();
    assert_eq!(outputs[0].script_public_key.script().len(),35);
    assert_eq!(outputs[0].script_public_key.script()[0],0x21);
    assert_eq!(outputs[0].script_public_key.script()[34],0xab);
    let i=&body["inputs"][0];
    let mut tx=Transaction::new(0,vec![TransactionInput::new(TransactionOutpoint::new(
        Hash::from_slice(&hex::decode(i["previousOutpoint"]["transactionId"].as_str().unwrap()).unwrap()),
        i["previousOutpoint"]["index"].as_u64().unwrap() as u32),
        hex::decode(i["signatureScript"].as_str().unwrap()).unwrap(),
        i["sequence"].as_str().unwrap().parse().unwrap(),1)],outputs,0,SubnetworkId::default(),0,vec![]);
    let entry=UtxoEntry::new(fixture["inputAmount"].as_u64().unwrap(),ScriptPublicKey::from_vec(0,
        hex::decode(fixture["inputScript"].as_str().unwrap()).unwrap()),1,false,None);
    assert_eq!(kassee_web::discovery_transaction_id_native(&body.to_string()).unwrap(),tx.id().to_string());
    run_vm(&tx,&entry).unwrap();
    tx.outputs[0].value+=1;tx.finalize();
    assert!(run_vm(&tx,&entry).is_err());
}


#[test]
fn tangem_normal_send_mixed_receive_change_inputs_match_consensus() {
    use kaspa_consensus_core::hashing::sighash::calc_ecdsa_signature_hash;
    use kaspa_consensus_core::mass::MassCalculator;
    let fixture:serde_json::Value=serde_json::from_str(include_str!("../../../Tests/Fixtures/TangemNormalSend.json")).unwrap();
    let plan:kassee_web::tangem_send::Plan=serde_json::from_value(fixture["plan"].clone()).unwrap();
    let signatures:Vec<String>=serde_json::from_value(fixture["signatures"].clone()).unwrap();
    kassee_web::tangem_send::verify(&plan,&signatures).unwrap();
    let inputs=plan.inputs.iter().zip(&signatures).map(|(i,s)|TransactionInput::new(TransactionOutpoint::new(
        Hash::from_slice(&hex::decode(&i.tx_id).unwrap()),i.index),hex::decode(format!("41{}01",s)).unwrap(),0,1)).collect::<Vec<_>>();
    let outputs=plan.outputs.iter().map(|o|TransactionOutput::new(o.amount,ScriptPublicKey::from_vec(0,o.script_public_key.clone()))).collect();
    let mut tx=Transaction::new(0,inputs,outputs,0,SubnetworkId::default(),0,vec![]);
    let entries=plan.inputs.iter().map(|i|UtxoEntry::new(i.amount,ScriptPublicKey::from_vec(0,i.script_public_key.clone()),1,false,None)).collect::<Vec<_>>();
    assert_eq!(tx.id().to_string(),plan.transaction_id);
    let populated=PopulatedTransaction::new(&tx,entries.clone());
    let covenants=CovenantsContext::from_tx(&populated).unwrap();
    let cache=Cache::new(10000);let reused=SigHashReusedValuesUnsync::new();
    for i in 0..tx.inputs.len(){
        assert_eq!(calc_ecdsa_signature_hash(&populated,i,SIG_HASH_ALL,&reused).to_string(),plan.paths[i].hash);
        let ctx=EngineCtx::new(&cache).with_reused(&reused).with_covenants_ctx(&covenants);
        TxScriptEngine::from_transaction_input(&populated,&tx.inputs[i],i,&entries[i],ctx,EngineFlags::default()).execute().unwrap();
    }
    let masses=MassCalculator::new(1,10,1_000_000_000_000).calc_non_contextual_masses(&tx);
    assert!(plan.fee>=masses.compute_mass.max(masses.transient_mass/2)*100);
    tx.outputs[0].value+=1;tx.finalize();
    let bad=PopulatedTransaction::new(&tx,entries.clone());let covenants=CovenantsContext::from_tx(&bad).unwrap();let reused=SigHashReusedValuesUnsync::new();
    let ctx=EngineCtx::new(&cache).with_reused(&reused).with_covenants_ctx(&covenants);
    assert!(TxScriptEngine::from_transaction_input(&bad,&tx.inputs[0],0,&entries[0],ctx,EngineFlags::default()).execute().is_err());
}

#[test]
fn kip22_hot_wallet_receive_and_change_spends_execute_in_consensus() {
    use kaspa_consensus_core::mass::MassCalculator;
    for (mode,max) in [("standard",false),("privacyFocused",false),("decoy",false),("standard",true)] {
        let (wire,_)=kassee_web::kip22::test_fixture(mode,max).unwrap();
        let signed=kassee_web::kip22::sign(&wire,"abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about").unwrap();
        kassee_web::kip22::verify(&signed).unwrap();
        let obj:serde_json::Value=serde_json::from_slice(&hex::decode(String::from_utf8(hex::decode(&signed).unwrap()[4..].to_vec()).unwrap()).unwrap()).unwrap();
        let obj=&obj[0];
        let body:serde_json::Value=serde_json::from_str(&kassee_web::finalized_history_body_native(&signed).unwrap()).unwrap();
        let body=&body["body"];
        let inputs=body["inputs"].as_array().unwrap().iter().map(|v|TransactionInput::new(TransactionOutpoint::new(
            Hash::from_slice(&hex::decode(v["previousOutpoint"]["transactionId"].as_str().unwrap()).unwrap()),v["previousOutpoint"]["index"].as_u64().unwrap() as u32),
            hex::decode(v["signatureScript"].as_str().unwrap()).unwrap(),0,1)).collect();
        let outputs=body["outputs"].as_array().unwrap().iter().map(|v|TransactionOutput::new(v["amount"].as_str().unwrap().parse().unwrap(),
            ScriptPublicKey::from_vec(0,hex::decode(v["scriptPublicKey"]["scriptPublicKey"].as_str().unwrap()).unwrap()))).collect();
        let mut tx=Transaction::new(0,inputs,outputs,0,SubnetworkId::default(),0,vec![]);
        let entries=obj["inputs"].as_array().unwrap().iter().map(|v|UtxoEntry::new(v["utxoEntry"]["amount"].as_u64().unwrap(),
            ScriptPublicKey::from_vec(0,hex::decode(&v["utxoEntry"]["scriptPublicKey"].as_str().unwrap()[4..]).unwrap()),1,false,None)).collect::<Vec<_>>();
        let populated=PopulatedTransaction::new(&tx,entries.clone());let covenants=CovenantsContext::from_tx(&populated).unwrap();
        let cache=Cache::new(10000);let reused=SigHashReusedValuesUnsync::new();
        for i in 0..tx.inputs.len() {
            let ctx=EngineCtx::new(&cache).with_reused(&reused).with_covenants_ctx(&covenants);
            TxScriptEngine::from_transaction_input(&populated,&tx.inputs[i],i,&entries[i],ctx,EngineFlags::default()).execute().unwrap();
        }
        let masses=MassCalculator::new(1,10,1_000_000_000_000).calc_non_contextual_masses(&tx);
        let expected_mass=94+1153*tx.inputs.len() as u64+tx.outputs.iter().map(|o| {
            let n=o.script_public_key.script().len() as u64;18+n+10*(2+n)
        }).sum::<u64>();
        assert_eq!(masses.compute_mass,expected_mass);
        assert!(1_000_000>=masses.compute_mass.max(masses.transient_mass/2)*100);
        tx.outputs[0].value+=1;tx.finalize();let bad=PopulatedTransaction::new(&tx,entries.clone());let covenants=CovenantsContext::from_tx(&bad).unwrap();let reused=SigHashReusedValuesUnsync::new();
        let ctx=EngineCtx::new(&cache).with_reused(&reused).with_covenants_ctx(&covenants);
        assert!(TxScriptEngine::from_transaction_input(&bad,&tx.inputs[0],0,&entries[0],ctx,EngineFlags::default()).execute().is_err());
    }
}
