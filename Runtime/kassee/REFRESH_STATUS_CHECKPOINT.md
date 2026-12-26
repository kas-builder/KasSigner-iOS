# Refresh availability and status — 2026-11-23

Branch: covenants-mainnet-migration. Active checkout is now
/Users/baileyreagantripp/Developer/KasSigner-iOS; the original Documents copy
is unchanged by this batch.

## Implemented

- Failed list verification shows Unavailable in the existing status position,
  without overwriting the saved lifecycle, balance or transaction receipts.
  Successful verification restores the lifecycle label and clears the error.
- Protected detail status also reflects failed verification, retaining its existing
  last-verified details and Retry action. No new card layout or helper text system.
- Interrupted/node-superseded refreshes end their own persisted refreshing state,
  guarded by attempt start time. They cannot end a replacement request or overwrite
  its successful result. Existing list/detail task coalescing is retained.
- Time-lock detail clears its local DAA/output/fee preview before checking again;
  unknown DAA no longer defaults to Locked. Stale store verification is reflected
  in status and disables the claim action. Preview results from changed contexts
  are discarded. Refresh errors do not echo raw node URLs.
- Time-lock detail retains its Refresh action after spending and supports pull
  to refresh, allowing retry and revalidation of saved receipts.

No contract, Rust/WASM, fee policy, seed derivation, signing rule, firmware or
mainnet activation changes. No commit, push, branch switch or simulator reset.

## Verification

56 signed simulator tests passed (zero failures), covering refresh coordination,
protected recovery persistence, receipt/reorg and external discovery behavior.
New tests cover obsolete-attempt interruption and unavailable/successful-retry
status while retaining the verified observation. Log:
tmp/covenants-mainnet-migration/refresh-status-ios.log. git diff --check passed.
The generated simulated application identifier remains
XGKP3E53F2.org.kassigner.KasSigner.dev. The same tested signed build was installed
on simulators #1 and #2 without erasing data.

## Manual checks

For this batch, use existing Testnet 10 time-lock/protected records; no new
funding or spending is required. With the Mac temporarily offline, open Create
Programmable UTXO and refresh. After requests finish, entries should show
Unavailable, retain saved balances/receipts, and detail must not offer an
unverified time-lock claim. Reconnect and refresh; correct lifecycle status should
return and refresh errors clear. Verify Refresh remains available on a spent
time-lock detail. Real service outage/recovery UI checks remain user validation;
no live history outage or network reorg was induced by the agent.

Previous scope user validation: time-lock spend on A followed by list entry on B
updated B to Spent in about one second. Protected delayed withdrawal/recovery on B
also updated A automatically to Spent while A remained on the list. Both passed.
User chose to skip the old-backup manual test; it is not claimed manually passed.
