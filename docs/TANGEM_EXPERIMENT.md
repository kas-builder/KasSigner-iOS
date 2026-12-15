# Tangem integration

Branch: `tangem-integration-experiment`, based on `main`. The settings-changes work is also included in this working tree; no branches have been merged or committed.
Debug bundle ID: `com.baileytripp.kassigner.tangemexperiment`.

## Current app flow

1. Select Mainnet or Testnet 10, open Add Account, choose Tangem, enter a name, and select Scan Tangem Card.
2. Tangem's native SDK screens read and verify the public account and test signatures before saving it. No xpub paste is required.
3. Use normal Receive, Transactions, UTXOs, and Send screens. Review a payment, then select Sign & Broadcast with Tangem.
4. Confirm the recipient and change outputs, then spend a change UTXO when checking both branches on hardware.

The user has confirmed the normal Tangem flow on Testnet 10 and Mainnet, including sending, spending change, automatic updates and success navigation on a physical iPhone. The old Settings experiment screen and its unused native/JavaScript bindings have been removed. The original Rust proof remains as a regression-test harness, with no app navigation entry.

## Boundaries

- Tangem is available on Mainnet and Testnet 10. Mainnet Add Account offers M5Stack Core S3 and Tangem; Testnet 10 retains M5Stack Core S3, Hot Wallet and Tangem.
- Account path: `m/44'/111111'/0'`; receive children `/0/index`, change children `/1/index`; ECDSA addresses use the full compressed public key. Mainnet accounts use canonical kpub and kaspa: addresses; Testnet accounts retain their existing ktub identity and kaspatest: addresses.
- The card retains private keys. SDK screens handle NFC and authorization; biometric secure storage is used when supported. SDK logging is disabled.
- A fresh, verified Tangem card-signing session authorizes that exact reviewed transaction without a second app biometric prompt. Saved-submission retries still require app authentication. App unlocking and M5/Hot Wallet authentication are unchanged.
- Normal sends support up to eight inputs, existing destination/change modes, and Send Max. Same-path input hashes are grouped within SDK limits, and signatures are restored to transaction input order.
- The runtime rechecks the selected account's actual node network ID, selected live outpoints, amounts, scripts and signatures before submission. Submission is not automatically retried.
- Tangem subscriptions preserve the full 33-byte key and use the node's correct scope framing. M5 and Hot Wallet use their existing request encoders and signing handlers.
- Historical coverage uses the existing 512-address-per-branch ceiling and discovery frontier plus 50-address trailing gap. Tangem uses smaller indexer batches, cached public derivation in the web runtime, and failure backoff measured from completion. Coverage failures never count as successful discovery.
- Tangem pull-to-refresh updates current balances without waiting for background coverage/history checks. Simulator-only network failures are not sufficient evidence of an iPhone defect.
- Programmable UTXOs remain unavailable for Tangem.

## Submission recovery

Before attempting broadcast, the app writes the expected transaction ID, network/account identity, selected outpoints, status anchor and exact signed plan to verified protected storage. Unknown submissions survive navigation/relaunch and are matched by account and input outpoints. Check Submission asks the selected node for accepted-transaction evidence. Retry Submission requires explicit confirmation and app authorization and resubmits the exact saved transaction; it does not create a new payment. Nothing retries automatically. Corrupt or unreadable checkpoint storage fails closed.

## Physical Mainnet check

1. Add Account on Mainnet, choose Tangem, enter a name and scan the card. Confirm the original /0/0 address matches the Tangem app and that known Mainnet funds/history appear.
2. Test a small payment, inspect the recipient/change on chain, then spend a change UTXO. Check live incoming updates, multi-input signing, Send Max and cancellation before broader use.
3. Mainnet/testnet node mismatch checks and signing plans have automated coverage. Automated checks never broadcast real funds; compilation and offline verification do not replace the physical-card trial.

## Device results reported by the user — December 15, 2026

These are user-reported physical-device results, not automated NFC or on-chain tests performed by the agent.

- Tangem account import, derived receive/change addresses, address freshness, UTXOs and transaction history work in the normal app flow on Testnet 10 and Mainnet.
- Normal Tangem sends and spending derived change UTXOs work. The user also reported successful incoming balance updates, persistence after restart, signing cancellation, multiple inputs, multiple destinations, interrupted-submission recovery and Testnet 10 regression checks.
- The Mainnet success screen appears, and Done returns to the wallet. Wallet/Settings long presses work after tab reordering.
- The user built and flashed the M5 development firmware, then successfully sent from the existing M5 wallet to a Tangem address. The M5 displayed the full ECDSA destination instead of the truncated Script preview.

## Final scoped review — December 15, 2026

- Reviewed the final iOS source changes, Tangem card tasks, public-key/address serialization, normal-send validation, network checks, submission persistence/recovery, subscription routing, fee handling, account import and success navigation. Included the imported settings changes in the review.
- The existing M5 signing/review/broadcast view and hot-wallet signing handler are byte-for-byte identical to the iOS branch base. Shared ECDSA destination decoding, script construction, review and fee sizing are intentional earlier additions; they allow existing signers to pay Tangem destinations.
- The M5 hand-written diff still exactly matches the original reviewed patch: address display recognition, 33-byte encoding, the 73-byte maximum address buffer and host tests. No firmware signing, derivation or transaction-processing source changed.
- The additional M5 diff is generated firmware_hash.rs metadata for the user's unsigned development build. This is separate from transaction signatures and preserves the existing development verification policy.
- No confirmed new blocking defect was identified in this scoped review. This is not a comprehensive security audit or release certification.

### Automated checks executed

- Signed generic iPhone Debug build and codesign verification passed. No simulator was used.
- Runtime Rust suite: 88 passed. Its documentation test remains ignored.
- Independent Kaspa consensus suite: 29 passed, 1 ignored.
- Bundled-runtime verification: 55 bridge exports loaded, with matching WASM/cache token.
- Mainnet Tangem plans, both derivation branches, signature verification, tamper rejection, address expansion, subscriptions, ECDSA destinations and post-broadcast navigation checks passed against the bundled WASM/source.
- Original funded proof harness: 16 synthetic checks passed. These tests do not fund or broadcast transactions.
- Swift codec: 17 public-vector checks passed. Host checks also verified protected submission persistence/reopening, network/outpoint isolation, corrupt-storage rejection, fee-path isolation and indexer batching.
- M5 development firmware compile and hash-convergence build passed using the installed esp-kassigner toolchain; seven host regression tests passed. The separate actual-screen extraction harness passed five tests, including 1,536 legacy-address comparisons and ECDSA recognition on both networks.
- Native XCTest source has not been executed in this pass. Release provisioning/distribution and hardware fault scenarios beyond the user's reports are outside this validation.

The final local verification build has code hash `5d56a052696b9f9c3f71baa4e5efb3fe38e7bd8b84321a578cfadbdcf6d7b6b9` and a 564,612-byte code segment. Its generated hash metadata was refreshed by the existing development build script. The earlier user-flashed build had hash `1e86503a1e79f8303db23e140fd7cc7a07720d1a94196465187273753ddd0738`; no additional flash was performed. All hand-written firmware source still matches the reviewed ECDSA patch.

The firmware base remains a7109bdeb2b40ca6564147aa98fb3af79e7d37e6. The iOS base remains 58f11f2bbe380e579ecef339fb2f157e37d9e79d. No commit, push, merge or additional hardware flash was performed during this review.

## Accepted limitation and build cleanup — December 15, 2026

- Testnet 10 M5-to-ECDSA/Tangem payments are not supported by the current network-bound firmware parser. The user explicitly chose to retain this limitation. It fails before signing with InvalidVaultSigningContext. Mainnet M5-to-Tangem payments and native Tangem signing on both networks remain supported; no firmware parser changes were made.
- The firmware provenance manifest now identifies commit e1783d2 and matches all pinned source-file hashes. This identifies source compatibility, not a production-signed firmware image.
- Local Web backups were moved intact to ignored tmp/web-backups/2026-12-15, outside the app's resource folder. Its manifest records original paths and SHA256 values. The backups are preserved and are not included in clean app builds or source snapshots.
- The established local M5 workflow is an unsigned development build with code-hash convergence. No firmware-signing key or production installer is required. See the M5 repository's docs/BUILD_FLASH_GUIDE.md, section 4. Development firmware verification and wallet transaction signing are separate concerns.

## Checks

```sh
cargo test --manifest-path Runtime/kassee/Cargo.toml --offline --locked
cargo test --manifest-path Runtime/kassee/consensus-tests/Cargo.toml --offline --locked
node scripts/verify-runtime.mjs
python3 Tests/TangemPostBroadcastChecks.py
node Tests/TangemMainnetChecks.mjs
node Tests/TangemNormalSendChecks.mjs
node Tests/TangemSubscriptionChecks.mjs
node Tests/TangemAddressExpansionChecks.mjs
```

These checks use public synthetic fixtures and do not broadcast transactions or use a simulator. Native XCTest source is separate from tests actually executed. NFC entitlements and ISO7816 identifiers remain configured. The SDK is pinned to revision `243d778811ca966b98c15807b1d45600a575a3aa`, with CryptoSwift 1.9.0.
