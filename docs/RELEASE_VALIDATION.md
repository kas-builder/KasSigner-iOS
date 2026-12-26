# Covenant release candidate: preparation and sign-off

This is a release gate for the complete migration, including batches one and two. It does not merge, push, commit, stage files, alter a real wallet, flash an M5, or broadcast a transaction. Mainnet support exists in the candidate; readiness still depends on the manual checks below.

## Prepare the reviewable changeset

Run from the active app checkout after satisfying `Runtime/README.md` prerequisites:

```sh
node scripts/prepare-changeset.mjs --m5-source /path/to/KasSigner-M5Stack-checkout
```

The command leaves the working files and both Git indexes/branches alone. Its new ignored `output/covenant-candidate-.../` directory contains:

- `ios-changes.patch`: the complete app changes against local main, including new Rust modules, scripts, tests, fixtures, documentation, and bundled runtime.
- `m5-companion.patch`: the existing firmware changes and host harness against the firmware base revision. The firmware checkout is read only.
- `source/`: a clean archive of app main with the app patch checked and applied outside Git discovery; every file is checked against the working-source manifest.
- `firmware-host-source/`: the matching public source inputs for host execution. It is not a complete board build or a flashable image.
- `changeset.json`: base revisions, patch hashes, all prepared source hashes, toolchain pins, and a manual-validation-pending marker.

Required M5 code is currently a companion changeset, not merely the recorded base commit. Its exact file hashes in `Runtime/kassee/tests/firmware-source.json` are the check: a different implementation fails the runner even if the repository/branch name looks right. To build physical firmware later, use the full firmware checkout with that companion changeset and its established signing/flashing procedure; do not flash the host-test snapshot.

Local `tmp/`, `output/`, and the existing `KasSigner/Resources/Web/bridge 2.html` backup are intentionally excluded and left on disk. Xcode copies Web as a folder, so the gate rejects unexpected Web resources. Use the prepared `source/` for validation and device builds, rather than accidentally shipping a local backup.

## Run the automated gate from the prepared source

Use an installed iPhone simulator destination; no simulator runtime is downloaded. List available devices with `xcrun simctl list devices available` and substitute its UUID:

```sh
cd output/covenant-candidate-.../source
node scripts/verify-covenants.mjs \
  --source-manifest ../changeset.json \
  --m5-source ../firmware-host-source \
  --ios-destination 'platform=iOS Simulator,id=YOUR-INSTALLED-SIMULATOR-UUID'
```

`--runtime-only` explicitly runs the runtime/firmware portion without iOS; it is not a full release pass. Every invocation gets fresh artifacts under that source snapshot's `tmp/covenant-validation-.../`. A failure stops the run, retains its log, and marks `report.json` failed. Do not reuse an older successful report after changing prepared source files.

The full gate checks:

1. Pinned tools, prepared source/firmware hashes, unexpected bundled Web files, and an exact runtime source rebuild.
2. Native Rust tests and a freshly built firmware host with its original cryptography/parser tests.
3. Fresh actual-firmware signing fixtures, all pinned consensus tests including fixture-dependent tests, and fresh discovery bodies.
4. Mainnet/Testnet funding and every supported vault path, signature mutations, changed destinations/rules/keys/networks, QR transport, and ordinary/Send Max spends from terminal vault outputs.
5. Bridge export/hash integrity, signed simulator XCTest regressions, and a Release simulator build.
6. Unchanged source hashes after validation. Generated artifacts are separate from source.

All signing uses published test vectors and synthetic outpoints. Host execution does not test the camera, LCD review, physical seed selection, iPhone authentication, or live node acceptance. Record the final runtime SHA from `report.json` with the device evidence.

## On-device checklist — Testnet first

Use small test amounts and separate vault outputs for terminal paths: each spend consumes its selected output. Record app version/configuration/bundle ID, iPhone/iOS, M5 firmware build/source provenance, runtime hash, node/version, transaction IDs, source outpoints, destinations, fees, DAA observations, and confirmed results. Never put recovery words, private keys, or recovery files/signed payloads in the test report.

Build `source/KasSigner.xcodeproj` using the same signing identity and bundle ID as the existing test installation when testing upgrades. Do not uninstall the app or reset its Keychain to test recovery. A different Debug/Release bundle ID is a different app/data container. Keep an independently protected vault recovery export first; use a spare test installation for restore tests.

| Check | Expected result |
| --- | --- |
| Existing installation and legacy records | Existing accounts/vaults survive upgrade. Saved legacy addresses, rules, script versions, and balances are unchanged; they are not silently upgraded. |
| Protected funding | Choose wallet UTXOs, a deposit smaller than their total, Normal/custom fee, and non-default change address. Destination/amount/fee/change agree before and after M5 signing; node accepts funding and confirmed status/balance is correct. |
| Time-lock funding and claim | Default picker is roughly five minutes ahead; chosen date persists. Confirm fixed destination/DAA on review. Claim is blocked before maturity and succeeds after the node's DAA passes the lock. The recipient then spends the received output normally. |
| Protected approved exit | Fund a separate vault, use an approved destination, verify M5 review, broadcast, and confirm correct recipient/balance/status. |
| Protected delayed exit | Fund another vault, start a withdrawal to an unapproved destination, restart/refresh while waiting, then complete only after node-confirmed maturity. The committed destination cannot change. |
| Original-stage recovery | With the recovery public account imported/derived and the correct recovery wallet active on M5, recover an untouched vault to its fixed recovery destination. Keep the vault-owner account open in the app to operate its vault; do not change app accounts mid-authorization. |
| Pending-stage recovery | Start a separate delayed withdrawal, recover it during the delay using the recovery key, and confirm the owner can no longer spend that consumed pending output. |
| Recipient follow-up | After each terminal path, select the exact received UTXO, send part normally, and Send Max its ordinary change. Covenant tags must not trap the recipient's funds. |
| QR/device review | Physical camera scan works in both directions; compare full destinations/amounts/fee/network on M5. Wrong active M5 wallet is rejected; correct wallet succeeds. Verify normal Mainnet/TN10 address prefixes on the device review. |
| Cancel before Broadcast | After M5 signing but before tapping Broadcast Transaction, cancel a new setup. Both unfunded draft representations disappear. |
| Uncertain funding | If submission becomes uncertain after journaling, record and transaction ID survive relaunch. Draft deletion is blocked. Vault Options → Retry Funding authenticates and retries the exact saved transaction; an already-visible funding output is recognized without a new submission. |
| Lock/unlock | Lock/unlock/reopen and refresh; records remain intact. If a temporary storage retry appears, unlocking plus Retry recovers without erasing/replacing the registry. |
| Backup/restore | On a spare installation with the same public account, import the recovery file. Addresses/rules and pending funding IDs survive. Reimport over an edited draft: local amount/Send Max, fee, and change choices remain; older backups do not clear them. |
| Authentication/context | Deny authentication: no send. Back out while a local Testnet send is preparing: no hidden broadcast. If UI permits changing account/node while pending, it must require a fresh review. OS authentication can prevent such UI switching; the automated injected-context tests cover that exact boundary. |

Do not repeatedly fund vaults trying to force a network/storage fault. Airplane mode before submission may fail the initial live checks before any journal exists; that is not an uncertain-broadcast recovery case. Automated tests inject failures at the exact before-write, after-write, lost-response, and post-submit-save boundaries. Do not fill storage, erase the registry, or delete a funded/unconfirmed record to simulate a fault.

After Testnet passes, run small Mainnet hardware-only funding/withdrawal smoke checks with matching firmware, including a time-lock claim and protected approved/delayed/recovery paths. These are user-controlled transactions; the automated gate broadcasts nothing. Verify confirmation on the configured node and the exact received outputs, not just the app's success screen. Optional lower-fee fallback must require confirmation if encountered; do not deliberately pay the 10-KAS maximum to test a ceiling already exercised offline.

## Release decision

Keep the complete app runtime/bridge/UI/model changes together. Review both patches and `report.json`, finish the physical-device matrix with the exact candidate, then explicitly approve commits/merge/push separately. A passing automated report is not a claim that hardware, live-network maturity, or interruption behavior has been observed on-device. Any later source or firmware change invalidates the matching hash evidence and requires the affected checks again.
