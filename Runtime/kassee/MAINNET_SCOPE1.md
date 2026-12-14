# Mainnet scope 1 — construction, funding and hardware transport

Both working checkouts remain on `covenants-mainnet-migration`. Mainnet creation,
review/broadcast entry points, discovery and recovery-file import remain gated
pending scope 2. This checkpoint does not authorize mainnet deposits.

## Approved policy

New time-lock V3 and protected-vault V4 templates use a maximum of 1,000,000,000
sompi (10 KAS) per spending transaction. No amount is reserved or prepaid. Fee
estimation still selects normal fees; the ceiling is not a target. Delayed
withdrawal has two separately charged transactions. Positive output, conservation,
fixed destinations, exact pending reconstruction and DAA checks remain intact.
Older template helpers retain their previous limits; no funded-vault migration
is required by the user. New version tags make the committed policy explicit.

## Implemented

- Runtime derivation, versioned root/pending spending and funding support only
  explicit mainnet/Testnet-10 networks, reject mixed address networks, validate
  funded scripts and reconstruct full descriptors before funding.
- Funding metadata uses network 0/1 correctly and carries verified wallet paths
  for mainnet as well as Testnet. Funding fees are not subject to spend caps.
- Standard-input funding uses KSPT v7; vault spends retain v5. Canonical digest,
  reviewed transaction equality, returned network/path/signature checks and
  account/node/network session binding remain enforced. Ordinary mainnet v4
  sends are preserved.
- Swift and bridge backend APIs support both networks; mainnet UI creation
  gates remain. New Testnet drafts select the new versions. Existing native
  screens/wording remain, with no new fee picker or helper text.
- App fee iteration and prospective pending-exit checks select the cap belonging
  to the recorded version. Testnet reconciliation reads its cap from the saved
  script so new high-fee exits do not conflict with the previous fixed limit.
- M5 changes in this batch are confined to `wallet/vault_signing.rs`: recognize
  the exact new fee template, require identical root/pending caps, enforce the
  decoded cap and show its version through the existing review. Seed storage,
  seed selection, derivation, cryptography and signing wire formats are unchanged.

## Verification

68 runtime tests, 6 M5 host regressions and a CoreS3 release-target compile check.
27 pinned Rusty Kaspa production tests: all six branches succeed at precisely
10 KAS and reject one sompi over the cap inside the production script engine.
28 mainnet/Testnet actual-firmware-host signing rounds cover both funding types
and all six spending paths at normal/exact-ceiling fees. 38 excess-fee/mixed-network
checks include independent M5 rejection of over-cap requests. Versioned runtime,
relay policy and legacy template regression script also passes.

53 signed iOS tests passed. Integration covers public-only mainnet construction/funding/v7
transport, new-version persistence, recovery imports, funding plans and fee
selection. Exact final test counts and firmware hashes are kept with build logs.

Firmware is prepared in `/private/tmp/kassigner-cores3-ten-kas-20261130`.
Physical signing of the new templates requires separately approved flashing;
prior test firmware has not been silently changed. Source/firmware manifests
record the exact bytes prepared. No mainnet transaction or live-node acceptance
is claimed by this checkpoint.

## Next scope

Make discovery, acceptance/reorg reconciliation, history clients and backup
restoration network-aware, then complete mainnet UI integration without enabling
funding before all exit paths and restoration have passed. Production firmware
trust/release configuration and intended-mainnet-node checks remain separate
gates before the controlled small-value mainnet test plan.
