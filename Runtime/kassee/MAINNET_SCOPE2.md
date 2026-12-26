# Mainnet scope 2 — discovery, reconciliation, recovery files and shared UI

Branch: `covenants-mainnet-migration`. No M5 source or firmware changes in this
scope. No live mainnet transaction, funded output or acceptance test is claimed.

## Implemented

- Explicit network-aware pending discovery exports encode mainnet/Testnet-10
  addresses from the same authenticated transaction bodies. Legacy exports keep
  their Testnet behavior. Unsupported networks fail before inspection.
- The bridge selects the explicit discovery network and validates address/network
  agreement before terminal-proof node queries. Node acceptance and exact live
  tagged-UTXO matching remain mandatory; historical hints never close records.
- Indexer history, full-body and block requests share one immutable client network
  and use its endpoint. Wrong-network history addresses fail before fetching.
  Pagination, body size bounds, UInt64 preservation, source/covenant binding and
  incomplete-history failures are retained.
- Mainnet now runs the full root/pending completion and reorg reconciliation.
  The previous non-Testnet UTXO-only shortcut was removed. Both vault types use
  account-scoped sweeps and per-vault proof jobs in the existing coordinator;
  stale network/node results cannot update records.
- Funded time-lock addresses remain watched after spending so reorgs and new
  deposits can be detected. Automatic, list and detail refreshes coalesce. The
  existing foreground polling fallback also covers mainnet accounts with vaults.
- New recovery files explicitly name their network. Account fingerprint binding,
  descriptor reconstruction, conflict rejection, atomic merge and preservation of
  local names/archive choices remain. Older files without the optional network
  field still require the correct network-bound account fingerprint and rules.
- Mainnet uses the same vault list, Settings recovery-file controls and status /
  pending-delay components. Fonts, colors, card sizing, spacing and button styles
  are unchanged. Network names, prefixes and currency symbols are parameterized.
  Creation, funding and spending remain disabled on mainnet pending final gates.
  Mainnet records can be imported, viewed and refreshed without enabling deposits.

## Verification

68 runtime tests; 27 pinned Rusty Kaspa v2.1.0 production-reference tests.
Installed-runtime discovery proofs cover both network encodings, unsupported
networks and forged/incomplete bodies, preserving transaction/source identities.
68 signed iOS tests passed. Tests cover both-network history routing, wrong-network rejection,
protected/time-lock recovery-file restoration, missing pending-information merge,
network/contract conflict rejection, local-name preservation, time-lock/pending
reorg reopening, old-backup resistance and refresh-coordinator races.
Final build/test logs record exact counts. No M5 changes or reflash required.

## Limits and manual QA

Public mainnet and Testnet API documentation (`/openapi.json`) requests returned
HTTP 403 in this execution environment. Request/response routing is verified with
controlled tests; this is not a claim of live mainnet API/node compatibility.
The final readiness gate must verify the intended mainnet node and indexer.

Testnet regression on the updated simulators, same owner public account:
1. Fund a new protected vault on A; export and import its recovery file on B.
2. Start an unapproved delayed withdrawal on A; refresh/open the list on B.
3. Recover on B with the recovery seed on M5; A should update to Spent automatically
   while active, or upon opening the list / refreshing. Check receipt and balance.
4. Repeat with a time-lock: withdraw on A and confirm B updates to Spent.
5. Mainnet UI check only: list and recovery-file menus match Testnet styling;
   new-vault and spend actions are disabled. Do not fund mainnet yet.

Future phases retain production firmware trust/release verification and live
mainnet-node compatibility checks before controlled small-value mainnet tests.
Pi/ntfy monitoring remains deferred; foreground refresh is not push monitoring.


## 2026-11-30 — Durable public transaction bodies

New covenant funding/withdrawal flows persist the finalized public transaction
body before broadcast. The exact existing broadcast-finalization assembly is
shared, not reimplemented; production-reference tests compare exported IDs and
witnesses against 123 actual-firmware signed cases. No seed, kpub, derivation
metadata, signing policy, covenant, fee ceiling or M5 firmware change is included.

History bodies are scoped to the account, persisted with rollback on failed
writes, and included as an optional recovery-file field. Imports authenticate IDs
in Rust before an atomic merge; old files retain existing history. Reassociation
preserves history. Canonicalization strips unrelated/transport metadata and
preserves u64 values. Same-ID local signing retries retain the first complete
verified body because transaction IDs exclude witnesses. Recovery-file conflicts
remain explicit and cannot overwrite local records. Recovery files are bounded
at 20 MB for both export/import; oversized exports fail without dropping history.

All historical refresh clients check durable verified bodies before requesting
old metadata/blocks. Live-node acceptance, exact-source, descriptor, output,
covenant and fee checks remain mandatory. Saved/imported history alone never
marks a record Spent or invents acceptance/finality.

Verification: 72 signed iOS tests, 72 runtime tests, 27 pinned production consensus
checks (including 123 actual-firmware cases), 28 both-network firmware-host rounds
with history-ID/forgery checks, and 39 existing discovery mutations passed. Exact
pre/post extraction comparison confirms unchanged finalization assembly. Logs:
/private/tmp/kassigner-durable-history-{ios-final,runtime,consensus,hardware}.log.

Remaining: no archival node is available to the user. No unverified public
archival endpoint was silently configured. Rusty Kaspa's consensus
get_virtual_chain_from_block rejects cursors before its retention root, so saved
bodies alone do not solve verification of old terminal acceptance or missed
external history. That fallback/finality design remains a mainnet readiness
item. This checkpoint does not claim indefinite history completeness.

Manual TN10 regression: fund a NEW vault on A, export its recovery file to B,
restart B and check it, then spend/recover and confirm both devices reconcile.
Repeat for the other covenant type. Export/import after spending as well. No M5
reflash is required. Physical phones require the updated app via Xcode.


## 2026-11-30 — Independent live-output spending

History failures no longer serve as a time-lock spending prerequisite. The
status/claim flow verifies the exact live funding outpoint, amount, covenant ID,
recognized redeem/P2SH and address/network, then uses fresh node DAA and the
existing fee/signature/policy checks. Live evidence reopens the exact record;
missing outputs still require terminal history proofs before marking Spent.
Historical claim IDs no longer suppress a verified live claim. Positive local
snapshots are cleared after a successful own broadcast.

Protected-vault root and pending preparation share explicit recognized-policy
and live-script checks. Pending addresses are reconstructed from the saved rules
and committed destination; exact pending identity/value/binding filters remain.
Every path rechecks its reviewed source value/script/covenant before broadcast.
Mature exits still use the fresh source DAA and overflow-safe consensus threshold;
recovery does not bypass the required key. Node/network changes invalidate the
operation. Status/history failure can retain its warning while an independently
verified live output keeps the spend entry available. Missing outputs, untrusted
recovery files and cached balances cannot independently authorize spending.

No covenant, fee policy, M5 source/firmware, dependency or mainnet-enablement
change. Existing native controls/style are reused; no helper-text expansion.

Verification: 73 signed iOS tests, 72 runtime tests, 27 pinned production consensus
checks including 123 firmware signature cases, 28 both-network firmware-host
rounds, policy/address/network rejections, and 39 discovery mutations passed.
Final signed build log: /private/tmp/kassigner-live-spend-ios-release.log;
runtime/consensus/hardware/discovery logs share the kassigner-live-spend prefix.
Git whitespace checks passed.

This does not add an archival provider or prove old terminal acceptance after
retention. Unknown pending outputs absent from a recovery file still need verified
discovery of their address/destination/transaction; no missing policy is guessed.
User monitoring and the previously deferred notification scope remain separate.

Combined manual TN10 QA: new funded time-lock and protected records on A, export
to the same owner account on B, close/reopen B, spend on B and confirm A updates.
Use separate protected deposits for approved, root recovery, mature delayed exit,
and recovery during an active delay. Re-export/import after initiating a delay
and after completion. Correct owner/recovery seed must be active on M5. No M5
reflash is required; physical iPhones need the current app through Xcode.


## 2026-11-30 — Mainnet covenant UI activation

This checkpoint supersedes the earlier UI-disabled statements above. Matching
mainnet/TN10 accounts can now create, resume, fund and spend both covenant types
through the same existing native screens. Address validation, summaries,
currency/security-check text, funding fee estimation and hardware handoff use
the selected network. The existing TN10 local-signing option remains; every seed
load and its UI action are explicitly denied on mainnet. Mainnet requires M5.

Mainnet protected funding uses the same verified v7 signed-return path as TN10,
followed by exact contents/signatures/digest checks, durable body persistence,
authentication and broadcast. Vault spending retains v5, exact live-source checks,
DAA maturity, fixed/approved destinations, recovery-key roles and 10-KAS ceiling.
Account/network guards and captured node context reject mid-review changes;
prepared protected withdrawals retain their original network. Funding/withdrawal
wording in the existing M5 handoff is now accurate. No new theme or helper-text
flow, M5 source/firmware/build-mode change, dependency update, commit, push or
agent mainnet broadcast occurred. Both branches remain covenants-mainnet-migration.

Verification: 85 signed iOS tests passed, including mainnet hardware-only policy,
public-account imports, both-network construction/recovery, live-output/reorg and
refresh coordination. 72 runtime tests and 27 pinned production consensus tests
passed, including the 123 actual-firmware fixtures. Both-network firmware-host
funding/all-six-spend paths: 28 accepted, 38 excess-fee/mixed-network rejections;
39 discovery mutations rejected. Whitespace checks passed. Compile checks caught
and corrected profile-scoped label references and guard binding order before the
final passing build. Logs use /private/tmp/kassigner-mainnet-ui-*.log.

Fresh mainnet resolver/node read-only check: Rusty Kaspa 2.1.0, network mainnet,
synced and UTXO-indexed; bundled runtime DAA and fee requests succeeded. No live
covenant transaction acceptance is claimed by these checks; manual small-value
mainnet testing remains necessary. First test is time-lock funding/claim with
M5, then protected branches after that result. Physical phones need the latest
app via Xcode; no M5 reflash is required.

Existing limits remain: no archival provider is configured; unknown pending
withdrawals missing from saved records still require verified historical
discovery, and old terminal acceptance can remain unavailable after retention.
Refresh-speed refinement and Pi/ntfy monitoring remain deferred. Development
firmware is retained per explicit user direction; production signing is not
silently introduced as a new gate or represented as already enabled.


## 2026-11-30 — Mainnet time-lock Continue prefix correction

The first physical mainnet setup attempt failed before signing/broadcast with
EngineError.invalidResponse. Confirmed cause: two view checks still required
kaspatest: despite deriving a valid kaspa: descriptor (prepareReview and the
review's descriptor re-derivation check). Both now use the selected network's
address prefix through the same tested policy helper. Time-lock address URI
normalization also accepts kaspa:// consistently with the protected-vault form.
The descriptor mismatch error now names the rules/network mismatch rather than
claiming an unreadable engine response.

The prior backend construction tests did not cover these view-local guards.
The added regression derives and re-derives actual mainnet/TN10 descriptors and
exercises the helper used by both guards, including cross-network rejection.
No Rust/WASM, M5, contract, fee, broadcast, seed or build-configuration change.
Final signed regression log: /private/tmp/kassigner-mainnet-prefix-ios.log.
Retry the same funded-wallet setup/draft after installing this app build; no
new seed, wallet funding or M5 reflash is required for this correction.


## 2026-11-30 — Targeted follow-up network review

Reviewed the reachable time-lock/protected creation, funding, signing-return,
withdrawal and pending paths for literal prefixes, fixed network enums, currency,
selected-account binding and stale async review results. The two time-lock prefix
checks above remain selected-network based. Another fixed TN10 summary context
was found in prospective mature/cancel fee sizing: its address field was not used
to authorize spending, but it now receives/validates the explicit selected
network. Mainnet and TN10 prospective exit construction plus mixed-network
rejection are directly tested.

Async time-lock setup/funding, protected descriptor/funding reviews and all four
covenant broadcast handlers now recheck the captured node/network and selected
owner account before publishing a review, reserving a change address, or
broadcasting. This prevents a completed async operation from continuing under a
changed account/node/network. The existing signing-return context checks remain.

88 signed iOS tests passed, including real descriptor derivation/re-derivation,
prospective exits on both networks, stale context rejection, public imports,
recovery history and live-output checks. 28 both-network actual-firmware-host
rounds passed, with 38 excess-fee/mixed-network rejections. Logs:
/private/tmp/kassigner-mainnet-audit-{ios,hardware}.log. Whitespace checks passed.
No Rust/WASM, M5, covenant rules, fee ceiling, UI layout, dependency, main branch,
commit/push or agent broadcast changes. Retry the same mainnet time-lock draft
with the latest phone build; manual mainnet execution remains unverified until
that succeeds. Historical-discovery limits above remain unchanged.
