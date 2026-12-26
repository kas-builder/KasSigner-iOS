# Vault history body fix — 2026-11-30

Branch: covenants-mainnet-migration. App/runtime changes only; no contract, fee,
key derivation, M5 source/firmware, mainnet activation or broadcast changes.

## Confirmed failure

The affected public TN10 funding transaction is
6396a62fb138f37cd5b3f2aad2b86a321e41166b7ff558e4ab92522dd89a586e;
its claim is 4a6fba2fcc1f5eb7c5a7599aaa5cdb6212e56d48d7f302f894c981f1f9209be3.
The history service's block response returns null lockTime, sequence, gas and
payload fields. This is not simply a zero encoding: the node supplies claim
lockTime 637453829. The old strict body verifier correctly rejects the incomplete
REST body, causing refresh failure and Unavailable. Substituting zero does not
reproduce the claim ID and was rejected during investigation.

## Change

Both vault refresh paths now obtain complete historical bodies from the configured
node, using indexer transaction/block IDs solely as lookup hints. A bounded reader
follows pinned Rusty Kaspa v2.1.0 01b532e rpc/core/src/model/{message,block,tx}.rs
and workflow-serializer length-prefixed envelopes. It preserves u64 values as
strings, checks envelope versions/lengths, recomputes the requested transaction
ID, and rejects missing transactions, unsupported data, truncation and duplicates.
The existing descriptor, source, covenant, destination, fee and independent node
acceptance checks remain. Block inclusion alone cannot mark a vault Spent.
No null/missing-value defaults were added to the existing verifier.

## Validation

- Live read-only verification of both public bodies and the exact claim's current
  node acceptance, source absence and saved-policy proof succeeded.
- 71 runtime tests, including captured public-node bytes and the actual claim;
  altered payout, incomplete REST fields and malformed envelopes rejected.
- 27 pinned Rusty Kaspa consensus-reference tests passed.
- 69 signed iOS discovery/reconciliation/backup/coordinator tests passed.
- Bundled-runtime discovery: 3 valid fixtures and 39 rejected mutations.
- git diff --check passed. No wallet/seed data was read or reset.

Logs: /private/tmp/kassigner-node-body-{runtime-final,consensus,ios-tests}.log.

The configured node must retain the hinted historical block bodies, and the
indexer must supply usable history/block hints. Pruned/unavailable history still
fails closed as Unavailable; this change does not claim archival-node capability
or a new finality proof. Verify this infrastructure requirement before mainnet.

Retry the same affected TN10 vault after installing this app build. It should
show Spent. Then verify one protected-vault terminal withdrawal on both devices.
No new vault, seed import or M5 reflash is needed for this app-side correction.
