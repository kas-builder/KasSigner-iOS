# Covenant hardware-signing checkpoint

## Source and isolation

Firmware baseline: published main `f725c95902b16e73afa54a4e7deeaacdef5fa340`,
package 2.0.0. The user reports this main-branch firmware is installed; its binary
hash has not been independently checked. The original checkout is cloud-only;
implementation uses `../KasSigner-M5Stack-covenants-mainnet-migration`.

Both repositories remain on `covenants-mainnet-migration`. Local main and
origin/main remain unchanged. No commits, pushes, release signing, flashing,
real-seed access, or broadcasts were performed. Mainnet remains disabled.

Consensus reference: production Rusty Kaspa v2.1.0,
`01b532e8b553523216471682649693af92f0fd16`. Exact script templates come from
`src/kspt_protected_vault.rs`; finalized actual-firmware signatures are checked
with the pinned production script engine. The device does not run that VM.

## Completed transport and key binding

Canonical PSKB remains the sole finalization source. Every relay generation is
reconstructed and bound to it before accepting a device return. v1 inline
covenant bindings and v3 trailers normalize to identical signed identities;
returned fields never overwrite the PSKB. M5 signed serialization preserves
stealth and covenant trailers, including 16-bit authorizers and 32-byte IDs.

The new vault flow uses an explicit action, exact receive/change index, and
selected display network. Recovery keys are read from the committed recovery
address script, rather than a positional pubkey scan. The M5 uses the active
seed only; another loaded seed is not a fallback. Existing account/child
primitives and Schnorr/sighash implementations are unchanged.

## KSPT v5 (unreleased format)

The canonical unsigned PSKB has input proprietaries `vaultSigningPath` with
exactly `{action, chain, index, network}`. The existing action metadata must
agree. Chain is 0 receive / 1 change, index is non-hardened, and network is
0 mainnet / 1 Testnet 10. Protected destination metadata must match that network.
The Swift/JavaScript bridge requires the network and selected public account
kpub explicitly when preparing. Before emitting a QR, the runtime derives that
account/chain/index and requires its key to equal the committed branch signer.
The kpub is used locally and is not added to the signing wire.

v5 retains the v3 core layout. Immediately after the input's u16 redeem length
and redeem bytes it carries:

| Field | Encoding |
| --- | --- |
| action | u8: 1 time claim, 2 approved, 3 begin delay, 4 root recovery, 5 mature, 6 pending recovery |
| chain | u8, 0 or 1 |
| index | u32 little endian, 0 through 2,147,483,647 |
| display network | u8, 0 mainnet or 1 Testnet 10 |
| committed delayed destination | exactly 36 versioned P2PK bytes, **only for action 3** |

The destination for delay creation is also derived from the canonical PSKB's
`protectedVaultV2Destination`; it must match on return, independently of the
signature. The device reconstructs the pending hash from the script's own
pending prefix/suffix and this destination, and compares it with output 0.
Earlier firmware rejects v5 instead of ignoring its context. The format was
extended before any device deployment; there is no released earlier v5 format.

Only one input/output, native transaction version 1, SIGHASH_ALL, no gas,
payload, stealth, existing signatures, or mixed contexts are supported.
Signature position 0 identifies the explicitly committed branch signer.
Network selects review encoding; it is not a Kaspa consensus/signature field.
It is separately bound to canonical request/return identity and does not prove
which network a UTXO exists on. Absolute DAA review does not prove current DAA.

## Complete known-template validation

The new validator recognizes every instruction of the generated time-lock
V1/V2 and Protected Vault V2/V3 root/pending scripts. It rejects unknown rules,
nonminimal pushes/numbers, trailing instructions, wrong fixed fee arithmetic,
changed output/authorizer checks, and altered pending construction. It checks
one to five unique approved P2PK addresses, valid curve keys, distinct
recovery public key, corrected recovery/approved separation, consistent root/pending
fee policy, fixed 0.1 KAS fee cap, relative/absolute DAA domains, and nonce shape.

The funded P2SH hash must match the complete redeem. Approved output must be
in the exact list. Recovery and mature outputs must match the committed
address. Delay creation must produce the reconstructed pending P2SH. Sequence
and locktime must match the chosen action. Fee is positive and within the cap;
legacy balance floors and signed script-integer bounds are enforced. Output
binding shape is checked; the actual source covenant ID still requires trusted
UTXO data/live-node validation. This exact recognizer is not a general VM or a
replacement for consensus, relay policy, or contextual maturity checks.

The app applies the same template/output recognition during request preparation.
Canonical preparation rejects contradictory, signed, standard-send, or stealth
contexts. Returned action, path, network, destination hint, transaction identity,
and Schnorr signature must all match before merge.

## Required format and device review

The user explicitly selected requiring v5 for recognized vaults. Older clients
must update before signing these contracts with the new firmware. Existing
funded scripts/addresses are preserved and remain spendable through the updated
flow; no contract migration is imposed by the signing format.

All four legacy signing APIs reject recognized time-lock/protected-vault
scripts without context. All legacy P2SH inputs first require a matching
provided redeem hash, preventing a substituted generic redeem from bypassing
recognition. v2/v3 KSPT rejects these requests before review with an upgrade
message; the guards also apply to other parser paths at signing. Ordinary
funding, genuine P2SH multisig, and other matched generic covenants remain
supported. Existing cryptography/signing bodies have only the policy precheck
added, with no derivation/signature algorithm changes.

Known-vault review retains the existing two-page navigation and confirmation
controls, fonts, colors, and address highlighting:

- Summary: actual action, amount, fee, relevant DAA constraint or Immediate,
  network/contract version, and owner/recovery path.
- Destination: exact terminal address; delay creation shows the **committed
  eventual P2PK destination**, whose pending output hash was verified by the
  device. The action makes clear this starts a delay rather than paying now.
- Confirmation: the validated action replaces the generic covenant label.

A new additive address helper reuses existing conversion/checksum helpers for
mainnet/Testnet review. Ordinary address functions remain unchanged. Physical
screen spacing, camera/QR interaction, seed-manager integration, and runtime
memory conditions have not been tested on a device.

## App QR integration

Testnet vault review now offers Sign with M5. A public-only imported account can
fund and spend without a mnemonic stored on the phone. Recovery still requires
its public account/address path to be available in the imported address lists;
there is no guessing, hidden scan, or manual-path override. If the recovery
address is beyond that list, derive/import the matching public address first.

Protected-vault preparation remains unsigned until a signer is selected. The
existing local Testnet option remains available when that signing account has a
stored Testnet seed; the availability check requests no seed data. The hardware
path never loads it. Both time-lock and protected-vault funding also offer the
existing M5 QR transport; funding remains an ordinary P2PK-input transaction.

A vault spending session adds the validated v5 context, proves that transaction
contents stayed unchanged, and hashes the exact prepared PSKB. The shared QR
screen requires v5, binds the signed return to that original relay/PSKB, verifies
signatures and policy, and hands the result back to the originating review.
It cannot broadcast a custom-session result through the generic QR broadcast
button. After scanning, the originating view performs Face ID authorization,
checks the source outpoint for spends/claims, verifies contents/signatures again,
and uses its existing broadcast and vault-recording path. Changed/consumed spend
outputs invalidate the cached request and signature. No automatic downgrade or
fallback to local signing occurs after choosing hardware.

Funding uses the existing M5 address/amount review. The device does not yet
receive the new output contract's full policy. The user explicitly selected
keeping app descriptor/address verification, rather than adding funding-policy
logic to the device. Funding therefore relies on the verified canonical app
descriptor and the user's address/amount comparison on M5. Input-covenant rule
verification does not attest the new funding policy. Mainnet sessions stay blocked.

The new code does not update firmware. The user's currently installed main
firmware does not support v5; the app's v5 QR screen states that the updated
covenant firmware is required. Device upgrade/build verification remains separate.

## Verification (November 11, 2026)

- 65 native runtime tests passed; the existing example-only doctest remains
  explicitly ignored and is not a covenant verification test.
- 123 actual-firmware host signing rounds passed. These cover both contract
  generations, separate owner/recovery seeds, both recovery stages, legacy
  cancellation-only policy, receive/change recovery paths, indices 0/19/20/511/
  65,536/2,147,483,647, two to five approved addresses, and DAA encoding boundaries.
- All 123 device review models matched expected destination, action, DAA,
  contract version, role, and network. Three cases check offline mainnet-format
  terminal transactions. Mainnet delay finalization retains its existing
  Testnet-only guard until the later mainnet integration scope.
- All 123 finalized actual-firmware transactions passed pinned production
  Rusty Kaspa script execution. All 22 consensus tests passed with the generated
  fixture test explicitly enabled using `--include-ignored` (none skipped).
- 382 invalid firmware requests rejected, including instruction mutations with
  recomputed P2SH hashes, wrong/no active seed, wrong/hardened paths, malformed
  context, destination/pending-hash changes, legacy floor violations, invalid
  curve keys, integer bounds, missing context through all four legacy signing
  APIs, and a substituted legacy redeem.
- 123 changed returned paths and 123 changed returned networks rejected.
- 246 request/response SVG generation and reassembly checks passed. Reassembly
  uses modeled KQ v2 envelopes through the actual runtime decoder, including
  reverse order and duplicates. These are not camera/optical or M5 frame tests.
- Native public-account preparation rejects account/path mismatches before QR
  generation, in addition to the device’s independent active-seed check.
- Three actual-firmware legacy funding/multisig/other-covenant rounds passed;
  eight old-format vault requests rejected as required. The modeled transport
  suite still passed ten rounds and 32 unsafe/unsupported rejections.
- Five host test functions passed: three trailer tests, all 14 existing KSPT
  self-tests, and all 24 existing BIP32/BIP39/Schnorr/sighash self-tests, unchanged.
- All 36 selected iOS simulator tests passed. The added native integration test
  prepares recovery using a separate public account with no stored phone seed,
  verifies session/digest/QR preparation, and rejects wrong accounts, chains,
  indices and mainnet sessions. Wrong signer errors retain their readable text.
- Production M5Stack ESP32-S3 compile check passed with the existing offline
  toolchain/lockfile. Full signed firmware/release build was not performed.
- Installed-WASM vault/version/policy regression suite passed.
- Installed WASM SHA-256 prefix: `8994f3798cdafef1`. Both checkouts passed
  whitespace checks; a changed-file allowlist confirmed the complete nine-file
  production firmware scope against main. Seed/cryptography source is unchanged.

## Reproduction

From the iOS root:

```sh
cargo +stable test --offline --locked --manifest-path ../KasSigner-M5Stack-covenants-mainnet-migration/tests/host-wallet/Cargo.toml --target-dir tmp/covenants-mainnet-migration/m5-host-target
cargo +stable build --offline --locked --manifest-path ../KasSigner-M5Stack-covenants-mainnet-migration/tests/host-wallet/Cargo.toml --bin vault-host-signer --target-dir tmp/covenants-mainnet-migration/m5-host-target
node Runtime/kassee/tests/hardware-vault-context.mjs
KASSIGNER_HARDWARE_CONTEXT_RESULTS="$PWD/tmp/covenants-mainnet-migration/hardware-vault-context-results.json" cargo test --offline --locked --manifest-path Runtime/kassee/consensus-tests/Cargo.toml -- --include-ignored
node Runtime/kassee/tests/hardware-vault-transport.mjs KasSigner/Resources/Web/pkg/kassee_tx.js tmp/covenants-mainnet-migration/m5-host-target/debug/vault-host-signer
```

The fixture-dependent consensus test is explicitly ignored in ordinary runs
because it requires generated firmware signatures. The command above enables it
and fails if the fixture file or any of its 123 cases is missing.

## Remaining gates

- Prepare the isolated firmware for controlled testing; funding network display/context
  is implemented and offline-verified. No flashing or release signing has occurred. Funding will keep the user-selected app
  descriptor/M5 address-comparison trust boundary; no funding-policy firmware
  implementation is required.
- Physical Testnet review/camera/QR/seed-selection and complete lifecycle tests,
  including subsequent spending of tagged withdrawal/recovery outputs.
- Live-node relay, fee, contextual maturity, backup/recovery, and mainnet network
  integration. No mainnet funding or physical firmware upgrade is enabled here.

The firmware's `docs/COVENANT_CHANGE_RECORD.md` lists every production file and
host-harness change against the published baseline.

## Funding network display/context — November 12, 2026

Implemented KSPT v6 for standard-input vault funding. Its layout is v3 with one
network byte immediately after flags: 0 mainnet, 1 Testnet 10. New Testnet vault
funding builders stamp global proprietary `fundingNetwork: 1`; this is preserved
in the canonical PSKB and deterministically selects v6. Invalid networks,
v4/funding-context combinations and mixed funding/v5 contexts are rejected.
The app's funding QR handoff requires v6/Testnet 10, with the existing firmware
requirement message. Legacy requests without metadata retain their old layout.

Firmware parses the explicit context, restricts v6 to native standard P2PK
inputs and P2PK/P2SH outputs, rejects redeem/vault inputs and unsupported
payload/gas/stealth/trailers, and preserves the network in signed v6 returns.
The generic P2PK response serializer delegates to v6 for these requests, so it
cannot silently lose context. App return verification compares that context
against the canonical PSKB; changed networks and downgraded returns fail.
Funding review uses the supplied prefix/checksum for both destination and
change; Testnet amounts and fees use TKAS. Existing encoders, seed/derivation,
Schnorr and sighash behavior remain unchanged. The network is review metadata,
not signed consensus data or proof of network membership. Full output policy
review remains app-side, as the user selected.

Offline verification:
- Eight actual-firmware funding rounds cover time-lock V1/V2 and Protected
  Vault V2/V3 on both display networks. Every destination/change address matches
  the runtime's address codec, and merged signatures verify.
- 25 malformed/unsupported requests and changed/downgraded returns rejected;
  invalid proprietary values and a v4/context conflict are also rejected.
- Six host test functions pass, including unchanged crypto/KSPT self-tests,
  legacy address vectors and equality of old/new mainnet P2PK/P2SH encoders.
- Production ESP32-S3 compile check passes. Existing 123 vault-signing rounds,
  382 invalid requests, 246 returned path/network mutations, legacy transport,
  policy/version suites, 65 runtime tests, 22 consensus tests and 36 selected
  iOS simulator tests pass.

Reproduce the new boundary suite with:
`node Runtime/kassee/tests/hardware-funding-network.mjs` after rebuilding the
runtime and firmware host driver using the commands above. Evidence is under
`tmp/covenants-mainnet-migration/network-*.log`; firmware compile/host logs are
in `/tmp/m5-network-*.log`. Mainnet-format fixtures are offline checks only;
mainnet app sessions/funding remain disabled. No release signing, flashing,
physical M5 access or broadcast occurred. Physical funding QA is still pending
and deferred until implementation is complete, per user instruction.

## Manual Testnet QA after the controlled firmware upgrade

1. Import owner and recovery **public** accounts on the phone; keep the recovery
   seed off the phone. Use separate recipient keys and select Testnet 10.
2. Fund a time-lock vault through its funding flow with Sign with M5. Check the
   funding address/amount/fee. Return the signed QR, then authenticate and fund.
   After maturity, use Sign with M5 for its claim and verify the fixed destination
   and absolute DAA on the device. Return, review and authenticate to broadcast.
3. Fund a Protected Vault V3 through its funding flow. Test an approved withdrawal
   and a delayed withdrawal. For delay creation compare the device's committed
   eventual address, delay, amount, fee, owner path and Testnet label.
4. With a pending output, activate the independent recovery seed on the M5 and
   choose Recover Funds in the app. Verify the fixed recovery destination and
   Immediate on the M5. No phone seed import should be required.
5. Test recovery from the original vault as well as from the pending stage, then
   a separate delayed withdrawal that matures and completes with the owner seed.
6. Select the wrong active seed for a vault spend: the device must reject it;
   a watch-only account must never get a broadcast action from an invalid return.
7. Exercise cancellation/back navigation and rescanning; ensure no cached signed
   result is applied to a newly prepared transaction. Confirm normal Testnet
   local signing still works for accounts intentionally holding a phone seed.
8. Check recorded transaction IDs, exact output balances, backup/reload state,
   and subsequent spending of the tagged withdrawal/recovery outputs.

These physical steps have not been performed. Use the KSPT/KasSigner signed-QR
export expected by the app; there is no legacy vault-format fallback. This is
Testnet-only QA, not authorization for a mainnet deposit or device flashing.
