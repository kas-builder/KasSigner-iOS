// Executes the actual M5 wallet parser, derivation, signing and serializer
// through its host-only driver. Seeds are published BIP39 test vectors only.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";
import {spawnSync} from "node:child_process";
import {createHash} from "node:crypto";
const file = path.resolve("KasSigner/Resources/Web/pkg/kassee_tx.js");
const runtime = await import(pathToFileURL(file));
runtime.initSync({module:fs.readFileSync(file.replace(/\.js$/, "_bg.wasm"))});
const signer = path.resolve(process.argv[2] ?? "tmp/covenants-mainnet-migration/m5-host-target/debug/vault-host-signer");
const resultFile = path.resolve(process.argv[3] ?? "tmp/covenants-mainnet-migration/hardware-vault-context-results.json");
const ownerPhrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
const recoveryPhrase = "legal winner thank year wave sausage worth useful legal winner thank yellow";
const owner = JSON.parse(runtime.restore_testnet10_wallet(ownerPhrase)).wallet;
const recovery = JSON.parse(runtime.restore_testnet10_wallet(recoveryPhrase)).wallet;
const approved = recovery.receive_addresses[3], other = owner.receive_addresses[6];
const decode = wire => JSON.parse(Buffer.from(Buffer.from(wire,"hex").subarray(4).toString(),"hex").toString())[0];
const utxo = (script, amount=100_000_000) => ({tx_id:"11".repeat(32), index:0, amount,
  script_public_key:[...Buffer.from(`aa20${runtime.blake2b_hash(script)}87`,"hex")],
  block_daa_score:1000, covenant_id:"22".repeat(32)});
const cases = [], originals = new Map();
const prepare=(wire,chain,index,network="testnet-10",kpub=owner.kpub)=>runtime.pskt_prepare_vault_signing(wire,chain,index,network,kpub);
function add(id, wire, chain, index, active, network="testnet-10") {
  const prepared = prepare(wire, chain, index, network, active===1 ? recovery.kpub : owner.kpub);
  const relay = runtime.pskt_relay_to_kspt_v2(prepared);
  assert.equal(Buffer.from(relay,"hex")[4],5);
  cases.push({id,relay,active}); originals.set(id,prepared);
  return {id,relay,active,prepared};
}
let rootCase, recoveryCase, pendingCase, timeCase, beginCase;
for (const index of [0,19,20,511,65536,2147483647]) {
  const recoveryChain = index % 2;
  const recoveryKey = runtime.derive_vault_signing_public_key(recovery.kpub,recoveryChain,index);
  const recoveryAddress = runtime.encode_p2pk_address(recoveryKey,"testnet-10");
  for (const version of [2,3]) {
    const descriptor = JSON.parse(runtime.derive_protected_vault_versioned(owner.kpub,index,
      JSON.stringify([approved]),recoveryAddress,600n,true,"testnet-10",version));
    assert.equal(descriptor.owner_public_key,runtime.derive_vault_signing_public_key(owner.kpub,0,index));
    const pending = JSON.parse(runtime.derive_protected_vault_pending_versioned(
      descriptor.owner_public_key,other,recoveryAddress,600n,version));
    for (const mode of ["approved","beginDelay","emergency"]) {
      const target = mode === "approved" ? approved : mode === "emergency" ? recoveryAddress : other;
      const wire = runtime.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(descriptor.redeem_script_hex)),
        descriptor.owner_public_key,JSON.stringify([approved]),recoveryAddress,target,600n,true,mode,500_000n,version);
      const result = add(`v${version}-i${index}-${mode}`,wire,mode === "emergency" ? recoveryChain : 0,index,mode === "emergency" ? 1 : 0);
      if (index === 20 && version === 3) { if(mode === "approved") rootCase=result; if(mode === "emergency") recoveryCase=result; if(mode === "beginDelay") beginCase=result; }
    }
    for (const mode of ["mature","cancel"]) {
      const wire = runtime.create_protected_vault_versioned_pending_spend_pskb(JSON.stringify(utxo(pending.redeem_script_hex,99_500_000)),
        descriptor.owner_public_key,recoveryAddress,other,600n,mode,500_000n,version);
      const result=add(`v${version}-i${index}-${mode}`,wire,mode === "cancel" ? recoveryChain : 0,index,mode === "cancel" ? 1 : 0);
      if(index === 20 && version === 3 && mode === "mature") pendingCase=result;
    }
    // Time-lock generations are 1/2 rather than protected-vault 2/3.
    const timeVersion=version-1;
    const time=JSON.parse(runtime.derive_time_locked_destination_versioned(owner.kpub,index,approved,
      10_000n,"testnet-10","03".repeat(8),timeVersion));
    const wire=runtime.create_time_locked_claim_pskb_versioned(JSON.stringify(utxo(time.redeem_script_hex)),
      time.owner_public_key,approved,10_000n,time.nonce_hex,500_000n,timeVersion);
    const timeResult = add(`time${timeVersion}-i${index}`,wire,0,index,0);
    if(index === 20 && timeVersion === 2) timeCase = timeResult;
  }
}
// Preserve the older cancellation-only V2 policy as well.
const legacyRecovery = recovery.change_addresses[19];
const legacy = JSON.parse(runtime.derive_protected_vault_versioned(owner.kpub,20,
  JSON.stringify([approved]),legacyRecovery,600n,false,"testnet-10",2));
for (const mode of ["approved","beginDelay"]) {
  const wire=runtime.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(legacy.redeem_script_hex)),
    legacy.owner_public_key,JSON.stringify([approved]),legacyRecovery,mode === "approved" ? approved : other,
    600n,false,mode,500_000n,2);
  add(`legacy-cancel-only-${mode}`,wire,0,20,0);
}
const legacyPending=JSON.parse(runtime.derive_protected_vault_pending_versioned(legacy.owner_public_key,other,legacyRecovery,600n,2));
for (const mode of ["mature","cancel"]) {
  const wire=runtime.create_protected_vault_versioned_pending_spend_pskb(JSON.stringify(utxo(legacyPending.redeem_script_hex)),
    legacy.owner_public_key,legacyRecovery,other,600n,mode,500_000n,2);
  add(`legacy-cancel-only-${mode}`,wire,mode === "cancel" ? 1 : 0,mode === "cancel" ? 19 : 20,mode === "cancel" ? 1 : 0);
}
// Multi-address matching must check the final list entry as well as the first.
for (const version of [2,3]) for (const count of [2,3,4,5]) {
  const approvedList=recovery.receive_addresses.slice(1,1+count), rec=recovery.change_addresses[19];
  const d=JSON.parse(runtime.derive_protected_vault_versioned(owner.kpub,20,JSON.stringify(approvedList),rec,600n,true,"testnet-10",version));
  for(const mode of ["approved","beginDelay","emergency"]) {
    const target=mode==="approved" ? approvedList.at(-1) : mode==="emergency" ? rec : other;
    const wire=runtime.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(d.redeem_script_hex)),
      d.owner_public_key,JSON.stringify(approvedList),rec,target,600n,true,mode,500_000n,version);
    add(`multi-v${version}-${count}-${mode}`,wire,mode==="emergency" ? 1:0,mode==="emergency" ? 19:20,mode==="emergency" ? 1:0);
  }
}
for (const delay of [1,16,17,127,128,32767,32768,4294967295]) {
  const rec=recovery.receive_addresses[19], n=BigInt(delay);
  const d=JSON.parse(runtime.derive_protected_vault_versioned(owner.kpub,20,JSON.stringify([approved]),rec,n,true,"testnet-10",3));
  add(`delay-${delay}-start`,runtime.create_protected_vault_versioned_spend_pskb(JSON.stringify(utxo(d.redeem_script_hex)),
    d.owner_public_key,JSON.stringify([approved]),rec,other,n,true,"beginDelay",500_000n,3),0,20,0);
  const pending=JSON.parse(runtime.derive_protected_vault_pending_versioned(d.owner_public_key,other,rec,n,3));
  add(`delay-${delay}-mature`,runtime.create_protected_vault_versioned_pending_spend_pskb(JSON.stringify(utxo(pending.redeem_script_hex)),
    d.owner_public_key,rec,other,n,"mature",500_000n,3),0,20,0);
}
for(const lock of [1,16,17,499999999999]) {
  const t=JSON.parse(runtime.derive_time_locked_destination_versioned(owner.kpub,20,approved,BigInt(lock),"testnet-10","03".repeat(8),2));
  add(`absolute-${lock}`,runtime.create_time_locked_claim_pskb_versioned(JSON.stringify(utxo(t.redeem_script_hex)),
    t.owner_public_key,approved,BigInt(lock),t.nonce_hex,500_000n,2),0,20,0);
}
// Public offline mainnet-format checks do not fund or broadcast a transaction.
for(const base of [rootCase,recoveryCase,timeCase]) {
  const object=decode(base.prepared);delete object.inputs[0].proprietaries.vaultSigningPath;
  const props=object.inputs[0].proprietaries;
  if(props.protectedVaultV2Destination) {
    const key=JSON.parse(runtime.decode_address(props.protectedVaultV2Destination)).payload;
    props.protectedVaultV2Destination=runtime.encode_p2pk_address(key,"mainnet");
  }
  const wire=Buffer.concat([Buffer.from("PSKB"),Buffer.from(Buffer.from(JSON.stringify([object])).toString("hex"))]).toString("hex");
  add(`mainnet-format-${base.id}`,wire,0,20,base.active,"mainnet");
}
function locations(relay) {
  const data=Buffer.from(relay,"hex"); let p=46;
  const length=data.readUInt16LE(p); p+=2+length;
  p+=32+4+8+8+1+2;
  const spkLength=data[p++],spk=p;p+=spkLength;
  const count=data[p++];p+=66*count;
  const redeemLength=data.readUInt16LE(p);p+=2;const redeem=p;p+=redeemLength;
  const context=p;p+=7; if(data[context]===3)p+=36; const output=p;
  p+=8+2;const outputLength=data[p++],outputScript=p;p+=outputLength;
  return {spk,redeem,context,output,outputScript,trailer:p};
}
// Fail before displaying a QR if the canonical request is contradictory.
const encode = object => Buffer.concat([Buffer.from("PSKB"),Buffer.from(Buffer.from(JSON.stringify([object])).toString("hex"))]).toString("hex");
assert.equal(prepare(rootCase.prepared,0,20),rootCase.prepared);
for (const [chain,index] of [[0,21],[2,20],[0,2147483648]]) {
  assert.throws(()=>prepare(rootCase.prepared,chain,index));
}
for (const [chain,index] of [[2,0],[0,2147483648]]) {
  assert.throws(()=>runtime.derive_vault_signing_public_key(owner.kpub,chain,index));
}
for (const [base,mutate] of [
  [rootCase,o=>o.inputs[0].sequence=1],
  [timeCase,o=>o.global.fallbackLockTime=9999],
  [recoveryCase,o=>o.outputs[0].scriptPublicKey=decode(rootCase.prepared).outputs[0].scriptPublicKey],
  [rootCase,o=>o.global.proprietaries.kasSignerKSPTV4=true],
  [rootCase,o=>o.inputs[0].proprietaries.stealthTweak="00".repeat(32)]
]) {
  const object=decode(base.prepared);mutate(object);
  assert.throws(()=>prepare(encode(object),0,20,"testnet-10",base.active===1 ? recovery.kpub : owner.kpub));
}
assert.throws(()=>prepare(rootCase.prepared,0,20,"testnet-10",recovery.kpub),/Selected account or path/);
assert.throws(()=>prepare(recoveryCase.prepared,0,20,"testnet-10",owner.kpub),/Selected account or path/);
let negatives=0;
function reject(id, base, mutate, active=base.active) {
  const bytes=Buffer.from(base.relay,"hex");mutate(bytes,locations(base.relay));
  cases.push({id,relay:bytes.toString("hex"),active,negative:true});negatives++;
}
for(const base of [rootCase,recoveryCase,pendingCase]) {
  reject(`${base.id}-wrong-active`,base,()=>{},base.active ^ 1);
  reject(`${base.id}-no-active`,base,()=>{},null);
  reject(`${base.id}-wrong-index`,base,(b,l)=>b.writeUInt32LE(21,l.context+2));
  reject(`${base.id}-wrong-chain`,base,(b,l)=>b[l.context+1]^=1);
}
const legacyRoot=cases.find(c=>c.id === "legacy-cancel-only-approved");
reject("legacy-root-recovery-is-disabled",legacyRoot,(b,l)=>b[l.context]=4);
reject("early-time-lock",timeCase,b=>b.writeBigUInt64LE(9999n,10));
reject("hardened-index",rootCase,(b,l)=>b.writeUInt32LE(0x80000000,l.context+2));
reject("invalid-chain",rootCase,(b,l)=>b[l.context+1]=2);
reject("invalid-role",rootCase,(b,l)=>b[l.context]=7);
reject("cancel-on-root",recoveryCase,(b,l)=>b[l.context]=6);
reject("changed-funded-script",rootCase,(b,l)=>b[l.spk+2]^=1);
reject("changed-redeem",rootCase,(b,l)=>b[l.redeem+10]^=1);
reject("redirect-recovery",recoveryCase,(b,l)=>b[l.outputScript+2]^=1);
reject("redirect-pending-completion",pendingCase,(b,l)=>b[l.outputScript+2]^=1);
reject("changed-maturity-sequence",pendingCase,b=>b[92]^=1);
reject("unknown-request-version",rootCase,b=>b[4]=6);
cases.push({id:"truncated-context",relay:rootCase.relay.slice(0,2*(locations(rootCase.relay).context+5)),active:0,negative:true});negatives++;
cases.push({id:"extra-request-bytes",relay:rootCase.relay+"99",active:0,negative:true});negatives++;
reject("invalid-network",rootCase,(b,l)=>b[l.context+6]=2);
reject("unapproved-immediate-output",rootCase,(b,l)=>b[l.outputScript+2]^=1);
reject("wrong-pending-hash",beginCase,(b,l)=>b[l.outputScript+2]^=1);
reject("wrong-pending-destination",beginCase,(b,l)=>b[l.context+7+3]^=1);
// Change instructions while supplying a matching funded P2SH hash. This reaches
// full rule validation rather than stopping at the hash check.
function instructions(script,base=0) {
  const result=[];let p=0;
  while(p<script.length) {
    const at=p,op=script[p++];result.push(base+at);let n=0;
    if(op>=1&&op<=75)n=op;
    else if(op===0x4c)n=script[p++];
    else if(op===0x4d){n=script.readUInt16LE(p);p+=2;}
    if(n) {
      const data=script.subarray(p,p+n);
      if((n===80&&data[0]===0x63)||(n!==36&&n!==32&&n!==8&&n>20&&data.subarray(-4).equals(Buffer.from([0,0xc3,0x88,0x51])))) {
        result.push(...instructions(data,base+p));
      }
      p+=n;
    }
  }return result;
}
for(const base of [rootCase,pendingCase,timeCase,legacyRoot]) {
  const l=locations(base.relay),n=Buffer.from(base.relay,"hex").readUInt16LE(l.redeem-2);
  const script=Buffer.from(base.relay,"hex").subarray(l.redeem,l.redeem+n);
  for(const offset of instructions(script)) reject(`${base.id}-rule-${offset}`,base,(b,pos)=>{
    b[pos.redeem+offset]^=1;
    Buffer.from(runtime.blake2b_hash(b.subarray(pos.redeem,pos.redeem+n).toString("hex")),"hex").copy(b,pos.spk+2);
  });
}
reject("legacy-input-below-script-floor",legacyRoot,(b,l)=>{
  b.writeBigUInt64LE(9_000_000n,84);b.writeBigUInt64LE(8_500_000n,l.output);
});
const legacyBegin=cases.find(c=>c.id==="legacy-cancel-only-beginDelay");
reject("legacy-pending-output-below-script-floor",legacyBegin,(b,l)=>{
  b.writeBigUInt64LE(10_100_000n,84);b.writeBigUInt64LE(9_600_000n,l.output);
});
reject("amount-outside-script-integer-domain",rootCase,(b,l)=>{
  b.writeBigUInt64LE(0xffffffffffffffffn,84);b.writeBigUInt64LE(0xffffffffffffffffn-500_000n,l.output);
});
reject("unspendable-approved-key",rootCase,(b,l)=>{
  const n=b.readUInt16LE(l.redeem-2),script=b.subarray(l.redeem,l.redeem+n);
  const address=Buffer.from(decode(rootCase.prepared).outputs[0].scriptPublicKey,"hex");
  const at=script.indexOf(address);assert.ok(at>=0);
  script.fill(0xff,at+3,at+35);b.fill(0xff,l.outputScript+1,l.outputScript+33);
  Buffer.from(runtime.blake2b_hash(script.toString("hex")),"hex").copy(b,l.spk+2);
});
for(const base of [rootCase,pendingCase,timeCase]) for(const api of ["response","raw","multiaddr","multisig"]) {
  cases.push({...base,id:`${base.id}-no-context-${api}`,strip_context:true,api,negative:true,
    expectedError:"VaultSigningContextRequired"});negatives++;
}
// A fake generic redeem cannot be substituted to evade the known-vault rule.
{
  const object=decode(rootCase.prepared);delete object.inputs[0].proprietaries.vaultSigningPath;
  object.inputs[0].redeemScript=`20${object.inputs[0].proprietaries.protectedVaultV2Signer}ad51`;
  cases.push({id:"substituted-legacy-redeem",relay:runtime.pskt_relay_to_kspt_v2(encode(object)),active:0,negative:true,
    expectedError:"InvalidVaultSigningContext"});negatives++;
}
assert.equal(new Set(cases.map(c=>c.id)).size,cases.length,"Duplicate hardware case ID");
const start=spawnSync(signer,[],{input:JSON.stringify(cases),encoding:"utf8",maxBuffer:16*1024*1024});
assert.equal(start.status,0,start.stderr);
const results=JSON.parse(start.stdout);assert.equal(results.length,cases.length);
// Exercise actual SVG generation and reassembly of modeled KQ v2 transport
// envelopes. Camera/optical decoding and the physical M5 remain manual tests.
function checkQR(hex) {
  const payload=Buffer.from(hex,"hex"),frames=JSON.parse(runtime.generate_qr_frames(hex));
  assert.ok(frames.length>1);
  frames.forEach((f,i)=>{assert.equal(f.frame_num,i);assert.equal(f.total_frames,frames.length);assert.ok(f.svg.startsWith("<svg"));});
  const digest=createHash("sha256").update(payload).digest(),size=Math.ceil(payload.length/frames.length);
  const packets=frames.map((_,i)=>{
    const fragment=payload.subarray(i*size,Math.min((i+1)*size,payload.length));
    const h=Buffer.alloc(33);h.write("KQ");h[2]=2;h[3]=1;digest.copy(h,4,16,24);
    h.writeUInt16BE(payload.length,12);digest.copy(h,14,0,16);h[30]=i;h[31]=frames.length;h[32]=fragment.length;
    return Buffer.concat([h,fragment,Buffer.alloc(Math.max(0,20-fragment.length))]).toString("hex");
  }).reverse();
  runtime.reset_qr_decoder();
  for(let i=0;i<packets.length;i++) {
    const result=runtime.decode_qr_frame(packets[i]);
    if(i===packets.length-1) assert.equal(result,hex);
    else {assert.equal(result,"");assert.equal(runtime.decode_qr_frame(packets[i]),"");}
  }
}
const outputs=[];
for(let i=0;i<cases.length;i++) {
  const test=cases[i],result=results[i]; assert.equal(result.id,test.id);
  if(test.negative) {assert.ok(result.error,`${test.id} unexpectedly signed`);
    if(test.expectedError) assert.ok(result.error.includes(test.expectedError),`${test.id}: ${result.error}`);continue;}
  assert.ok(result.signed,`${test.id}: ${result.error}`);
  assert.equal(Buffer.from(result.signed,"hex")[4],5);
  checkQR(test.relay);checkQR(result.signed);
  const prepared=originals.get(test.id);
  const merged=runtime.pskt_verify_and_merge_signed_kspt(result.signed,test.relay,prepared);
  const object=decode(merged);
  assert.equal(Object.keys(object.inputs[0].partialSigs).length,1);
  const hint=object.inputs[0].proprietaries.vaultSigningPath;
  const network=hint.network===1 ? "testnet-10" : "mainnet";
  const destination=hint.action===3 ? object.inputs[0].proprietaries.protectedVaultV2Destination
    : runtime.encode_p2pk_address(object.outputs[0].scriptPublicKey.slice(6,70),network);
  assert.equal(result.review.destination,destination,`${test.id} review destination`);
  assert.equal(result.review.network,hint.network);
  assert.equal(result.review.recovery,hint.action===4||hint.action===6);
  assert.equal(result.review.absolute,hint.action===1);
  const expectedDaa=hint.action===1 ? object.global.fallbackLockTime
    : test.id.startsWith("delay-") ? Number(test.id.split("-")[1]) : 600;
  assert.equal(result.review.daa,expectedDaa);
  const expectedVersion=hint.action===1 ? (test.id.startsWith("time1-") ? 1:2)
    : /^(v2-|multi-v2-|legacy-)/.test(test.id) ? 2:3;
  assert.equal(result.review.version,expectedVersion);
  assert.equal(result.review.action,[null,"Time-lock claim","Approved withdrawal","Start security delay","Recover funds","Complete withdrawal","Recover funds"][hint.action]);
  outputs.push({id:test.id,merged});
  // The signature does not commit derivation metadata as a consensus field;
  // the canonical request/return comparison must independently bind it.
  const altered=Buffer.from(result.signed,"hex");const l=locations(result.signed);altered[l.context+2]^=1;
  assert.throws(()=>runtime.pskt_verify_and_merge_signed_kspt(altered.toString("hex"),test.relay,prepared),/does not match/);
  const changedNetwork=Buffer.from(result.signed,"hex");changedNetwork[l.context+6]^=1;
  assert.throws(()=>runtime.pskt_verify_and_merge_signed_kspt(changedNetwork.toString("hex"),test.relay,prepared),/does not match/);
}
fs.writeFileSync(resultFile,JSON.stringify(outputs));
console.log(`PASS: ${outputs.length} actual firmware signing round trips; ${negatives} invalid requests rejected; ${outputs.length} changed paths and ${outputs.length} changed networks rejected; ${outputs.length*2} SVG/reassembly checks passed.`);
