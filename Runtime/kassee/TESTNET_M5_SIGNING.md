# Testnet 10 external signing — 2026-11-29

Branch: `covenants-mainnet-migration` in both local Developer checkouts. Mainnet
vault guards remain enabled. This checkpoint does not authorize mainnet funding.

## App behavior

Ordinary sends from public-only Testnet accounts reuse the mainnet Review
Transaction → Continue to Signing → Signing → signed-return review → Broadcast
Transaction flow. Review and Signing have a native trailing `Testnet 10` label.
Local Testnet accounts retain the existing phone-signing button. No new signing
screen or alternate visual theme was introduced.

Testnet ordinary sends, Send Max and vault funding prepare network-bound public
path metadata before generating the hardware QR. Preparation must preserve the
reviewed transaction contents. Signed returns must preserve network, paths,
transaction, covenant bindings and signatures. Changing account/network/node
invalidates the signing session; Retry cannot rebind an old review to a new
context. Testnet broadcasts use the selected node/failover configuration.

## KSPT v7

v7 is v6's native standard-input layout and network byte (0 mainnet, 1 Testnet),
with a fixed path block after all outputs, before existing S/C trailers. There
is one five-byte record per input followed by one per output: chain u8 and index
u32 little-endian. Input chain 1 is receive and 2 change. Output chain 0/index 0
means no hint; chain 2 means change. Indices are non-hardened, below 2^31.

The app derives and verifies input/change scripts against the public account.
Firmware independently derives all inputs and hinted change against the active
seed before producing any signature. It never searches other seed slots or
falls back to the old index-0..19 search. Raw private-key signing APIs reject v7.
Existing mainnet v4 and covenant v5 formats remain in place. Older firmware
rejects v7; there is no compatibility downgrade. Testnet change indices above
511 require v7; mainnet v4 retains its previous bound.

Network is display/session context, not a consensus or sighash field. It does
not prove network membership of the supplied UTXOs; node validation is still
required. No derivation, seed-storage, Schnorr or sighash primitive was changed.
Funding policy review remains in the app, per the user's explicit decision.

## Scoped firmware changes

- `wallet/transaction.rs`: primitive network/path flags and full child indices.
- `wallet/pskt.rs`: v7 parsing/serialization, bounded validation, active-seed
  standard signing and verified change recognition; no old signing-body rewrite.
- `handlers/camera_loop.rs`: route v7 to the partial-format parser.
- `tests/host-wallet/main.rs`: recognize v7 in the offline public-vector driver.

All paths above are relative to `bootloader/src` except the test driver.
No firmware was flashed during this checkpoint. The spare CoreS3 still needs
an explicitly authorized update before physical v7 testing.

## Validation

- 68 runtime Rust tests; 6 M5 host regressions; CoreS3 release target cargo check.
- 33 SDK-to-actual-firmware ordinary/Max/funding rounds, including eight mixed
  inputs, receive/change boundaries and change index 512; 116 rejection checks.
  Extreme input indices 65,535 and 2^31−1 use synthetic transport fixtures;
  ordinary builder fixtures use synchronized addresses through index 512.
- Existing 123 covenant firmware rounds, 382 invalid requests, 246 altered
  path/network returns, 246 QR reassembly checks; 8 v6 funding rounds and 25
  rejection checks; 20 follow-up ordinary/Max firmware v4 rounds.
- 26 pinned production Rusty Kaspa consensus tests, reference commit
  `01b532e8b553523216471682649693af92f0fd16`.
- Signed simulator tests: import/classification, fee policy, funding plans and
  covenant compatibility (40 tests).

## Physical test order after a separately approved firmware flash

1. Keep the new test seed on the spare M5. Use its public Testnet account in iOS.
2. Receive test coins, then ordinary fixed-amount send: compare Testnet prefix,
   destination, amount and fee on M5; sign, scan back and broadcast.
3. Repeat with Send Max. Confirm destination receives the amount reviewed.
4. Fund and spend a new time-lock; then exercise protected-vault approved,
   delayed and recovery paths using independent destination/recovery keys.
5. Exercise funding from an address beyond index 19 and change spending.
6. Repeat wrong-active-seed rejection without broadcasting.

Physical v7 signing, broadcasting and mainnet readiness are not established by
host/simulator tests. Mainnet testing follows successful hardware Testnet QA.
