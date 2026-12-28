# KIP-22 integration

Branch: `kip22-integration`, starting from iOS main `78adee75` (8.1, build 1).

## First milestone

Testnet 10 Hot Wallet supports Standard and KIP-22 (Experimental) in the normal Add Account screen. Standard remains the default. M5Stack retains Standard signing; Tangem's signing and account-import implementation is unchanged. No M5 firmware changes or flashing are part of this milestone.

KIP-22 follows the application-layer draft at https://github.com/kaspanet/kips/pull/48, inspected December 15, 2026: account `m/22'/111111'/0'`, receive `/0/index`, change `/1/index`; redeem script `<32-byte x-only public key> OP_CHECKSIG`, committed by ordinary BLAKE2b-256 P2SH. Existing accounts retain their current derivation and stable identity. KIP-22 account format is saved with the profile, cannot be switched in place, and must also be selected when restoring its recovery words.

## Implementation boundaries

- The shared address/script functions accept Mainnet or Testnet 10 explicitly. Hot-wallet generation, signing, app import and broadcast remain Testnet 10 only. Mainnet activation and M5 signing are later milestones using this same script implementation.
- KIP-22 uses the existing Keychain seed storage and normal send review, authentication, labels and success navigation. No new seed-export or logging path was introduced.
- Normal sends retain current input/destination limits, Standard/Privacy/Decoy modes, multiple destinations and change, custom fees and Send Max. P2SH witness bytes are included in compute/transient mass and fee verification.
- The signer checks the purpose-22 seed/account match, receive/change paths, exact redeem commitments, change ownership, counts, duplicate inputs, amounts and ordinary native transaction shape. Broadcast additionally checks the actual Testnet 10 node and current selected UTXOs. It is not automatically retried.
- Receive/change pools, discovery, history and balances use the normal app flow. KIP-22 has a separate correctly framed P2SH subscription request; existing subscription encoders remain unchanged. Address expansion preserves and validates the existing pool and has a 10,000-address limit per branch.
- Programmable UTXO creation is unavailable for KIP-22 accounts in this milestone. Standard accounts and their existing vaults retain their existing behavior. There is no fallback to purpose-44 signing for KIP-22 inputs.
- This hides public keys in unspent outputs only while they have not been exposed elsewhere. It is not a post-quantum signature scheme. Do not publish the account public key if relying on that property.

## Checks

```sh
cargo test --manifest-path Runtime/kassee/Cargo.toml --offline --locked
cargo test --manifest-path Runtime/kassee/consensus-tests/Cargo.toml --offline --locked
node scripts/verify-runtime.mjs
python3 Tests/GenerateKip22Vectors.py --check
node Tests/Kip22RuntimeChecks.mjs
swiftc KasSigner/Models/WalletProfile.swift Tests/Kip22ProfileChecks.swift -o /tmp/kip22-profile-checks
/tmp/kip22-profile-checks
```

The account fixture uses independent Python standard-library BIP32, secp256k1 and CashAddr arithmetic with the published BIP39 test mnemonic. Offline checks cover native and bundled-WASM transactions, receive/change inputs, payment modes, multiple recipients, Send Max, exact consensus compute mass, independent Kaspa script execution and rejection of altered outputs, incorrect seeds, origins and networks. No simulator or real wallet data is used. Native XCTest execution and physical Testnet sends remain separate from compilation and offline checks.

## Physical Testnet check

1. Select Testnet 10, then Add Account → Hot Wallet → Address Format → KIP-22 (Experimental). Create a test account or restore test recovery words with this format selected.
2. Confirm the normal Receive screen displays a P2SH address (`kaspatest:p...`). Fund a small amount from an existing Testnet wallet and check automatic balance/UTXO/history updates.
3. Send part of that UTXO, then spend its change UTXO. Check normal review, authentication, fee, recipient outputs and Done navigation.
4. Check multiple inputs, multiple recipients, Privacy/Decoy modes and Send Max with small test amounts. Cancel before broadcast and confirm no transaction is sent.
5. Restart the app and switch wallets/networks; confirm format, addresses, labels and balances persist. Restore the same test words as KIP-22 and confirm the same addresses are discovered.
6. Check an existing Standard hot wallet and M5 account still work. Do not test this milestone with Mainnet funds or change the M5 firmware.
