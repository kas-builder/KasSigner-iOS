# Testnet 10 covenant lifecycle QA

Status: implementation and offline checks pass. Live node acceptance,
confirmation, fee behavior and contextual maturity have not been tested by the
agent. This checklist is for user-controlled Testnet 10 transactions. No M5
flashing/testing or mainnet funding is part of this scope.

## Simulator build requirement

Use a signed simulator build for local signing. `CODE_SIGNING_ALLOWED=NO`
removes the application's Keychain identity: previously stored Testnet seeds
then fail access with OSStatus -34018 (missing entitlement), and the availability
check hides the local signing button. This is not proof that the seed is absent.
Do not delete/reimport accounts or reset the simulator to work around it.

Keep generated signed products outside the cloud-backed workspace, whose Finder
metadata can cause codesign to reject generated bundles. Verified command:

```sh
xcodebuild test -project KasSigner.xcodeproj -scheme KasSigner \
  -destination 'platform=iOS Simulator,id=5BCA06E8-18D7-44D7-8C9F-213CF699F480' \
  -derivedDataPath tmp/covenants-mainnet-migration/KeychainDerivedData \
  -parallel-testing-enabled NO \
  -only-testing:KasSignerTests/CovenantVersionCompatibilityTests/testLocalSigningAvailabilityRecognizesStoredTestnetSeed \
  CONFIGURATION_BUILD_DIR=/private/tmp/kassigner-keychain-products-01a1cc15 \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-
```

This uses local ad-hoc simulator signing; no Apple account credentials,
provisioning updates or M5 signing keys are required. The regression creates
only a fresh UUID/public BIP39 fixture and verifies availability and removal;
it never reads the user's stored seed. After installing the signed app, reopen
the withdrawal review screen. Public-only accounts still correctly require M5.

Use the local Testnet signing option for now. Keep owner and recovery/destination
accounts separate as planned. Create a separate funded vault for each terminal
path below; spending a vault output consumes it. A short test-only delay may be
chosen using the existing selector. This changes no production delay preference.
Use enough TKAS to cover both vault fees and a subsequent normal transfer.

For each transaction, record the node/version, txid, input outpoint, destination,
amount, fee, relevant current/input DAA, node acceptance and confirmation. Public
transaction information is enough; seed phrases are never needed in the report.

| Vault/path | Exercise | Expected result |
| --- | --- | --- |
| Time-lock V2 | Fund, refresh before maturity, claim after maturity | Claim remains locked at the exact lock DAA; available only above it. Fixed destination and capped fee remain enforced. |
| Protected V3 approved | Fund and withdraw to an approved destination | Immediate withdrawal; correct recipient receives funds. |
| Protected V3 delayed | Fund, start withdrawal to an unapproved destination, refresh before/after delay, complete | Completion unavailable before input block DAA + delay; completion uses committed destination. |
| Protected V3 original recovery | Fund, activate independent recovery account, recover before any withdrawal | Immediate recovery to the fixed recovery address. |
| Protected V3 pending recovery | Start delayed withdrawal, recover while delay is active | Recovery works before owner maturity and goes to the fixed recovery address. Owner's pending output is then unavailable. |

After **every** terminal path:

1. Refresh the recipient account and identify the exact received output.
2. Select that output in an ordinary send. Review amount, fee and change; send
   part of its balance to another Testnet address and confirm acceptance.
3. Refresh and spend the remaining ordinary change using Send Max. Confirm the
   displayed fee equals input total minus output total and there is no leftover
   output unexpectedly trapped at the original recipient address.
4. Confirm the consumed original/pending vault output is no longer offered for
   spending and that a repeat attempt requires fresh preparation or is rejected.

Protected-vault terminal outputs can retain a covenant ID while using a normal
P2PK script. The recipient's key controls their next spend; it does not require
the vault owner/recovery key or another vault delay. Normal follow-up outputs
are untagged. The app now preserves the input ID for correct storage mass.
Time-lock claims produce an ordinary untagged P2PK output.

Node rejection is a failed checkpoint, not success merely because the app
returned a txid or created signatures. Keep the exact rejection for diagnosis;
do not silently raise the contract's 0.1 KAS cap or bypass output checks.
If a normal fee target exceeds the cap, the previously approved explicit
minimum-relay fallback remains available; its confirmation speed is not assured.

Offline reproduction (no node/broadcast/device):

- `cargo test --offline --locked --manifest-path Runtime/kassee/Cargo.toml`
- `node Runtime/kassee/tests/post-vault-spends.mjs` after building installed WASM
  and the existing firmware host driver; requires hardware-vault-context fixtures.
- `KASSIGNER_HARDWARE_CONTEXT_RESULTS="$PWD/tmp/covenants-mainnet-migration/hardware-vault-context-results.json" cargo test --offline --locked --manifest-path Runtime/kassee/consensus-tests/Cargo.toml -- --include-ignored`

Evidence: 20 normal/Send Max SDK follow-up spends plus 20 firmware-host v4
signature/return rounds; 10 linked parent/child terminal-output script executions
and 10 invalid-recipient-signature rejections inside the pinned consensus suite.
These do not substitute for the live-node checklist above.

## Discovery from another installation

Update both app installations to this migration build. Keep the vault record on
installation B before starting a delayed withdrawal on A; B must not already
know that pending withdrawal. Refresh B after node/indexer acceptance. It should
discover the exact pending transaction, committed destination and DAA threshold.
Recovery signing still requires the independent Testnet account on B.

For multiple pending outputs, the existing Spend Path section now has a native
Withdrawal picker. Select each separately and compare its outpoint and DAA.
Recover one output and confirm the others remain available. If remaining root
outputs exist, their normal paths remain available as well. A restored older
withdrawal uses its actual DAA, not a new delay beginning at discovery time.

Incomplete history or vanished outputs without completion proof must show a
refresh error and preserve saved records. Do not interpret this as proof of
zero funds or bypass script/signature checks. Mainnet and ntfy monitoring remain
outside this test.

### Recovery/completion on B updates A

The known-pending terminal-sync build now covers this part. After B recovers
(or completes the delayed withdrawal), manually refresh A. A must record the
exact accepted spending transaction and show Spent with no pending timer if no
other funds remain. Reuse the already-recovered vault for the first retest;
there is no need to fund another vault. Update A to the latest signed build.
If sibling pending outputs or root funds remain, only the completed output is
closed and the remaining balance/actions stay available. A missing output or
indexer inclusion without configured-node acceptance must preserve records and
report refresh failure. Root-only external terminal spending, entirely missed
lifecycles, address reuse and reorg handling remain later gates.


### Direct withdrawal/recovery from the active protected vault

Both installations must already have the same active funded vault saved. On A,
withdraw to an approved destination. Refresh B with this batch's updated build.
B should show Spent and a Withdrawal Transaction link when no other funds remain.
Repeat on a separate active test vault using immediate Recover Funds, without
starting a security delay; B should also recognize that terminal withdrawal.
For multiple root/pending outputs, consuming one must preserve the remaining
balance, pending timers and spend paths. Missing history or an unaccepted
transaction must leave saved records intact and fail refresh explicitly.
The prior live pending-recovery test (B recovers, A refreshes) was confirmed
successful by the user before this batch.


### Observer misses both delay-start and recovery/completion

Import the active funded vault into B before any pending withdrawal exists.
Leave B closed or unrefreshed. On A, start a security delay, then recover its
pending output (or complete it after maturity). Only then refresh B, using the
new build. Expect closed history containing both start/completion transaction
IDs, the correct outcome and Spent if no funds remain. Keep the older backup;
do not import a newer backup that already contains this history. If root or
sibling pending outputs remain, expect their balances and spend paths to remain.
Missing/invalid acceptance proof must preserve the previous record and show a
refresh failure. This does not yet test reorgs or spent-address reuse.


### List-entry refresh shares work with individual vault screens

After spending on A, enter Create Programmable UTXO on updated B. Both protected
and funded active time-lock cards should update without opening them individually.
The list renders immediately while status checks run. Open a vault during the
sweep, return to the list, and pull to refresh: the status should remain correct
and the controls responsive. Individual time-lock DAA/fee preparation remains.
Repeat with a failing/unavailable node: previous records must remain intact,
with the failed check retained in refresh state. This does not test reorgs,
spent-address reuse or background notifications. Simulator #1 has this build.


### Stronger time-lock external-claim verification

On B keep the time-lock saved as active. Spend it on A, then enter Create
Programmable UTXO on updated B (simulator #1 has this build). Expect Spent only
after the configured node confirms the exact claim. The individual status page
must agree. For a legacy backup without fundingOutputIndex, a unique funding
output remains supported; ambiguous funding must fail rather than guessing.
Unavailable/incomplete history or node rejection must preserve the previous
record. Existing cached Spent records are not a substitute for this new live
active-to-Spent exercise; reorg/address-reuse tests remain separate gates.


## 2026-11-23 — Final offline lifecycle and fee validation

Active checkout: /Users/baileyreagantripp/Developer/KasSigner-iOS, branch
covenants-mainnet-migration. No application, runtime, contract, firmware or
fee-policy code changed in this validation batch. No transactions broadcast,
user seeds accessed, accounts reset, dependencies installed, commits or pushes.

Fresh validation, all successful:

- 85 signed iOS tests: compatibility, real bundled-runtime funding/ordinary fees,
  explicit low-fee fallback/cap rejection, persistence, discovery, receipts and
  refresh coordination. final-lifecycle-ios.log.
- 68 offline runtime tests; one pre-existing documentation example ignored.
  final-lifecycle-runtime.log.
- 26 pinned Rusty Kaspa consensus tests, including existing firmware fixtures;
  none ignored. final-lifecycle-consensus.log.
- Bundled versioned-contract policy/witness sizing/relay/mass checks:
  final-lifecycle-versioned.log.
- Broadcast verifier: 123 existing actual-firmware signatures accepted,
  967 mutations rejected. final-lifecycle-verifier.log.
- 20 ordinary/Send Max follow-up spends from terminal vault outputs, plus
  20 firmware-host signing/merge checks. final-lifecycle-followup.log.
- git diff --check passed. Logs reside in tmp/covenants-mainnet-migration.

Source of truth remains rusty-kaspa revision
01b532e8b553523216471682649693af92f0fd16 from consensus-tests/Cargo.toml.
Direct source checks: consensus/src/processes/transaction_validator/
tx_validation_in_header_context.rs (absolute lock strictly below current DAA),
tx_validation_in_utxo_context.rs (relative input DAA + sequence - 1 must be below
current DAA), mining/src/mempool/config.rs (default relay fee), and
wallet/core/src/tx/generator/generator.rs (mass-based rate calculation).
These checks and VM tests do not claim current remote-node acceptance, full
contextual node integration, or physical M5 testing.

User-confirmed manual results through this checkpoint: time-lock claim and
cross-device list update; approved protected spending and cross-device update;
delay-start discovery and recovery on another simulator with automatic Spent
update; offline Unavailable state and restoration of correct states on reconnect.
The older-backup manual test was explicitly skipped by user choice.

Remaining targeted live checks (do not repeat already confirmed paths merely
for documentation):

1. Protected owner completion: start a delay to an unapproved destination on a
   separate funded test vault; ensure completion is unavailable before maturity,
   then complete after maturity, confirm receipt at the committed destination,
   and verify the second simulator shows Spent when no other funds remain.
2. Protected immediate recovery: use another active funded test vault, recover
   before starting any delay, and confirm destination receipt and observer state.
3. Recipient follow-up: select an actual received output from each terminal path
   (time-lock, approved, delayed completion, immediate recovery, pending recovery),
   send part with automatic Normal fee, then spend the change with Send Max.
   Confirm node acceptance/recipient receipt and absence of fee-rebuild loops.
   Use existing received outputs where available. No user seed sharing required.

Do not call a txid alone proof of acceptance. Observe the received output and
confirmation. A short Testnet-only delay can be selected for the completion test;
no change to the user's planned real-world security delay is implied.

Fixed-cap limitation remains: each existing covenant spend allows at most
0.1 KAS fee. The explicit user-confirmed relay-minimum fallback does not guarantee
timely confirmation, and a relay requirement above the cap must fail closed.
No cap increase, fee sponsorship design or mainnet readiness is claimed here.
Physical M5/QR review and separately authorized small-mainnet testing remain gates.
The latest application build is unchanged from the refresh/status build already
installed on simulators #1 and #2; no new app installation is required for QA.
