# Testnet public-account import — 2026-11-29

Active checkout: /Users/baileyreagantripp/Developer/KasSigner-iOS.
Branch: covenants-mainnet-migration. Scope: public import and account classification
only. No M5 changes, firmware flashing, transactions, mainnet enablement, runtime/
WASM edits, dependency installation, commits or pushes.

## Changes

- Add Account on Testnet exposes native Signing choices: M5 / Watch-only and
  On This iPhone. Public import reuses the existing key paste/compact QR scanner
  and Import action. Existing generate/restore flows remain under On This iPhone.
- Public imports explicitly bind the selected network, validate checksum/account
  shape and runtime public-key derivation, and require addresses for that network.
  Testnet version bytes normalize to ktub; mainnet public import stays mainnet.
- Duplicate Testnet accounts compare account public key plus chain code. M5
  exports SHA256 parent-fingerprint metadata while the phone fixture generator
  uses HASH160 metadata; these do not change descendant keys. Existing account
  IDs, names, signing classification, serialized keys and stable fingerprints are
  preserved when an equivalent account is already present. Network separation
  remains mandatory. No blanket rewriting of legacy backup fingerprints occurs.
- WalletProfile stores external/localTestnet classification. Legacy Testnet
  records decode as localTestnet and legacy mainnet records as external. The
  stableIdentity algorithm is unchanged. Public classification never depends on
  querying/reading a stored seed. Account settings label public accounts Watch-only
  and hide Show Recovery Words; existing local Testnet wallets retain that action.
- Public import has a separate coordinator entry point with no seed parameter or
  Keychain operations. It reuses durable account-save/vault-reassociation/recovery
  checkpoints and preserves incomplete recovery for retries without duplicates.
- The public-key JS call catches validation errors inside its invocation, preventing
  rejected keys from triggering the global runtime-failure hook. A subsequent
  valid import remains available.

Files: WalletProfile.swift, WalletImportResult.swift, KasSignerEngine.swift,
AddWalletView.swift, SettingsView.swift; tests added to PortfolioCalculationsTests.swift.
Pre-change snapshots: /private/tmp/kassigner-testnet-public-import-before-20261129.

## Verification and limits

124 signed iOS tests passed with zero failures, including 11 new public-import
cases, existing hot-wallet import coordinator, stable identity, account updates,
preferences, compact QR, funding/fee, receipt/discovery and refresh tests.
Log: tmp/covenants-mainnet-migration/testnet-public-import-ios-verified.log.
git diff --check passed. Simulators #2 and #3 received the same tested signed
build; installed executable hashes were compared successfully. Existing data was
not erased. Simulator #1 was not updated in this scope.

The first test compile caught an actor-isolation error in a new helper. The next
run caught isolated-fixture network selection assumptions and the invalid-key
runtime-recovery issue. These were corrected before the passing final run.

Native automation opened the updated simulator app and observed an existing
Testnet account, but did not reliably open the Add Account sheet. Therefore no
completed manual public import or physical M5 camera scan is claimed. Automated
compact-QR coverage includes incomplete/out-of-order/duplicate frames followed by
Testnet public import. Manual UI/camera validation remains below.

## User check

1. In the updated app, select Testnet 10, then Add Account.
2. Leave Signing at M5 / Watch-only. Name the account and scan the M5's public
   Watch-only/kpub QR; alternatively paste its public account key. Do not import
   recovery words. For a phone camera test, first run the current local app build
   on that phone; simulator installation alone does not update a physical phone.
3. Import; expect kaspatest receive addresses, a Watch-only account label, and no
   Show Recovery Words action for this account. Reopen the app and verify these
   remain true. Import the same public account again; expect Account Already Added.
4. Verify an existing phone-held Testnet account still has Show Recovery Words;
   opening or sharing those words is not needed for this check.

The M5's ordinary receive-address UI still displays mainnet addresses; do not
claim literal mainnet/Testnet address-string equality. Ordinary Testnet hardware
Send and v6 funding derivation-index support are the next scope. Funding and vault
spend hardware handoffs already exist but remain physically unverified. This
checkpoint is not mainnet readiness or authorization to fund mainnet vaults.
