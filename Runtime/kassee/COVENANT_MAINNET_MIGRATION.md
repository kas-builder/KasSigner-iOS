> Current candidate: Mainnet and Testnet are enabled in code. Historical entries below describe earlier stages, not the current release decision. See [release validation](../../docs/RELEASE_VALIDATION.md) for the authoritative build/test gate and pending device checks.

# Covenant mainnet migration

## Contract foundation (first batch)

New script builders are introduced separately from the existing funded
Testnet contracts:

- Time-lock V2: `build_time_locked_destination_script_v2`.
- Protected Vault V3: `build_protected_vault_script_v3`.
- Protected Vault V3 pending stage: `build_protected_vault_pending_script_v3`.

The new builders enforce a positive output and
`0 <= input_amount - output_amount <= maximum_fee`. A balance smaller than the
maximum fee is therefore not intrinsically unspendable. This does not establish
that every positive output can pay future fees or satisfy node dust/mass policy.

V3 always permits the independent recovery key to send the original or pending
funds to the fixed recovery destination. There is no recovery-mode parameter in
the V3 public builder. Owner withdrawals to approved destinations are immediate;
other destinations must first create the exact destination-bound pending script.

New relative delays must fit `1..=u32::MAX`; absolute DAA locks must be in
`1..500_000_000_000`. These are consensus domains, not a user-interface minimum
duration. The existing user-selectable delay controls are unchanged.

## Compatibility and temporary legacy safeguards

Existing builders retain their byte encoding. Snapshot tests compare their
script hashes with the pre-migration bundled runtime, including both V2 recovery
modes and one/five approved destinations. Existing outputs cannot be upgraded
in place by regenerating their redeem scripts with a corrected fee check.

The existing Testnet funding export rejects deposits below its scripts' 0.1 KAS
balance floor. Its V2 delayed-withdrawal builder rejects a pending balance below
that floor. These are preventive gates, not repairs for already locked outputs.

Versioned WASM derivation, funding, and spending APIs now support the new
contracts. New Testnet creation flows now select Protected Vault V3 and time-lock
V2. Existing records and saved drafts keep their original versions. Mainnet
remains disabled.

Saved records carry an optional script version. Missing versions reconstruct
Protected Vault V2 or time-lock V1, preserving older backups. New versions survive
storage, reassociation, status changes, export, import, and reload. Recovery
imports reconstruct the recorded script version and reject changed versions or
inconsistent rules; V3 cancellation-only records are rejected.

The versioned funding API reconstructs the entire descriptor from the wallet's
public account key before using its address. A changed version, nonce, owner,
fee policy, network, or address cannot bypass this check. Existing legacy funding
and signing exports remain available for compatibility. Transaction witnesses
reuse the existing protected-vault path encoding; the historical V2 names of
those witness/signing helpers do not select the contract version.

## Verification reference

The separate consensus-test crate pins production Rusty Kaspa v2.1.0:
`01b532e8b553523216471682649693af92f0fd16`. It uses that revision's actual
`TxScriptEngine` and covenant authorization context, with version-1 compute
budgets. The wallet runtime dependency lockfile is independent.

Regression tests cover the old balance-floor behavior, corrected small-balance
claims and transitions, both pending exits, exact/excess fee caps, zero outputs,
value creation, lock comparisons, disabled sequences, destination substitution,
wrong signatures, missing bindings, extra inputs/outputs, parameter domains,
maximum supported script sizes, and legacy script identity.

These script-engine tests are not full contextual maturity, mempool acceptance,
live-network, hardware-signing, or backup-restoration tests.

Verified on November 11, 2026:

- Fresh runtime suite: 58 passed, using
  `cargo test --offline --locked --manifest-path Runtime/kassee/Cargo.toml`.
- Fresh production-reference suite: 20 passed (16 existing tests plus four new
  regressions), using
  `cargo test --locked --manifest-path Runtime/kassee/consensus-tests/Cargo.toml`.
- Release WASM built with the locked runtime dependencies. Direct checks of the
  generated module reject unsafe legacy funding/pending balances, accept a
  pending balance at the legacy floor, retain immediate withdrawals, and reject
  mainnet creation. The installed WASM SHA-256 prefix is `fd09cbb9ae13f6c7`.
- JavaScript syntax and Git whitespace checks passed.

The older prebuilt binaries used during the initial audit contained different
test inventories; those earlier counts do not describe the current source suite.

Second batch verified on November 11, 2026:

- 58 runtime tests and 21 production-reference script-engine tests passed.
  The added test builds, signs, finalizes, and executes both contract generations
  through every Protected Vault path and both time-lock claim versions.
- `node Runtime/kassee/tests/versioned-vaults.mjs` passed against the installed
  release WASM. It exercises descriptor version selection, funding below the old
  balance floor, legacy compatibility, pending spends, and descriptor tampering.
- The iOS simulator build and 33 selected tests passed: covenant version
  compatibility, recovery persistence, and funding plans. This includes old
  backup imports and corrected-contract export/import/reload.
- Installed release WASM SHA-256 prefix: `468d9f1af00012cd`.

## New Testnet creation and recovery UI

New Protected Vault drafts record V3 and always use immediate recovery to the
fixed recovery address, from either the vault or a pending withdrawal. Setup
shows one Recovery section; both recovery stages use the same Recover Funds
action. Older V2 drafts retain their policy picker and original semantics.
Existing native form styling and delay controls, including one minute, remain.

New time-lock drafts record V2. Previously saved drafts without a version remain
V1. Reopening, reassociating, exporting, and importing a draft preserves that
selection rather than regenerating it under a different contract.

Both creation flows fund through the full versioned descriptor validation.
Protected Vault funding additionally rederives the saved owner, rules, script,
and address before constructing a transaction. Existing app deposit minimums
remain in place pending fee-policy and relay validation. No M5Stack firmware or
mainnet availability changes are included in this batch.

Third batch verified on November 11, 2026:

- iOS simulator build and 35 selected tests passed: four covenant compatibility,
  thirteen funding-plan, and eighteen recovery-persistence tests.
- New integration coverage constructs funding transactions through the Swift,
  JavaScript, and installed WASM layers for both corrected contracts and rejects
  a changed saved vault address. Draft coverage verifies legacy defaults,
  reassociation, export/import/reload, and rejection of unsupported or
  cancellation-only V3 setup policies.
- Installed-runtime Node regression suite and Git whitespace checks passed.
- Live Testnet acceptance and physical-device UI/lifecycle checks remain manual
  verification gates; this batch does not broadcast transactions.

## Vault fee and relay preflight

`vault_transaction_policy` sizes the finalizer's actual witness on a temporary
clone, using a 64-byte Schnorr placeholder only for unsigned inputs. No placeholder
signature is returned, persisted, or broadcast. Production-reference tests compare
unsigned estimates, signed estimates, and Rusty Kaspa's actual mass calculator
for both contract generations and every withdrawal/recovery path.

The checks include version-1 compute budgets, covenant-binding bytes, tagged
UTXO storage plurality, native transaction dimensions, the wallet dust threshold,
duplicate inputs, value conservation, and production block mass limits. Funding
retains existing input covenant IDs for accurate storage accounting.

The production node's default minimum relay fee is priced on the larger of
compute and normalized transient mass, excluding storage. Normal fee targets
include normalized storage mass. The app rebuilds spends until their fees cover
the recalculated output-dependent target; it never raises the contract fee cap.
For delayed withdrawals, both prospective pending exits must pass the current
default relay/mass checks before the first transaction is signed.

User-approved policy: normal fees are the default. If that target cannot be met
within the balance/cap, or its quote cannot be fetched, the app may offer a
transaction satisfying the default minimum relay fee. A native confirmation is
required before using that lower-fee transaction, bound to its exact PSKB.
Changed proposals require fresh confirmation. Verified UTXOs and all other
checks remain required. Funding rejects insufficient custom relay fees before
signing. Vault spends are checked before/after signing and again in the native
PSKB finalizer before network submission.

These checks do not prove contextual maturity or live mempool acceptance. A
node can configure a higher relay floor, and congestion can prevent confirmation
of a default-relay-fee transaction. Future fee changes can exceed the fixed
0.1 KAS spend cap; fallback cannot repair that contract limitation. Recipient
wallet support for subsequently spending tagged withdrawal/recovery outputs
also remains part of the mainnet lifecycle verification.

Fourth batch verified on November 11, 2026:

- 61 runtime tests, 21 production-reference tests, and 35 selected iOS simulator
  tests passed. Production calculator parity covers unsigned/signed witness
  sizing for every covered Protected Vault and time-lock generation/path.
- The installed-WASM Node suite passed, including tagged funding-input
  plurality, insufficient relay fees, excessive storage mass, and witness sizing.
- Swift integration checks cover funding fee rejection, both prospective
  pending exits, normal fee calculation, fee-cap enforcement, explicit-fallback
  proposals, and fallback proposals when the normal quote is unavailable.
- Release WASM SHA-256 prefix: `5465702c21db072a`. Git whitespace checks passed.
- No live transactions were broadcast by these tests. Physical-device alert
  interaction and updated live Testnet lifecycle verification remain manual.

## Hardware transport checkpoint

See [COVENANT_HARDWARE_SIGNING.md](COVENANT_HARDWARE_SIGNING.md) for the pinned
firmware audit, isolated M5 branch, completed metadata/return-verification fixes,
exact active-seed recovery/path support, actual-firmware signature verification,
complete known-template/device-review implementation, and remaining physical
device/QR requirements. Firmware main and the
installed device are unchanged. Mainnet remains disabled.

## Remaining implementation gates

- Updated-record recovery merging is implemented and simulator-verified (see checkpoint below);
  independent-device backup/recovery lifecycle verification remains required.
- Live-node fee/relay and contextual validation; review long-term fixed-cap fee limitations before mainnet.
- Physical verification of the implemented M5Stack known-contract validation and
  review; legacy vault requests now require the new signing format by user choice.
- Physical verification of the implemented app hardware-vault QR integration;
  123 actual-firmware host signatures already pass production script execution.
- Mainnet network/node/history integration and per-outpoint tracking.
- Manual end-to-end verification of implemented Testnet external pending discovery;
  external completion confirmation, spent-address reuse and independent backup/recovery tests remain.
- Raspberry Pi/ntfy notifications, deferred by request.
- Physical-device, full consensus/policy, Testnet lifecycle, and separately
  authorized small-mainnet trials before enabling mainnet funding.

## App hardware-vault integration checkpoint

Time-lock claims and Protected Vault owner/recovery paths now use the existing
QR signing screens with a context-bound return to the originating authenticated
broadcast flow. Both funding flows expose M5 signing on Testnet, while local
Testnet signing remains optional when its seed is stored. Recovery hardware
preparation uses public account data only. The selected public derivation path
must match the funded script before a QR is emitted. Mainnet sessions remain
blocked; no further firmware code changed in this batch.

See COVENANT_HARDWARE_SIGNING.md for the new test evidence and physical QA plan.
Funding still reviews address/amount on M5 rather than the complete new output
policy. The user selected retaining app descriptor/address verification; no
additional funding-policy firmware implementation is required. Controlled
firmware build/upgrade, device QA, live-node validation and the other remaining
gates are not silently treated as complete.

Funding network-display prerequisite completed November 12, 2026: new funding
PSKBs carry explicit network metadata, relay as KSPT v6, and require unchanged
context on signed return. M5 P2PK/P2SH funding addresses now use the appropriate
prefix/checksum and Testnet amounts use TKAS. This adds no funding-policy
interpreter. Eight firmware-host funding rounds/address comparisons pass, with
25 malformed/unsupported or changed/downgraded cases rejected. Existing vault,
legacy transport, consensus/runtime and iOS regressions pass; see the hardware
signing document for evidence. Firmware release preparation and physical QA
remain pending and mainnet remains disabled.

## Recovery import safety checkpoint — November 12, 2026

Confirmed existing behavior: records with existing IDs are filtered out rather
than merged. Consequently a newer backup's pending-withdrawal information can
be silently omitted. Same-ID imports need an explicit merge/conflict policy;
the user was asked whether to merge missing information while retaining local
names/archive choices and rejecting conflicting contract/transaction details.
That policy is pending; updated-record merging is not implemented yet.

Implemented independently: recovery imports reject an ID already owned by
another local account, across all three record collections. This replaces a
silent skip with an explicit error before storage changes. Ownership is checked
again after asynchronous descriptor validation and immediately before atomic
commit. Regression coverage imports each of the three incoming record types
against a foreign-account ID and verifies both memory and persisted records
remain unchanged. No M5 source, runtime, contract, network enablement or UI
layout changes are part of this recovery safety checkpoint.

Verification: all 19 recovery-persistence simulator tests pass, including the
new cross-account collision/atomicity test; Git whitespace check passes. The
initial test fixture violated the existing nonempty-approved-address model
precondition; it was corrected and the full recovery class rerun successfully.
Updated-record merging remains pending the user's policy choice above.


## Recovery merge policy implemented — November 12, 2026

The user approved merging missing information while preserving local names and
archive choices and rejecting conflicting contract/transaction details. This
supersedes the pending-policy checkpoint above.

Imports now prepare complete candidate collections from the current store after
asynchronous descriptor validation, then persist them in one rollback-capable
commit. Same-ID protected records merge verified descriptors and missing
funding/approved-spend IDs, pending destinations and completion history. Pending
records match by UUID or transaction/address identity; destination-only hints
can acquire the missing transaction information. Different observed transactions
to the same pending address remain separate records. Same-ID time-lock records
merge missing descriptor, funding outpoint and claim information. Setup drafts
can acquire missing destination information; conflicting rules reject the import.
Contract versions retain legacy defaults and are never silently upgraded.

Local names, creation metadata, archive choices, selections and fee choices are
retained. Existing chain balance/UTXO snapshots are not replaced by historical
backup snapshots. Known terminal history is not downgraded by older backups;
new pending history restores the pending spend path, and claim/completion
history restores terminal state. These are historical records, not proof of
current chain state: node refresh and normal spend verification remain required.

Conflicts reject every addition/update across all collections, with an explicit
error. Foreign-account ID collisions remain rejected before commit. Duplicate
pending UUIDs are rejected. Import results distinguish newly imported records
from updated records, and the existing native alert adds only an update count.
No layout, contract/runtime, firmware or mainnet enablement change was needed.

Verification: all 39 selected simulator tests pass (21 recovery persistence,
5 contract-version compatibility/integration, 13 funding). Real runtime-backed
backup imports add pending/claim history to existing IDs, retain local names,
remain idempotent, retain history on stale reimport, persist after relaunch, and
reject a mixed-collection import atomically when one claim conflicts. Unit checks
cover archive preservation, funding outpoint restoration, pending completions,
hints, version/destination/funding transaction conflicts and stale completion
imports. Account-collision, legacy backup/version and existing persistence tests
also pass. Evidence: tmp/covenants-mainnet-migration/recovery-merge-ios-final.log.
Git whitespace checks pass. No M5 changes, secrets, broadcasts, commits or remote
writes occurred. Independent-device recovery and full live Testnet lifecycles
remain gates; this checkpoint does not claim those are complete.

## Terminal-output lifecycle and DAA checkpoint — November 12, 2026

Pinned Rusty Kaspa v2.1.0 at 01b532e8b553523216471682649693af92f0fd16
remains the source of truth. Verified references:
- consensus/src/processes/transaction_validator/tx_validation_in_header_context.rs:
  check_tx_is_finalized requires lock_time < context DAA for non-final sequences.
- tx_validation_in_utxo_context.rs: check_sequence_lock permits relative spends
  at input.block_daa_score + relative delay (the internal comparison subtracts 1).
- crypto/txscript/src/covenants.rs: CovenantsContext::from_tx validates declared
  output bindings; it does not force P2PK tagged inputs to create tagged outputs.
- consensus/core/src/mass/mod.rs: UTXO plurality includes the stored covenant ID.

Confirmed and fixed: SendDraftInput, explicit-UTXO parsing and the ordinary PSKB
serializer dropped input covenant IDs. They now validate/preserve IDs through
normal-send fee planning, canonical PSKB and signed returns. All three standard
fee-planning paths now use tagged input plurality 2 rather than 1. Normal output
bindings remain absent and ordinary M5 v4 signing remains unchanged. Send Max
serialization also now uses the planner's computed output amount, rather than
the caller's possibly stale requested amount, preserving the reviewed fee.

The time-lock UI previously used current DAA >= lock DAA. It now uses strict >,
and rechecks the node DAA before signing/broadcasting a prepared claim. Existing
UI styling/text layout and delay selectors are unchanged. Relative-delay
thresholds already match the pinned sequence rule and were not changed.

Verification: 66 runtime tests, 22 pinned-consensus tests with the 123 firmware
fixtures explicitly enabled, and 44 selected iOS tests pass. The consensus
versioned-builder test now additionally spends actual terminal parent outpoints
in 10 linked second transactions across both contract generations/all terminal
paths, using the recipient key and the real tagged/untagged entry. All succeed;
10 mutated recipient signatures fail. The installed-WASM post-vault-spends suite
builds/signs 20 normal/Send Max transfers from hardware-fixture terminal outputs
(including independent recipient seeds), preserves input metadata, leaves new
outputs untagged and rejects malformed IDs. All 20 also sign/merge through the
unchanged actual firmware host v4 path. Those JS outpoints are synthetic; the
native suite supplies the linked-parent proof. Existing policy/version, funding
network and 123 vault-signing regressions pass. WASM version: e0a4547b84d56c60.

No live-node acceptance, transaction broadcast, physical M5 test or mainnet
activation occurred. These remain explicitly unverified. See
TESTNET_COVENANT_LIFECYCLE_QA.md for the user-controlled live Testnet checklist.
Full contextual consensus validation, node policy/fee acceptance and confirmed
lifecycles remain gates; script execution alone is not called full consensus
acceptance. No firmware source or signing primitives changed in this batch.


## Simulator local-signing access fix — November 12, 2026

User testing exposed OSStatus -34018 when revealing Testnet words and missing
local-signing actions on every vault path. Reproduced with a public test-only
Keychain entry under the unsigned simulator test build. The unsigned build has
no Keychain app identity; the seed-availability check therefore returns false.
This was a build/environment regression from using CODE_SIGNING_ALLOWED=NO,
not evidence that imported seeds were missing or a reason to test on mainnet.

A locally ad-hoc-signed simulator build with the original app identifier passes
the positive/absent Keychain availability test. Cloud-added Finder metadata
blocked codesign in workspace build products, so signed products now use a
non-cloud temporary directory. No account deletion, simulator reset, seed
reimport or real-seed inspection was performed. The test uses only a published
BIP39 vector under a new UUID, then removes that test item. Production code,
contract rules and M5 source remain unchanged for this correction. Existing
user-seed access/local button restoration requires the user's confirmation.

See TESTNET_COVENANT_LIFECYCLE_QA.md for the signed simulator command. Do not
reinstall unsigned test builds on the user's testing simulator. Evidence:
tmp/covenants-mainnet-migration/local-signing-keychain.log. The earlier unsigned
Keychain regression failed as expected; it was not counted as passing.

## Final spend verifier correction — November 12, 2026

User Testnet testing exposed "Protected Vault redeem script does not match the
input" after authentication on Start Security Delay. The app's final verifier
still assumed the original owner-key/CHECKSIGVERIFY script prefix for every
vault spend. The newer branch-based contract layout does not have that prefix.
Earlier VM/signature-transport tests did not exercise this final app verifier
for every modern path, so that integration gap was not detected.

Corrected the verifier to retain P2SH hash/version equality, recognize modern
path metadata through the existing exact template decoder, obtain the correct
owner/recovery signer from that script, and verify sequence/locktime, committed
output and the signature. The old approved-only branch remains for original
legacy records. No script bytes, funding addresses, fee cap, delay selectors,
UI or M5 source changed. The failing error occurs before network broadcast.

New coverage calls the app's actual exported final verifier for all 123
firmware-host fixtures and rejects 967 source-script, path, destination,
sequence/locktime, signer metadata, amount and signature mutations. Native
versioned local-signing tests now call that verifier on every path before
pinned Rusty Kaspa script execution. One old time-lock fixture used an arbitrary
invalid-curve recipient key; it now uses a real public test key so it satisfies
the exact decoder's existing destination rule. No assertions were removed.

Verification: 66 native runtime tests, all 22 pinned-consensus tests with
hardware fixtures enabled, 45 selected signed-simulator tests, policy/version
regressions and 20 follow-up normal/Send Max firmware-host rounds pass. The
6-test iOS compatibility class was then rerun with direct local delay-start,
approved and independent recovery signing followed by the actual Swift bridge
verification call; all pass. Installed WASM: 588c7bcc6d2282a0. The signed simulator
build containing this fix is installed; user should reopen/reprepare the failed
withdrawal. No real seed was read and no transaction was broadcast by the agent.
Evidence: tmp/covenants-mainnet-migration/spend-verifier-*.log.

## External pending-withdrawal discovery foundation — November 12, 2026

Confirmed: refreshOnChain synchronizes only pending destinations already saved
on this installation. A withdrawal started elsewhere can therefore be missed.
This batch implements/tests the candidate decoder; automatic discovery remains
inactive and the working simulator app was not reinstalled or changed.

Added vault_signing::pending_candidate, with a native-only conformance hook.
Given a trusted saved root script, an unlocking script and candidate output
script, it recognizes the exact V2/V3 root template, extracts the 36-byte
committed P2PK destination and verifies the reconstructed pending P2SH output.
It rejects other spend paths, changed redeems/destinations, extra stack values,
non-push opcodes, truncation and oversized elements. It supports recovery-enabled
and legacy cancellation-only root stacks. No keys or seeds are required.

Discovery must not assume this app's canonical byte encoding. The decoder
accepts PUSHDATA1/2/4 forms, all consensus false representations (including
negative zero), and all six supported Schnorr sighash mode bytes. It borrows
pushed data rather than copying potentially large elements. The 1,000,000-byte
element limit and push-only behavior were verified against pinned Rusty Kaspa
crypto/txscript/src/lib.rs; boolean behavior against data_stack.rs, allowed
sighash modes against consensus/core/src/hashing/sighash_type.rs. Existing
request encoding/signing restrictions are unchanged.

Verification: 66 runtime tests and all 22 pinned-consensus tests pass, with the
123 actual-firmware fixture test explicitly enabled. Candidate checks run on
21 actual-firmware delay-start fixtures plus both native versioned builders.
Alternate push encodings and negative-zero selectors also execute successfully
in the pinned VM before decoder assertions. Malformed/changed candidates fail.
The tests explicitly distinguish decoding from signature authentication:
altered sighash bytes are parsed as unverified candidates, not called valid
transactions. Evidence: tmp/covenants-mainnet-migration/discovery-*.log.

Transport investigation: direct unauthenticated access to the live Testnet API
OpenAPI returned HTTP 403 here, so deployed field availability was not verified.
Primary REST source inspected:
https://github.com/kaspa-ng/kaspa-rest-server/blob/main/endpoints/get_transactions.py
https://github.com/kaspa-ng/kaspa-rest-server/blob/main/endpoints/get_address_transactions.py
Its TxInput/TxModel include signature_script and output data but omit some
transaction fields needed to independently reconstruct the transaction ID
(sequence/locktime in particular). The endpoint also paginates with
X-Next-Page-Before. Rusty Kaspa consensus/core/src/hashing/tx.rs shows that V1
IDs commit to the unsigned transaction body through keyed BLAKE3 digests;
signature script bytes alone are not transaction authentication.

Next batch: obtain a complete verifiable transaction body, bind the candidate
to the vault's source outpoint/ancestry and configured node's exact live tagged
pending outpoint, handle pagination/incomplete history explicitly, then wire
verified results into atomic store updates and refresh. Do not mark discovery
or monitoring complete, or treat a third-party accepted flag/address as proof,
until those checks exist. No automatic monitoring, ntfy work, UI/firmware change,
live broadcast, mainnet enablement, commit or remote modification occurred.

## External discovery transaction/node verification — November 12, 2026

Implemented the authentication backend in vault_discovery.rs. Complete RPC-style
transaction bodies are required; missing consensus fields are errors rather
than assumed defaults. V0 IDs use keyed BLAKE2b TransactionID. V1 IDs use the
pinned keyed-BLAKE3 PayloadDigest, TransactionRest and TransactionV1Id domains.
The implementation excludes signature/compute-budget/mass commitments exactly
as Rusty Kaspa consensus/core/src/hashing/tx.rs specifies. Parity tests cover
both versions, multiple inputs/outputs, tagged and untagged outputs, nonempty
payloads, locktime, and u64::MAX sequence values. Both numeric and decimal-string
RPC integers are accepted without f64 conversion.

A candidate must match its recomputed transaction ID; its source parent must
match the exact referenced parent ID/index and contain the saved vault's P2SH
script. The pending output must continue that source covenant ID through auth
input 0, preserve the fixed fee/value rules and commit to the destination decoded
from the unlocking script. The source and transition proof tests use real linked
transactions, correct genesis bindings and a valid pinned-engine signature for
V2 cancellation-only, V2 emergency-enabled and V3 contracts. Mutated candidates
are tested with freshly recomputed claimed IDs to exercise semantic checks,
not merely the transaction-ID comparison.

Added a separate read-only WASM node gate,
verify_external_vault_pending_on_node. After body authentication it uses the
configured node's existing UTXO RPC and requires one exact live transaction-ID/
output-index-0 match with identical amount, script, covenant ID and nonzero block
DAA. Missing/spent, duplicate, wrong-index, changed-value/script/tag and missing-
DAA fixtures fail. Only the verified return includes pending_block_daa_score.
The body-only export deliberately lacks that field and is not spendability or
acceptance proof. The gate signs nothing and changes no records.

Primary REST block source inspected:
https://github.com/kaspa-ng/kaspa-rest-server/blob/main/endpoints/get_blocks.py
The full-block model contains the missing sequence, lockTime, gas, payload and
covenant fields, unlike the address-history model. This supplies a candidate
body transport for the next batch; deployed API availability remains unverified
(the earlier direct OpenAPI request returned 403). Node UTXO verification remains
authoritative; neither a block/indexer label nor its claimed transaction ID is
trusted without recomputation and exact live-outpoint matching.

Verification: 66 runtime tests and all 24 pinned-reference tests pass, including
123 prior firmware fixtures. New installed-WASM checks accept 3 source/transition
proofs matching the native fixtures and reject 36 incomplete/forged candidates.
Existing app final-verifier checks (123 valid / 967 altered cases) and 20 normal/
Send Max follow-up firmware-host rounds pass. Installed package version:
b32c4f87da2b078f. Evidence: tmp/covenants-mainnet-migration/discovery-body-*.log.
One fixture initially attempted to repopulate an already tagged genesis output;
it was corrected to start unbound before Rusty Kaspa populates the binding.
The JS fixture initially rounded u64::MAX during JSON.parse; RPC decimal strings
now preserve that value, and numeric/string parity is checked natively. Future
bridge calls must pass complete body JSON strings without JavaScript numeric
round-tripping. No production dependency or signing primitive changed.

Reproduce new WASM tests by first generating native fixtures:
KASSIGNER_DISCOVERY_FIXTURES="$PWD/tmp/covenants-mainnet-migration/discovery-body-fixtures.json" KASSIGNER_HARDWARE_CONTEXT_RESULTS="$PWD/tmp/covenants-mainnet-migration/hardware-vault-context-results.json" cargo test --offline --locked --manifest-path Runtime/kassee/consensus-tests/Cargo.toml -- --include-ignored
Then build installed WASM and run:
node Runtime/kassee/tests/external-vault-discovery.mjs

This is the completed verification-backend batch, not activated automatic
discovery. Next: paginated history/full-body fetching, per-outpoint pending
record handling (including multiple pending outputs), atomic refresh integration,
explicit incomplete-history/error handling and read-only live Testnet checks.
Only node-verified returns may enter those records. Recheck account/network/
record identity after asynchronous work before committing. No UI change,
simulator reinstall, live node call from the new gate, broadcast, M5 change,
mainnet activation, commit or remote write occurred. The signed simulator's
existing working withdrawal flow is left in place for the user's live tests.

## External discovery refresh integration — November 12, 2026

Activated Testnet-only discovery in vault refresh. The client pages the public
address history using X-Next-Page-Before, fetches complete block transaction
bodies and their source bodies, caches bodies within the refresh and passes
unchanged integer values as decimal strings through the JS boundary. Every
outgoing hint is authenticated using the existing Rusty-Kaspa-derived body
verifier and the configured node's exact live UTXO gate. Indexer addresses and
acceptance flags alone never create pending records. Incomplete pages, repeated
cursors, unresolved inputs, missing bodies or failed verification are explicit
refresh failures; errors do not erase previous vault data. Node-confirmed absent
outputs and authenticated non-pending transitions return nil, distinct from
transport/proof errors. Mainnet retains its previous refresh path.

Pending records now optionally persist output index, covenant ID and amount.
Old records default the index to zero (the known contracts create one output),
while destination-only pre-broadcast hints remain unbound. DAA and live balance
updates use exact txid:index, never the first deposit at a shared address.
Two withdrawals to the same pending address retain separate records and DAA
scores. Backup import validates the new fields and rejects duplicate outpoints;
merge/completion/review-state copies preserve them. Legacy nil fields remain
compatible. Completing one output preserves other active pending/root outputs,
and root withdrawals preserve pending balances. Late stale refreshes cannot
resurrect a locally completed output.

The spend screen adds only a native navigation-link Withdrawal picker when
multiple pending records exist, using the existing app styling. It requires an
explicit record selection and restricts the source list to that record's exact
outpoint. Remaining root outputs retain their owner/recovery paths. Async path,
record, network and node changes invalidate stale work. Prepared transactions
still require authentication, fresh-source checks and existing signature/policy
verification. No signing primitive or M5 change was needed.

New discoveries must not restart the security delay from the discovery date.
The countdown now uses the actual pending DAA plus delay and a fresh virtual DAA
sample; wall time remains an estimate only. Delayed completion checks the exact
source's node DAA both at preparation and before signing/broadcast. The boundary
is current DAA >= input DAA + delay, matching the pinned check_sequence_lock;
overflow/unknown input DAA fails closed. Immediate recovery does not acquire
this maturity requirement.

Funding roots, pending records, aggregate balance and successful refresh info
are committed together, only if the vault and node/network snapshot still match.
Known funding outputs disappearing without a verified explanation cause an
incomplete-history error rather than a successful zero-balance refresh. A known
pending output missing from the node is likewise not silently marked completed:
its spend needs separate confirmation. Those errors preserve the last records.
Externally completed/approved histories and reused spent vault records still
need the remaining lifecycle scope; discovery is not a standalone monitor or
proof that an indexer cannot omit unknown history.

Verification: 66 runtime and all 24 pinned-reference tests pass, with hardware
fixtures enabled. Read-only public Testnet checks returned HTTP 200 for fixture
history, confirmed complete-block field availability, and recomputed 18 public
non-coinbase transaction IDs matching the live block response. No funds moved.
The signed simulator suite includes pagination/cache, incomplete history,
u64::MAX preservation, two same-address pending records with different exact
DAAs, completion retaining other funds, stale snapshot rejection, unverified
missing outputs, vanished funding explanations, legacy optional metadata,
partial root withdrawal and maturity boundary/overflow checks. Existing local
Keychain, vault signing, funding and recovery regressions remain included.
Evidence: tmp/covenants-mainnet-migration/discovery-integration-*.log.

Next manual Testnet test: on a second updated installation with the vault saved
but no local pending record, refresh after starting a withdrawal elsewhere.
Expect the correct pending output, destination and DAA to appear. If several
exist, select each through Withdrawal and verify the matching outpoint/delay.
Recovering one must leave the others available. The signing account still needs
its Testnet seed locally until the deferred M5 device tests. No account deletion
or seed reimport is required by this feature.

No agent-initiated funding/broadcast, dependency install, M5 modification,
mainnet activation, commit or remote write occurred. The signed simulator build
is used throughout; unsigned installs remain prohibited by the earlier
Keychain-access checkpoint. Live end-to-end external discovery/recovery still
requires the user's Testnet exercise; read-only API/ID tests are not a substitute.


Final integration checkpoint: all 52 selected signed-simulator tests pass
(6 external discovery, 6 compatibility/Keychain, 13 funding, 21 recovery
persistence, 6 standard fee/maturity). Installed runtime e5dc69af1b475d83.
The 66 runtime tests, 24 pinned-reference tests (including read-only parity for
18 live public transaction bodies), 123/967 final-verifier checks, three/36
WASM discovery proof checks and 20 follow-up firmware-host signing rounds pass.
Final iOS evidence: discovery-integration-ios-final-confirmed.log. Git whitespace
checks pass. Both repositories remain on covenants-mainnet-migration and main
is untouched. The final signed build is installed on simulator #1; other
installations must be updated before the two-installation manual test.

Resource bounds remain explicit failure boundaries (page/body/element limits),
not proof of exhaustive history. An unavailable or incomplete indexer cannot be
silently treated as zero funds or verified absence of an external withdrawal.
Monitoring reliability, external terminal-spend confirmation and lifecycle gates
must still be completed before mainnet; this feature does not enable mainnet.


### 2026-11-12 — Known pending outputs completed on another installation

User's live two-simulator test confirmed external delay-start discovery and
successful recovery on B. A retained its pending timer after B recovered; this
was the previously deferred terminal-status synchronization gap.

Testnet refresh now investigates missing, saved pending outpoints. Address
history and complete block bodies remain hints. Runtime recomputes spender and
parent IDs, binds the exact saved outpoint to the pending policy reconstructed
from the saved root/destination, and checks the tagged continuation, value/fee
and recovery or committed delayed destination. Configured-node
GetVirtualChainFromBlock (128) must list that exact transaction as accepted;
block inclusion or a missing UTXO alone cannot complete a record. The node must
also report the pending source absent. Accepted-ID response collections,
envelopes, chain-to-acceptance mappings and pagination are checked strictly.

Source: pinned Rusty Kaspa 01b532e rpc/core/src/model/message.rs
(GetVirtualChainFromBlock request v2 / response v1), model/tx.rs
(Borsh RpcAcceptedTransactionIds), rpc/service/src/service.rs and
converter/consensus.rs (bounded virtual-chain batches and accepted IDs).
No contract, signing, firmware, dependency or UI layout changes in this batch.

Completion is saved atomically with balances/freshness and the existing async
snapshot guard. One completed pending output preserves sibling pending outputs
and any remaining root funds. A vault becomes Spent only when no tracked funds
remain; acceptance failure or conflicting live evidence retains the prior
record with a failed refresh. Record completion time is observation time.
When committed and recovery destinations coincide, the outcome is labelled
recovery by destination, without claiming which signature branch was used.

Validation: 67 runtime tests; 24 pinned-consensus tests with hardware fixtures
enabled; 55 signed-simulator tests. Twelve terminal fixtures (both outcomes with normal and zero fees across
the three protected-vault policy variants) execute in the pinned VM and pass
body verification, with forged IDs/outpoints/policies/fees rejected. New Swift
tests cover accepted-result gating, partial completion, root balance retention,
conflicting live evidence and atomic rejection. Existing WASM discovery
3/36 and final app signature verifier 123/967 checks pass. Runtime hash:
d52d04c1846cd2dd6ca6a6714c39403688a786b7c1a14649edf740770b6ebd33.
Evidence: tmp/covenants-mainnet-migration/terminal-*.log.

Signed build installed on simulator #1. Retest the already-recovered vault on
A: manual refresh should verify B's recovery and show Spent without a timer.
Public resolver attempts did not establish a WebSocket connection in this
environment, so live acceptance-RPC interoperability still needs this user
test. No agent broadcast or funding occurred. Mainnet stays disabled.

Scope limits remain explicit: this batch confirms terminal spending of known
pending records. Root-only external terminal withdrawals, a complete lifecycle
missed between backups (no saved pending record), spent-address reuse,
reorg/lifecycle handling and indexer completeness remain separate gates.
Missing/pruned history or the bounded acceptance scan fails explicitly rather
than manufacturing completion. This is refresh-driven, not background monitoring.


### 2026-11-12 — External direct withdrawals from known active root outputs

User confirmed A refreshed successfully after B recovered its pending output.
That live test closes the previous batch's acceptance-RPC/status-sync retest.

This batch extends the same acceptance gate to approved withdrawal and immediate
recovery from saved, known active protected-vault funding outputs. Missing roots
already explained by a live pending continuation keep using delay discovery.
For remaining missing roots, the indexer supplies full-body/block hints; the
runtime binds the source to the exact saved root P2SH, recomputes parent/spender
IDs, checks the one-input/one-output covenant continuation, fee/value and exact
approved or recovery destination. Configured-node accepted-ID verification and
source-absence checks are shared with pending completion. All known missing
funding outputs must be explained before refresh succeeds.

The terminal body checker is shared between root and pending policies; pending
completion retains its separate destination reconstruction and action rules.
Normal and zero fees are recognized where the pinned VM permits them. Root
candidate scanning now also accepts zero-fee transitions instead of rejecting
these before they reach the terminal verifier. No contract bytes, signature
logic, seed access/storage, derivation, firmware, dependency or mainnet change.

Bookkeeping updates balances/status atomically with the existing snapshot guard.
Remaining root funds or pending withdrawals remain spendable/tracked. Only a
fully consumed tracked vault becomes Spent. The existing final root-withdrawal
transaction reference is reused, including recovery; its card title is now
Withdrawal Transaction so it does not mislabel recovery as approved withdrawal.
There is no new layout, styling or helper copy. Existing storage keeps a single
final root transaction reference rather than a new per-root transaction ledger;
partial root bookkeeping retains the established local-spend behavior.

Sources remain pinned Rusty Kaspa 01b532e transaction hashing, virtual-chain
acceptance RPC/service/converter and txscript VM. Native tests execute ten root
terminal fixtures (approved on all three policy variants; immediate recovery on
the two variants that provide it; each with normal and zero fees), and reject
90 forged identity/outpoint/policy/fee cases. The twelve pending terminal fixtures
and existing contract/signature regressions still run after the shared-checker
refactor. Swift regressions cover full completion, partial recovery retaining
root and pending funds, exact-source client/node-result gating, duplicate,
conflicting, unexplained and still-live sources with no partial persistence.

Runtime hash: ae5e8b51e8f14614babce8efc1a9f61b0e813870c2378f6b24d3b59dc7b60f81.
Evidence: tmp/covenants-mainnet-migration/root-terminal-*.log.
Final verification: all 59 selected signed-simulator tests, 67 runtime tests and
24 pinned-consensus tests with hardware fixtures pass. Existing WASM discovery
3/36, final broadcast verifier 123/967 and versioned policy/legacy suites pass.
The first iOS compile caught an argument-order mistake; it was corrected before
the final successful run (root-terminal-ios-final.log). The final signed build
is installed on simulator #1 with the existing Keychain identity preserved.
Git whitespace checks pass; branch remains covenants-mainnet-migration.

Manual Testnet follow-up: two installations know the same active funded vault;
withdraw to an approved destination on A, refresh B, and expect Spent with the
withdrawal transaction reference when no funds remain. Repeat immediate recovery
from an active vault on a separate test vault. No security delay is needed for
these two paths. Only simulator #1 receives the agent's signed test installation;
update other installations before using them to test this new refresh path.

Still separate gates: a full pending lifecycle missed before the importing
backup, spent-address reuse, reorg/lifecycle reconciliation, external time-lock
claim synchronization, history completeness/availability, live relay/fee review,
deferred physical M5 testing, and mainnet integration/controlled trials. Missing
or pruned history remains an explicit refresh failure rather than guessed spent
status. Raspberry Pi/ntfy notifications remain deferred. No live transactions,
commits, pushes, branch changes or firmware changes were performed by the agent.


### 2026-11-12 — Shared automatic-fee construction/review correction

User reported changing required fees before reaching review, across ordinary
transactions, requiring Custom as a workaround. Continue already fetched a fresh
node estimate. Verified calculation defects existed after that fetch:

- Swift's standard review gate rounded fractional rate fees upward while the
  Rust builder used the pinned Generator::calc_fee_rate truncating conversion.
  A freshly built valid normal quote could therefore fail its own review gate.
- Standard non-Max planning priced the initial change before fee deduction,
  without repricing storage mass using the resulting smaller change. Reproduced
  natively: input 100,000,000, recipient 80,000,000, rate 10; built 525,000 fee
  while its actual outputs required 538,470. The failing regression is preserved
  in fee-storage-before.log; final implementation passes it.
- Swift's summary-based storage calculation assumed every input had plurality
  one. Summaries now expose the input covenant ID and Swift applies the same
  input/output plurality formula as Rust, including covenant-funded P2PK inputs.

Fixed the normal planner's output-dependent fee loop, retaining the smallest
sufficient monotonic iterate and preserving recipient amount. Dust/no-change
handling and insufficient-funds checks remain explicit. Exact Custom fees are
not increased. Swift now verifies floor(rate * transaction mass) against the
independent minimum relay floor, matching pinned Rusty Kaspa
01b532e wallet/core/src/tx/generator/generator.rs::calc_fee_rate and the existing
runtime fee_for_mass. Local preview can still conservatively round upward;
final verification uses actual output amounts, metadata and the builder's rule.
No arbitrary fee multiplier, signature/contract change, new UI or M5 change.

Actual bundled-runtime/WKWebView regression builds 32 transactions: Standard,
Send Max, Privacy and Decoy, rates 1 / 10 / 100.0001 / 150.123, ordinary and
covenant-tagged inputs. Every resulting summary passes the same Swift fee gate
used before review/signing. The new test's initial zero and equal Decoy change
fixtures violated pre-existing allocation rules; corrected to valid positive,
unique matching-output allocations without changing those rules/assertions.

Verification: all 8 StandardSendFeeTests pass in fee-ios-modes.log (including
32 actual-runtime builds and the fractional rounding regression). All other
53 selected iOS covenant/funding/persistence/Keychain tests passed in fee-ios-final.log;
the failing test there was the subsequently corrected Decoy fixture. 68 runtime
and 24 pinned-consensus tests pass. Twenty normal/Send Max post-vault spends and
20 actual firmware-host ordinary signatures/merges pass; versioned vault policy
suite passes. Evidence: tmp/covenants-mainnet-migration/fee-*.log.
Runtime SHA256: a1899939efa85b12cdf80bc053337449bf179705a454d7ee16c08fc603f2d6e8.

Signed updated app installed on simulator #1, preserving Keychain identity.
Retest Normal fee with ordinary amount entry and with Send Max, without switching
to Custom; Continue should reach review with the built automatic fee. Public
fixture tests do not replace this live user-flow check. No live funding or
broadcast by the agent, dependency install, firmware modification, mainnet
activation, commit or remote write. Branch remains covenants-mainnet-migration.


### 2026-11-12 — Entire delayed-withdrawal lifecycle missed by an installation

User confirmed cross-device direct approved withdrawal: simulator 2 refreshed
and showed the vault spent. Work now covers the first remaining lifecycle item:
an installation that had the saved vault but missed both delay-start and its
terminal recovery/completion before refreshing.

Previously discovery returned null when a verified candidate's pending output
was no longer live, discarding the start information. Refresh now obtains a
separate historical body/ancestry candidate in that case, with no live/accepted
status or invented DAA. It investigates that candidate's exact pending outpoint
through the existing terminal verifier and configured-node accepted-ID gate.
Only a valid linked pair (saved root -> pending output -> accepted recovery or
delayed completion) is allowed into atomic store bookkeeping. Accepted terminal
spending establishes the ancestor output existed; a second indexer label or
absence of the source does not substitute for acceptance.

The completed record retains start and completion transaction IDs, destination,
covenant ID and pending amount. Existing local UUID/creation time and known
pending block DAA are retained. Entirely missed records have no invented block
DAA; completion time is observation time. Duplicate/conflicting pairs, a source
still returned as live, overlapping direct/pending explanations or incomplete
history reject the refresh. Other live root/pending outputs remain intact;
a fully consumed tracked vault becomes Spent. A repeat merge preserves the
closed record's identity and completion time. The durable backup format is
unchanged; it already supports these closed PendingWithdrawal records.

No contract bytes, fee calculation, key/signature logic, firmware, notification
service or UI layout changed. Mainnet remains disabled. Source-of-truth checks
reuse pinned Rusty Kaspa 01b532e hashing, exact generated script reconstruction,
VM-validated transition fixtures and configured-node virtual-chain acceptance.
No new dependencies or source pin changes.

Evidence: tmp/covenants-mainnet-migration/missed-lifecycle-*.log. Runtime SHA256:
1927e8e4f9db93baf473bc831b18489230d76b56c1f1aa5ec27bc3eca8b77866.
Native runtime 68 and pinned-consensus 24 tests pass; the WASM historical wrapper
matches the existing three public body proofs without claiming a live DAA, and
36 forged/incomplete discovery cases remain rejected. Existing final broadcast
signature checks pass (123 accepted / 967 changed cases rejected).
All 65 selected signed iOS tests pass, including the new historical callback,
missed recovery/delayed completion, metadata retention, idempotence, backup
encoding and conflicting/live-evidence rejection regressions. Final log:
missed-lifecycle-ios-final.log. The signed app is installed on simulator #1.

The original project-path xcodebuild stalled before compilation in
DVTFilePath::performCoordinatedReadRecursively -> NSFileCoordinator. A one-second
symbolic stack sample confirms this wait (missed-lifecycle-xcode-sample.txt).
Cancelled only that agent-started build job. An exact byte-identical project
metadata copy under tmp/covenants-mainnet-migration/lifecycle-project.nosync,
with original source directories referenced directly and explicit original
SRCROOT/PROJECT_DIR, bypassed the coordination stall. Same signed app identifier,
scheme, target configuration, source files and non-cloud products path; no
original project metadata, simulator data, system service or app setting changed.
This is a local verification workaround, not a repository build-system change.
Git whitespace checks pass; branch remains covenants-mainnet-migration.

Manual Testnet test: save/export the active funded vault to observer B before
starting its withdrawal. Keep B closed/unrefreshed while A starts a delay and
then recovers that output (or completes it after maturity). Refresh B only after
the entire sequence. B should create the closed withdrawal history and show
Spent when nothing remains. B must run this updated build; simulator #1 receives
the agent's signed installation. Do not use a newer backup containing the
pending/closed withdrawal for this exercise.

Remaining lifecycle items in the planned batch: external time-lock claims,
spent-address reuse and reorg reconciliation. Monitoring/history completeness,
independent-backup live exercises, active-root direct-recovery confirmation,
final M5 integration review and physical Testnet/mainnet gates remain open.
No agent-initiated live transaction, seed access, simulator reset, commit, push,
branch switch or firmware modification occurred.


### 2026-11-12 — Coordinated list-entry and individual vault refresh

Opening Create Programmable UTXO now starts a status sweep from the destination
list's task(id: profile.id), without delaying navigation/rendering. Native
pull-to-refresh on that list uses the same sweep. It refreshes saved protected
vault addresses and funded/unclaimed time-lock records, including archived
records in those collections; setup-only time-lock drafts have no funding to
query and already-known spent time locks keep their existing status. This is
an entry/foreground UI action, not periodic/background monitoring or a reorg fix.

Added a main-actor keyed refresh coordinator. List-entry/re-entry/pull requests
for the same account/context join one running sweep. Protected detail and
post-broadcast status checks join the same per-vault operation; time-lock detail
and list checks likewise share a per-time-lock operation. Once finished, the
entry is removed, so later explicit checks obtain fresh state. Cancellation of
one awaiting view does not cancel shared status work. A new node/network context
supersedes the old job; generation tokens prevent an old job's cleanup from
removing its replacement. Cancelled/old-context protected checks cannot publish
a failure over the replacement's state. Context and saved-record snapshot guards
remain before persistence. A failed item preserves its record and the sweep
continues with other items; failure state is retained using existing refresh state.

Time-lock status lookup moved from the detail view to the store so both entry
points use one implementation. It matches the saved funding transaction/index,
amount and covenant ID, recovers a legacy missing index only from a unique live
match, and reuses the existing Testnet10TimeLockedSpendClient for historical
claim detection. Snapshot/context guards prevent asynchronous overwrites of
newer local records. The detail page retains its separate fresh DAA and fee
preview/signing preparation. No relaxation of signing/broadcast source checks.
The existing indexer-based time-lock claim verifier has not been upgraded to the
configured-node acceptance proof in this change; that audit gate remains open.

No contract, Rust/WASM, fee policy, firmware, backup format or styling changes.
No new alerts/helper text. Mainnet stays disabled. Signed test build uses the
previously verified isolated metadata copy and original production sources.
All 69 selected iOS tests pass (list-refresh-ios-final.log), including four
coordinator tests: list/detail joining and subsequent fresh checks; cancelled
caller retaining shared work; node replacement with late old-job cleanup; and
failure/retry plus distinct vault-type keys. Existing lifecycle, funding,
Keychain, backup, signing and fee cases remain included. Whitespace checks pass.
Updated signed app installed on simulator #1; existing app data retained.

Manual check: spend on A; on updated B enter Create Programmable UTXO and wait
for its cards to update without opening each vault. Try opening a vault while
the sweep is in progress and returning to the list/pulling to refresh. Both
paths should retain correct status; time-lock DAA/fee previews still load on
the detail screen. Existing reorg, spent-address reuse, time-lock acceptance,
independent backup/device and eventual physical M5/mainnet gates remain open.
No live transactions, simulator reset, dependencies, commit/push or main changes.


### 2026-11-12 — Configured-node acceptance for external time-lock claims

Time-lock list/detail refresh now uses full funding and claim bodies plus the
same configured-node accepted-ID/source-absence gate as protected-vault terminal
spends. The previous REST-only Testnet10TimeLockedSpendClient has no production
call sites. The old REST helper/pure verifier remain in source for compatibility
reference/tests; their indexer acceptance label is not used by vault status.

Runtime recomputes both transaction IDs, verifies the saved funding transaction,
amount/covenant ID and known output index, matches the exact saved root P2SH,
decodes the exact time-lock template, checks its committed destination, fee/value
and authorizing covenant continuation. A missing legacy output index is recovered
only if the authenticated funding body has exactly one matching output. Ambiguous
matches fail explicitly. Normal and zero-fee transitions accepted by the pinned
VM are supported. Header/DAA maturity and signature authorization are established
by configured-node acceptance, not by trusting an indexer-supplied witness/status.

The public history API supplies paginated discovery/block hints only. The existing
full-body fetch and UInt64-preserving bridge are reused. Swift verifies the
returned claim ID/source match the requested candidate. No candidate without
node acceptance becomes Spent, and a still-live source rejects terminal status.
Source index is saved with the claim for legacy recovery records. Both list and
detail use the shared/coalesced status path from the previous batch; snapshot,
node/network and cancellation guards remain before atomic persistence.

Sources remain pinned Rusty Kaspa 01b532e hashing/tx.rs, txscript generated-policy
execution and RPC virtual-chain accepted transaction IDs, as verified in earlier
checkpoints. This changes discovery verification, not contract bytes, signing,
fees, firmware, backup format, UI layout or mainnet availability.

Validation: 70 selected signed iOS tests pass (time-acceptance-ios.log), including
known/missing-index discovery, rejecting a wrong returned source, preserving a
null/unaccepted result, and retaining existing shared-refresh and fee coverage.
68 native runtime tests pass; 25 pinned-consensus tests with hardware fixtures
pass. Time-lock claim fixtures execute in the pinned VM for versions 1/2, zero
and normal fees, and known/missing indices. Duplicate matching funding outputs
reject a missing index while an explicit correct index remains verifiable.
Wrong claim/source/amount/covenant/destination/fee/binding mutations are rejected.
Existing protected terminal proofs still run after the common body verifier
was parameterized by action. WASM discovery 3/36, app signature verifier 123/967,
and 20 post-vault standard spends plus 20 firmware-host signatures/merges pass.
Evidence: tmp/covenants-mainnet-migration/time-acceptance-*.log.
Runtime SHA256: 08f51826ecdbffb7a558e61e94954c033bcd4ced0afd5d1049562dfe949c3378.
Signed updated app installed on simulator #1 with the existing identity/data;
verification uses the unchanged isolated metadata workaround. Whitespace clean.

Manual Testnet check: A spends a time-lock output that B has saved as active;
enter Create Programmable UTXO on updated B and expect Spent after configured-node
acceptance. Opening the individual vault should agree with the list. No newer
recovery-file import is needed. This is a stronger proof path than the user's
previous REST-backed time-lock confirmation, so it still needs a live retest.

Already-cached/imported Spent records are not retroactively revalidated in this
batch. Receipt/reorg reconciliation, spent-address reuse, indexing availability,
independent backup/device exercises and eventual physical M5/mainnet gates remain
open. Mainnet remains disabled; no funding/broadcast, dependency installation,
system reset, firmware change, commit, push or branch switch by the agent.


## 2026-11-14 — Funding fee review loop

The time-lock funding confirmation fetched another fee estimate and required the
heuristic estimate to equal the reviewed fee exactly. This rejected lower as well
as higher quotes, so returning to Continue could repeatedly hit the same error.
The earlier ordinary-send fee correction did not remove this separate gate.

Time-lock Continue now prices the actual funding PSKB before presenting Review.
It snapshots the resulting deposit, fee and change rather than recomputing those
review values from the preview. Fund Vault rebuilds that exact reviewed proposal
and retains input/address/descriptor, value conservation and minimum relay checks;
it does not require a second volatile recommendation to equal the review quote.
No amount or fee is changed after review. A new Continue refreshes the quote.

Both protected-vault and time-lock funding use the same engine preparation loop
and existing Rust vault_transaction_policy for final witness, covenant-tag,
output-dependent storage, mass and relay calculations. A sufficient initial fee
is retained; otherwise normal funding rebuilds monotonically until sufficient.
Send Max reduces the deposit; fixed deposits reduce change. Exact custom fees
are never raised and insufficient custom relay fees fail before signing.
Intermediate sizing PSKBs may be below relay policy, but the shared preparer
validates the successful final proposal. Normal funding builders retain relay
validation by default; signatures/finalization/broadcast checks remain intact.

This reuses the production-reference-tested Rust policy, with no consensus,
contract, WASM, firmware, network activation or layout change. Ordinary sends
retain their version-specific runtime builder and final fee check; this is not
an assertion that every transaction version uses an identical mass formula.

Validation: 28 signed iOS tests pass in funding-fee-review-ios-signed.log:
7 compatibility, 13 funding-plan and 8 ordinary-fee tests. The new bundled-runtime
integration test covers both corrected vault types, fixed amounts/Send Max,
tagged/untagged funding inputs, three normal rates, retaining sufficient fees
when rates fall, and preserving/rejecting exact custom fees as appropriate.
The ordinary fee regression still builds all four send modes at four rates with
both tagged and untagged inputs. Signed app installed on simulator #1 with the
existing application/Keychain identity. Whitespace check passes.
Manual check: on updated simulator #1, repeat the fixed-amount time-lock deposit
from the screenshot, then a Send Max deposit. Continue should show the final
fee and Fund Vault should reach confirmation without the fee-changed loop.
Also check protected-vault funding. No agent broadcast or real-seed access.


## 2026-11-14 — Correct time-lock external completion binding

Confirmed the user's cross-device status failure by replaying the public funding
and accepted claim bodies through the bundled WASM. The claim builder emits an
untagged destination output, but the newly shared terminal-discovery verifier
incorrectly required a continued covenant tag. Its exact rejection was converted
to the generic incomplete-history message. List and detail refresh both called
that verifier, so retries could not resolve the issue. This was an implementation
regression; the earlier native discovery fixture incorrectly modeled only tagged
claims and rejected the actual builder's untagged shape.

Time-lock discovery now accepts an untagged terminal output, or a correctly bound
continuation. Incorrect non-null bindings still fail. Protected root/pending exit
binding checks are unchanged. Exact saved source, funding body/ID, destination,
value/fee, configured-node acceptance and source-absence checks remain required.
No contract, claim builder, fee, firmware or UI behavior was changed.

The native discovery fixtures now exercise untagged claims in both contract
versions, zero/normal fees, known/missing funding indices, and tagged continuations.
Wrong destination, identity, source, amount and bindings remain rejected. A new
regression builds and signs each version with the actual runtime claim builder,
checks its null output binding, executes its finalized witness in pinned Rusty
Kaspa and passes that same transaction to discovery verification.

Validation: 26 pinned-consensus tests, 68 runtime tests and 71 signed simulator
checks pass. Bundled-WASM protected discovery 3/36, signature verifier 123/967,
and post-vault ordinary/firmware-host follow-up spends 20/20 pass. Evidence:
time-terminal-fix-{consensus,native,ios,build}.log in the migration temporary folder.
Runtime SHA256: 3fb75feabdd5b6660fb47ecde9168031ccf6e6eab296d6f5634293088a3e1754.
Signed app installed on simulators #1 and #2 with existing identity/data preserved.
The rebuilt bundled WASM also verified the user's exact public transaction
through a live resolver-selected Testnet 10 node: returned timeLockedClaim with
the expected funding outpoint and claim ID. An initial sandboxed connection
failed at WebSocket transport; the authorized read-only public-node check passed.
No local wallet or seed was used for this live verification.

Manual check: reopen updated Simulator B, enter Create Programmable UTXO and let
refresh finish. The existing spent time-lock should become Spent without another
backup import or funding transaction; its detail page should agree. Then test a
new A-to-B lifecycle if desired. This fixes the deterministic verifier rejection;
live configured-node/network availability remains required. No broadcast, real
seed access, firmware change, commit, push or main-branch modification occurred.


## 2026-11-14 — Protected-vault address reuse and root reappearance

Protected-vault refresh previously skipped external withdrawal discovery for
saved Spent records, and status reconciliation retained Spent before considering
new live root outputs. A reused address could therefore hide a new deposit or a
new delayed withdrawal created on another installation.

Spent protected records now run the same configured-node-verified discovery as
other records. Current root outputs take precedence over a cached Spent status:
tagged roots reopen Active; untagged roots show Needs Attention using the existing
unsupported-deposit UI. Live pending discoveries reopen Security Delay in
Progress. A previously consumed root reappearing is handled by the same positive
node evidence. Existing historical receipts and closed pending records remain
saved. Once reopened, a vanished new root still requires verified completion
proof; absence cannot mark it spent. The shared refresh coordinator and its
snapshot/context/cancellation guards are unchanged.

Validation: 74 signed iOS tests pass in protected-reuse-ios.log. Three new store
regressions cover tagged refills and receipt preservation, untagged refills and
original-root reappearance, and a new pending lifecycle alongside a preserved
closed lifecycle. Existing discovery, backup, funding, fee and refresh-coordinator
checks pass. Signed app installed on simulators #1 and #2; no data erased.
No Rust/WASM/contract, fee, firmware, layout or mainnet activation change.

Manual Testnet check: on a previously Spent protected-vault address, create a new
proper covenant-tagged deposit through the supported funding builder; reopen
Create Programmable UTXO on the other installation. It should reopen as funded
with the live balance. If that new output has already moved into a delayed
withdrawal, it should show the security delay instead. An ordinary Send transfer
to the old address is not a substitute for tagged funding and should show Needs
Attention. The app does not gain a new refill UI in this batch.

Still open: time-lock reuse record shape (user asked separate-entry versus
multi-deposit-entry preference), completed pending-output resurrection, rollback
of a delay-start transaction, cached/imported spent receipt revalidation, backup
reconciliation after invalidated completions, and monitoring/indexer availability.
These are not claimed complete by positive-root reappearance handling. Mainnet
remains disabled and physical M5 testing remains deferred. No agent broadcast,
real-seed access, firmware modification, commit, push or branch switch occurred.


## 2026-11-14 — Separate time-lock entries for additional deposits

User chose one time-lock entry per funding output. Successful configured-node
address refreshes now register additional live covenant-tagged outputs as separate
funded entries. The original spent entry and claim receipt remain unchanged.
List sweeps include spent time-lock records, and opening/refreshing a spent
detail also checks its address. Each entry still spends only its saved exact
funding output using the existing claim builder and signing checks.

Discovered entry IDs are stable hashes of the saved script and exact funding
outpoint, independent of local profile UUIDs. Repeated scans and scanning from
another entry at the same address do not create duplicates. The new record keeps
the same destination, owner path, nonce, script version and absolute DAA threshold;
it has its own amount, covenant ID and funding index. It is unarchived so new
funds are visible even when the older template was archived. Created time is the
local observation time, not an asserted block timestamp. There is no reset of
the absolute timelock: a deposit to an already matured address is unlocked.

Backup merge also recognizes an exact funding outpoint under a different record
UUID, validates the same descriptor/metadata with the existing merge rules and
preserves the local record ID, name and archive choice. Conflicts still reject
atomically. Source discovery preserves snapshot/network/cancellation checks;
new live deposits can be saved even when historical proof for an older missing
output subsequently fails. Existing records are never marked spent from absence.

Limits: discovery in this batch registers currently live tagged deposits, not
an exhaustive historical deposit ledger. Untagged deposits remain outside the
supported time-lock funding/claim model; the app does not gain a refill funding
UI in this batch. A known claimed original output reappearing still requires the
separate receipt/reorg reconciliation work; it is not duplicated as a new deposit.
No covenant, consensus, WASM, fee, firmware or UI layout change. Mainnet disabled.
Validation: final 77 signed iOS tests pass in time-reuse-ios-verified.log,
including stable independent-discovery IDs, multiple outputs, idempotent scans,
preserved spent/archive history, rejection of duplicate/conflicting/malformed
sources and stale snapshots, plus actual descriptor-verified backup import under
different profile/record IDs while preserving local naming. The first 77-test run
passed; an intermediate build used the preceding discovery code while compiling
a newly added malformed-response test and failed that assertion. The completed
source was rebuilt and all 77 checks passed. Final signed app installed on both
simulators with existing data/Keychain identity. Whitespace clean. No agent
funding/broadcast or seed access.

No new live refill test is requested through ordinary Send: that emits an
unsupported untagged deposit. The current app has no same-address refill funding
UI. This batch verifies registration/backup behavior with controlled tagged-output
fixtures, not a live repeat-deposit acceptance claim. Existing two-device spend
status tests remain applicable. Receipt/reorg reconciliation remains next.
