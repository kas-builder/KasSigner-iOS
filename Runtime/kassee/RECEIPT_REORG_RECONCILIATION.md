# Receipt and reorg reconciliation — 2026-11-23

Branch: covenants-mainnet-migration. This checkpoint is separate because appending
to the existing migration document encountered a cloud-file I/O timeout after a
disk-full event. Existing documentation was not overwritten. The user declined
build-cache deletion and freed disk space themselves; the obsolete build folders
were left untouched. Git diff --check also encountered cloud-backed packfile I/O
timeouts and remains outstanding; no repository repair was attempted.

## Implemented

- Optional per-source spend receipt journals retain transaction IDs, source
  outpoints, actions and invalidation observations. Old backups still decode.
- Time-lock refresh reopens an exact live funding output, clears current Spent
  state and preserves the prior claim as reverted history. Absent sources require
  fresh accepted-claim proof even when a claim was already saved. Alternative
  accepted claims and same-ID reacceptance update the current receipt.
- Protected refresh checks closed as well as active pending addresses. Exact
  live pending outputs reopen completed records and take the current node DAA.
- Delay-start receipts link pending outputs to their root. A live root and absent
  pending output roll back the start. Authenticated legacy/missed transition bodies
  plus current node accepted-ID checks distinguish obsolete starts. Missing root
  funds must still be explained by a live source or another accepted transition.
- Completed pending/root receipts are rechecked against current acceptance and
  exact source absence. Alternative completions preserve earlier IDs in history.
- Partial root withdrawals retain every per-output receipt, not just one legacy
  summary transaction ID. Historical-root inspection authenticates legacy receipt
  bodies without falsely claiming current acceptance.
- Positive live evidence is saved before history lookups. Unresolved sources stay
  tracked; the partial phase cannot mark refresh successful. Unavailable/pruned
  history or failed node proof preserves observations and reports failure, never
  proves zero funds. A pruned-node finality proof/indexer completeness guarantee
  is not claimed.
- Backup merge preserves local receipt invalidations and live funds. Stale claims
  and completions cannot close reopened outputs; differing known historical root
  IDs survive in the journal. Policy/source conflicts still reject atomically.
- Reverted pending starts are excluded from current spend/recovery paths. Existing
  transaction-card components/spacing display short reverted labels and partial
  root histories. No helper-text expansion or new style system.

No contract, fee, signing-rule, seed derivation, M5 firmware or mainnet activation
change. No agent broadcast, real-seed access, account deletion, simulator reset,
dependency installation, commit, push or main-branch modification.

## Verification

- 83 signed iOS tests passed: receipt-reorg-ios-final.log.
- 68 runtime tests passed: receipt-reorg-native.log.
- 26 pinned Rusty Kaspa production 01b532e tests passed:
  receipt-reorg-consensus-final.log. Historical-root inspection is compared with
  the existing body verifier across approved/recovery VM fixtures.
- Bundled-WASM discovery: 3 valid / 36 rejected mutations.
- Actual-firmware signature verifier: 123 accepted / 967 rejected mutations.
- 20 ordinary post-vault spends plus 20 firmware-host signing/merge rounds passed.
- New fixtures cover reopened legacy time-locks and stale backups; pending output
  resurrection with fresh DAA; reverted/reaccepted delay starts; partial root
  receipts/refills; unresolved-source preservation on incomplete history; and
  exact legacy receipt source reconstruction without claiming acceptance.
- Initial compile checks caught and corrected actor-isolation and constructor
  placement errors before passing runs. The original 77 and expanded 82 checks
  also passed during implementation.

Logs are under tmp/covenants-mainnet-migration. Runtime SHA256:
59a2a61c330a71c83ff3b344c07bd3bc65b26992fee084d3df8f7ae5f80af0f0.
Both Simulator #1 and Simulator #2 received the same tested signed build.
Simulator #2 was started from Shutdown; neither device was reset or erased.

## User Testnet checks

1. Keep an older active-vault recovery file. Spend a time-lock on A; enter Create
   Programmable UTXO on B and confirm Spent plus the transaction receipt.
2. Start a protected delayed withdrawal on A; discover/recover it on B; refresh A
   and confirm accepted completion and Spent when no other funds remain.
3. Import the older file into the installation that already observed completion,
   refresh and confirm it stays Spent with the receipt intact. Repeat list/detail
   refresh and export/import the resulting records.

Reorg/rollback cases use controlled node/proof fixtures; no live public-network
reorg was forced or claimed. Do not use ordinary Send as a tagged refill builder.
Mainnet remains disabled and physical M5 testing stays deferred. Later scope:
refresh availability/status presentation, remaining live lifecycle QA, fee-cap
decision, final hardware review, physical M5 Testnet and authorized mainnet trials.
