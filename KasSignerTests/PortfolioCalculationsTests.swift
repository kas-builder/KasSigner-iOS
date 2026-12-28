import CryptoKit
import Foundation
import XCTest
import SwiftUI
import UIKit
@testable import KasSigner

@MainActor
final class CovenantVersionCompatibilityTests: XCTestCase {
    func testMainnetBackendBuildsVerifiedTenKasFundingWithoutLocalSigning() async throws {
        let engine = KasSignerEngine()
        // Synthetic public generator point/account chain code, encoded as a mainnet kpub.
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let imported = try await engine.importKpub(KpubQRPayload.canonicalKpub(from: "01" + raw), network: .mainnet)
        let profile = WalletProfile(name: "Public mainnet fixture", kpub: imported.kpub, network: KaspaNetwork.mainnet.rawValue,
            receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
        XCTAssertFalse(profile.isLocalTestnetWallet)
        let descriptor = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
            destination: imported.receiveAddresses[2], locktimeDAA: 10000, nonceHex: "0303030303030303",
            scriptVersion: CovenantCreationPolicy.timeLockedScriptVersion)
        XCTAssertEqual(descriptor.maximumClaimFeeSompi, 1_000_000_000)
        let key = descriptor.ownerPublicKey
        let bytes = stride(from: 0, to: key.count, by: 2).map { UInt8(key.dropFirst($0).prefix(2), radix: 16)! }
        let input = WalletUTXO(txID: String(repeating: "3", count: 64), index: 0, amount: 100_000_000,
            scriptPublicKey: [0x20] + bytes + [0xac], blockDAAScore: 1, covenantID: nil, derivationChain: "receive", derivationIndex: 0)
        let wire = try await engine.buildProtectedVaultFundingPSKB(profile: profile, selectedInputs: [input],
            vaultAddress: descriptor.vaultAddress, amountSompi: 50_000_000, feeSompi: 500_000,
            descriptorJSON: try XCTUnwrap(descriptor.fundingDescriptorJSON))
        let hardware = try await engine.prepareNetworkSigningPSKB(wire, profile: profile, network: .mainnet)
        let before = try await engine.summarizePSKB(wire, network: .mainnet)
        let after = try await engine.summarizePSKB(hardware, network: .mainnet)
        try SignedProtectedVaultFundingVerifier.verifyTransactionContents(unsigned: before, signed: after)
        let relay = try await engine.relayPSKBToKSPT(hardware)
        XCTAssertEqual(String(relay.dropFirst(8).prefix(6)), "070000")
    }

    func testTimeLockReviewAcceptsDerivedVaultOnlyOnItsSelectedNetwork() async throws {
        let engine = KasSignerEngine()
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let kpub = try KpubQRPayload.canonicalKpub(from: "01" + raw)
        for network in KaspaNetwork.allCases {
            let imported = try await engine.importKpub(kpub, network: network)
            let profile = WalletProfile(name: "Public network fixture", kpub: imported.kpub, network: network.rawValue,
                receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
            let descriptor = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
                destination: imported.receiveAddresses[2], locktimeDAA: 10000, nonceHex: "0303030303030303",
                scriptVersion: CovenantCreationPolicy.timeLockedScriptVersion)
            XCTAssertTrue(CovenantNetworkPolicy.hasExpectedAddressPrefix(descriptor.vaultAddress, network: network),
                "Both Continue and the review re-derivation check must accept this network")
            XCTAssertFalse(CovenantNetworkPolicy.hasExpectedAddressPrefix(descriptor.vaultAddress,
                network: network == .mainnet ? .testnet10 : .mainnet))
            let repeated = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
                destination: descriptor.destinationAddress, locktimeDAA: descriptor.locktimeDAA,
                nonceHex: descriptor.nonceHex, scriptVersion: descriptor.effectiveScriptVersion)
            XCTAssertEqual(repeated.vaultAddress, descriptor.vaultAddress)
            XCTAssertTrue(CovenantNetworkPolicy.hasExpectedAddressPrefix(repeated.vaultAddress, network: network))
        }
    }

    func testPendingExitSizingUsesTheVaultNetworkAndRejectsMixedNetworks() async throws {
        let engine = KasSignerEngine()
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let kpub = try KpubQRPayload.canonicalKpub(from: "01" + raw)
        for network in KaspaNetwork.allCases {
            let imported = try await engine.importKpub(kpub, network: network)
            let profile = WalletProfile(name: "Public pending fixture", kpub: imported.kpub, network: network.rawValue,
                receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
            let descriptor = try await engine.deriveProtectedVault(profile: profile, receiveIndex: 0,
                approvedAddresses: [imported.receiveAddresses[1]], recoveryAddress: imported.receiveAddresses[2],
                emergencyAnytime: true, delayDAA: 600, scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
            let vault = ProtectedVault(profileID: profile.id, amount: 20, approvedAddresses: [imported.receiveAddresses[1]],
                recoveryAddress: imported.receiveAddresses[2], recoveryPath: .emergencyAnytime,
                delayDays: 0, delayHours: 0, delayMinutes: 1,
                ownerDerivationIndex: descriptor.ownerDerivationIndex, ownerPublicKey: descriptor.ownerPublicKey,
                redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress, scriptVersion: descriptor.scriptVersion)
            let script = try await engine.vaultLiveOutputScript(redeem: descriptor.redeemScriptHex, address: descriptor.vaultAddress, network: network)
            let live = WalletUTXO(txID: String(repeating: "4", count: 64), index: 0, amount: 2_000_000_000,
                scriptPublicKey: script, blockDAAScore: 1000, covenantID: String(repeating: "5", count: 64))
            let pending = try await engine.buildProtectedVaultV2SpendPSKB(utxo: live, vault: vault,
                destination: imported.receiveAddresses[3], path: "beginDelay", feeSompi: 500_000)
            try await engine.validateProtectedVaultPendingExits(pending, vault: vault, destination: imported.receiveAddresses[3], network: network)
            do {
                try await engine.validateProtectedVaultPendingExits(pending, vault: vault,
                    destination: imported.receiveAddresses[3], network: network == .mainnet ? .testnet10 : .mainnet)
                XCTFail("Exit sizing must reject the wrong selected network")
            } catch { }
        }
    }

    func testCovenantReviewRejectsAccountNodeOrNetworkChanges() throws {
        let account = UUID()
        let initial = VaultRefreshCoordinator.Context(network: KaspaNetwork.mainnet.rawValue, node: ["mode": "automatic"])
        XCTAssertNoThrow(try CovenantNetworkPolicy.requireCurrentReview(initial, current: initial,
            accountID: account, selectedAccountID: account))
        for current in [
            VaultRefreshCoordinator.Context(network: KaspaNetwork.testnet10.rawValue, node: ["mode": "automatic"]),
            VaultRefreshCoordinator.Context(network: KaspaNetwork.mainnet.rawValue, node: ["mode": "custom", "customURL": "wss://fixture.example"])
        ] {
            XCTAssertThrowsError(try CovenantNetworkPolicy.requireCurrentReview(initial, current: current,
                accountID: account, selectedAccountID: account))
        }
        XCTAssertThrowsError(try CovenantNetworkPolicy.requireCurrentReview(initial, current: initial,
            accountID: account, selectedAccountID: UUID()))
        XCTAssertThrowsError(try CovenantNetworkPolicy.requireCurrentReview(initial, current: initial,
            accountID: account, selectedAccountID: nil))
    }

    func testLocalSigningAvailabilityRecognizesStoredTestnetSeed() throws {
        let id = UUID()
        defer { try? TestnetSeedStore.remove(for: id) }
        XCTAssertFalse(TestnetSeedStore.isStored(for: id))
        try TestnetSeedStore.save("abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about", for: id)
        XCTAssertTrue(TestnetSeedStore.isStored(for: id), "Stored Testnet accounts must expose local signing")
        try TestnetSeedStore.remove(for: id)
        XCTAssertFalse(TestnetSeedStore.isStored(for: id))
    }

    func testLegacyRecordsDefaultToTheirOriginalVersionsAndRejectInvalidPolicies() throws {
        let vault = ProtectedVault(profileID: UUID(), amount: 1,
            approvedAddresses: ["approved"], recoveryAddress: "recovery", recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1)
        let encoded = try JSONEncoder().encode(vault)
        let legacy = try JSONDecoder().decode(ProtectedVault.self, from: encoded)
        XCTAssertNil(legacy.scriptVersion)
        XCTAssertEqual(legacy.effectiveScriptVersion, 2)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["scriptVersion"] = 3
        let corrected = try JSONDecoder().decode(ProtectedVault.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(corrected.effectiveScriptVersion, 3)
        XCTAssertEqual(corrected.reassociated(to: UUID()).scriptVersion, 3)
        for version in [-1, 0, 1, 5, 259] {
            object["scriptVersion"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(ProtectedVault.self,
                from: JSONSerialization.data(withJSONObject: object)))
        }
        object["scriptVersion"] = 3
        object["recoveryPath"] = ProtectedVault.RecoveryPath.cancelPendingWithdrawal.rawValue
        XCTAssertThrowsError(try JSONDecoder().decode(ProtectedVault.self,
            from: JSONSerialization.data(withJSONObject: object)))

        var time = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now,
            selectedUTXOIDs: [])
        XCTAssertEqual(try JSONDecoder().decode(TimeLockedVaultSetupDraft.self,
            from: JSONEncoder().encode(time)).effectiveScriptVersion, 1)
        time.scriptVersion = 2
        XCTAssertEqual(try JSONDecoder().decode(TimeLockedVaultSetupDraft.self,
            from: JSONEncoder().encode(time)).effectiveScriptVersion, 2)
    }

    func testSetupDraftVersionsPreserveLegacyRulesAndReassociation() throws {
        var legacy = ProtectedVaultSetupDraft(profileID: UUID(), approvedAddressCount: 1,
            approvedAddresses: ["approved"], recoveryAddress: "recovery",
            recoveryPath: .cancelPendingWithdrawal, delayDays: 0, delayHours: 0,
            delayMinutes: 1, selectedUTXOIDs: [])
        let decoded = try JSONDecoder().decode(ProtectedVaultSetupDraft.self,
            from: JSONEncoder().encode(legacy))
        XCTAssertNil(decoded.scriptVersion)
        XCTAssertEqual(decoded.effectiveScriptVersion, 2)
        XCTAssertEqual(decoded.recoveryPath, .cancelPendingWithdrawal)
        legacy.scriptVersion = CovenantCreationPolicy.protectedScriptVersion
        legacy.recoveryPath = .emergencyAnytime
        let corrected = try JSONDecoder().decode(ProtectedVaultSetupDraft.self,
            from: JSONEncoder().encode(legacy.reassociated(to: UUID())))
        XCTAssertEqual(corrected.effectiveScriptVersion, CovenantCreationPolicy.protectedScriptVersion)
        XCTAssertEqual(corrected.recoveryPath, .emergencyAnytime)
        XCTAssertEqual(corrected.delayMinutes, 1)
    }

    func testDiscoveredTimeLockDepositBackupMergesSameOutpointWithDifferentRecordID() async throws {
        let engine = KasSignerEngine()
        let wallet = try await engine.testnetHotWallet(mnemonic:
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
        let profile = WalletProfile(name: "Source",kpub: wallet.wallet.kpub,network: KaspaNetwork.testnet10.rawValue)
        let restoredProfile = WalletProfile(name: "Restored",kpub: wallet.wallet.kpub,network: profile.network)
        let descriptor = try await engine.deriveTimeLockedDestination(profile: profile,receiveIndex: 0,
            destination: wallet.wallet.receiveAddresses[1],locktimeDAA: 10_000,nonceHex: "0303030303030303",scriptVersion: 2)
        let root = FileManager.default.temporaryDirectory.appending(path: "TimeRefill-\(UUID())")
        let sourceSuite = "TimeRefill.Source.\(UUID())", targetSuite = "TimeRefill.Target.\(UUID())"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite)), targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer { sourceDefaults.removePersistentDomain(forName: sourceSuite); targetDefaults.removePersistentDomain(forName: targetSuite); try? FileManager.default.removeItem(at: root) }
        let source = ProtectedVaultStore(defaults: sourceDefaults,protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "a")))
        let target = ProtectedVaultStore(defaults: targetDefaults,protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "b")))
        let draft = TimeLockedVaultSetupDraft(profileID: profile.id,unlockDate: .now,selectedUTXOIDs: [])
        XCTAssertTrue(source.saveTimeLockedSetupDraft(draft))
        XCTAssertTrue(source.recordTimeLockedFunding(id: draft.id,transactionID: String(repeating: "f",count: 64),
            descriptor: descriptor,amountSompi: 100_000_000,covenantID: String(repeating: "c",count: 64),outputIndex: 0))
        XCTAssertTrue(source.recordTimeLockedClaim(id: draft.id,transactionID: String(repeating: "1",count: 64)))
        let template = try XCTUnwrap(source.timeLockedSetupDraft(id: draft.id))
        let output = WalletUTXO(txID: String(repeating: "e",count: 64),index: 1,amount: 50_000_000,
            scriptPublicKey: [0xaa,0x20] + Array(repeating: 7,count: 32) + [0x87],blockDAAScore: 1000,
            covenantID: String(repeating: "d",count: 64))
        XCTAssertEqual(try source.recordDiscoveredTimeLockedDeposits(snapshot: template,outputs: [output]),1)
        let child = try XCTUnwrap(source.timeLockedSetupDrafts(for: profile.id).first { $0.id != draft.id })
        var local = child.reidentified(to: UUID()).reassociated(to: restoredProfile.id); local.name = "Local name"
        XCTAssertTrue(target.saveTimeLockedSetupDraft(local))
        let document = try source.recoveryDocument(for: profile)
        _ = try await target.restoreRecoveryDocument(document,for: restoredProfile,engine: engine)
        _ = try await target.restoreRecoveryDocument(document,for: restoredProfile,engine: engine)
        XCTAssertEqual(target.timeLockedSetupDrafts(for: restoredProfile.id).count,2)
        XCTAssertEqual(target.timeLockedSetupDraft(id: local.id)?.name,"Local name")
        XCTAssertNil(target.timeLockedSetupDraft(id: child.id))
        XCTAssertEqual(target.timeLockedSetupDraft(id: draft.id)?.claimTransactionID,template.claimTransactionID)
    }

    func testActualFundingFeesConvergeAcrossVaultTypesAndKeepSufficientReviewedFees() async throws {
        let engine = KasSignerEngine()
        let wallet = try await engine.testnetHotWallet(mnemonic:
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
        let profile = WalletProfile(name: "Funding fees", kpub: wallet.wallet.kpub,
            network: KaspaNetwork.testnet10.rawValue, receiveAddresses: wallet.wallet.receiveAddresses,
            changeAddresses: wallet.wallet.changeAddresses)
        let protected = try await engine.deriveProtectedVault(profile: profile, receiveIndex: 0,
            approvedAddresses: [profile.receiveAddresses[1]], recoveryAddress: profile.receiveAddresses[2],
            emergencyAnytime: true, delayDAA: 600, scriptVersion: 3)
        let time = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
            destination: profile.receiveAddresses[1], locktimeDAA: 10_000,
            nonceHex: "0303030303030303", scriptVersion: 2)
        let key = protected.ownerPublicKey
        let bytes = stride(from: 0, to: key.count, by: 2).map { UInt8(key.dropFirst($0).prefix(2), radix: 16)! }
        for (address, descriptor) in [(protected.vaultAddress, protected.fundingDescriptorJSON),
                                       (time.vaultAddress, time.fundingDescriptorJSON)] {
            let json = try XCTUnwrap(descriptor)
            for tagged in [false, true] {
                let source = WalletUTXO(txID: String(repeating: "3", count: 64), index: 0,
                    amount: 100_000_000, scriptPublicKey: [0x20] + bytes + [0xac], blockDAAScore: 1,
                    covenantID: tagged ? String(repeating: "4", count: 64) : nil,
                    derivationChain: "receive", derivationIndex: 0)
                for max in [false, true] {
                    func build(_ fee: UInt64) async throws -> String {
                        try await engine.buildProtectedVaultFundingPSKB(profile: profile,
                            selectedInputs: [source], vaultAddress: address,
                            amountSompi: max ? source.amount - fee : 50_000_000,
                            feeSompi: fee, descriptorJSON: json, requireRelayFee: false)
                    }
                    for rate in [100.0, 100.0001, 150.123] {
                        let prepared = try await engine.prepareVaultFundingTransaction(
                            initialFee: 1, rate: rate, build: build)
                        let policy = try await engine.vaultTransactionPolicy(prepared.pskb, rate: rate)
                        XCTAssertGreaterThanOrEqual(prepared.feeSompi, policy.recommendedFee)
                        let summary = try await engine.summarizePSKB(prepared.pskb, network: .testnet10)
                        XCTAssertEqual(summary.feeSompi, prepared.feeSompi)
                        XCTAssertEqual(summary.outputs?.first?.amountSompi,
                            max ? source.amount - prepared.feeSompi : 50_000_000)
                        // A changed/lower quote must not invalidate a sufficient reviewed fee.
                        let retry = try await engine.prepareVaultFundingTransaction(
                            initialFee: prepared.feeSompi, rate: 100, build: build)
                        XCTAssertEqual(retry.feeSompi, prepared.feeSompi)
                        XCTAssertEqual(retry.pskb, prepared.pskb)
                        let exact = try await engine.prepareVaultFundingTransaction(
                            initialFee: prepared.feeSompi, rate: nil, build: build)
                        XCTAssertEqual(exact.feeSompi, prepared.feeSompi)
                    }
                    do {
                        _ = try await engine.prepareVaultFundingTransaction(initialFee: 1, rate: nil, build: build)
                        XCTFail("An insufficient exact custom fee must fail, never be silently raised")
                    } catch { }
                }
            }
        }
    }

    func testNewTestnetFundingUsesVerifiedCorrectedDescriptorsAndRejectsChangedRules() async throws {
        let engine = KasSignerEngine()
        let testWallet = try await engine.testnetHotWallet(mnemonic:
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
        let profile = WalletProfile(name: "Funding test", kpub: testWallet.wallet.kpub,
            network: KaspaNetwork.testnet10.rawValue,
            receiveAddresses: testWallet.wallet.receiveAddresses,
            changeAddresses: testWallet.wallet.changeAddresses)
        let approved = profile.receiveAddresses[1]
        let recovery = profile.receiveAddresses[2]
        let descriptor = try await engine.deriveProtectedVault(profile: profile,
            receiveIndex: 0, approvedAddresses: [approved], recoveryAddress: recovery,
            emergencyAnytime: true, delayDAA: 600,
            scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
        XCTAssertEqual(descriptor.scriptVersion, CovenantCreationPolicy.protectedScriptVersion)
        let key = descriptor.ownerPublicKey
        let keyBytes = stride(from: 0, to: key.count, by: 2).map { offset in
            UInt8(key.dropFirst(offset).prefix(2), radix: 16)!
        }
        let input = WalletUTXO(txID: String(repeating: "3", count: 64), index: 0,
            amount: 100_000_000, scriptPublicKey: [0x20] + keyBytes + [0xac],
            blockDAAScore: 1, covenantID: nil, derivationChain: "receive", derivationIndex: 0)
        func vault(address: String) -> ProtectedVault {
            ProtectedVault(profileID: profile.id, amount: 0.5,
                approvedAddresses: [approved], recoveryAddress: recovery, recoveryPath: .emergencyAnytime,
                delayDays: 0, delayHours: 0, delayMinutes: 1,
                ownerDerivationIndex: descriptor.ownerDerivationIndex, ownerPublicKey: descriptor.ownerPublicKey,
                redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: address,
                scriptVersion: descriptor.scriptVersion)
        }
        let funding = try await engine.buildProtectedVaultFundingPSKB(profile: profile,
            selectedInputs: [input], vault: vault(address: descriptor.vaultAddress),
            amountSompi: 50_000_000, feeSompi: 500_000)
        let summary = try await engine.summarizePSKB(funding, network: .testnet10)
        XCTAssertEqual(summary.outputs?.first?.address, descriptor.vaultAddress)
        XCTAssertEqual(summary.outputs?.first?.amountSompi, 50_000_000)
        XCTAssertEqual(summary.feeSompi, 500_000)
        let policy = try await engine.vaultTransactionPolicy(funding)
        XCTAssertEqual(policy.actualFee, 500_000)
        XCTAssertGreaterThan(policy.minimumRelayFee, 0)
        do {
            _ = try await engine.buildProtectedVaultFundingPSKB(profile: profile,
                selectedInputs: [input], vault: vault(address: descriptor.vaultAddress),
                amountSompi: 50_000_000, feeSompi: 1)
            XCTFail("Funding must reject a fee below relay policy before signing")
        } catch { }
        do {
            _ = try await engine.buildProtectedVaultFundingPSKB(profile: profile,
                selectedInputs: [input], vault: vault(address: approved),
                amountSompi: 50_000_000, feeSompi: 500_000)
            XCTFail("Funding must reject changed saved rules")
        } catch { }
        let time = try await engine.deriveTimeLockedDestination(profile: profile,
            receiveIndex: 0, destination: approved, locktimeDAA: 10_000,
            nonceHex: "0303030303030303", scriptVersion: CovenantCreationPolicy.timeLockedScriptVersion)
        XCTAssertEqual(time.effectiveScriptVersion, CovenantCreationPolicy.timeLockedScriptVersion)
        let timeFunding = try await engine.buildProtectedVaultFundingPSKB(profile: profile,
            selectedInputs: [input], vaultAddress: time.vaultAddress,
            amountSompi: 50_000_000, feeSompi: 500_000,
            descriptorJSON: try XCTUnwrap(time.fundingDescriptorJSON))
        let timeSummary = try await engine.summarizePSKB(timeFunding, network: .testnet10)
        XCTAssertEqual(timeSummary.outputs?.first?.address, time.vaultAddress)
        XCTAssertEqual(timeSummary.outputs?.first?.amountSompi, 50_000_000)
        XCTAssertEqual(timeSummary.feeSompi, 500_000)
        let keyHash = descriptor.scriptHashHex
        let scriptBytes = stride(from: 0, to: keyHash.count, by: 2).map {
            UInt8(keyHash.dropFirst($0).prefix(2), radix: 16)!
        }
        let source = WalletUTXO(txID: String(repeating: "4", count: 64), index: 0,
            amount: 50_000_000, scriptPublicKey: [0xaa, 0x20] + scriptBytes + [0x87],
            blockDAAScore: 1, covenantID: String(repeating: "5", count: 64))
        let saved = vault(address: descriptor.vaultAddress)
        let delayed = try await engine.buildProtectedVaultV2SpendPSKB(utxo: source,
            vault: saved, destination: approved, path: "beginDelay", feeSompi: 500_000)
        try await engine.validateProtectedVaultPendingExits(delayed, vault: saved, destination: approved, network: .testnet10)
        let signedDelay = try await engine.signTestnet10VaultV2PSKB(delayed,
            mnemonic: testWallet.mnemonic, chain: 0, index: 0)
        try await engine.verifyProtectedVaultApprovedSignature(signedDelay)
        let approvedSpend = try await engine.buildProtectedVaultV2SpendPSKB(utxo: source,
            vault: saved, destination: approved, path: "approved", feeSompi: 500_000)
        let signedApproved = try await engine.signTestnet10VaultV2PSKB(approvedSpend,
            mnemonic: testWallet.mnemonic, chain: 0, index: 0)
        try await engine.verifyProtectedVaultApprovedSignature(signedApproved)
        let hardware = try await engine.prepareVaultSigningPSKB(delayed, chain: 0, index: 0, network: .testnet10, signingKpub: profile.kpub)
        let relay = try await engine.relayPSKBToKSPT(hardware)
        XCTAssertEqual(String(relay.dropFirst(8).prefix(2)), "05")
        let signingKey = try await engine.deriveVaultSigningPublicKey(kpub: profile.kpub, chain: 0, index: 0)
        XCTAssertEqual(signingKey, descriptor.ownerPublicKey)
        do {
            _ = try await engine.prepareVaultSigningPSKB(hardware, chain: 0, index: 1, network: .testnet10, signingKpub: profile.kpub)
            XCTFail("A prepared request must not silently change its signer path")
        } catch { }
        let prepared = try await engine.prepareVaultTransaction(rate: 100) { fee in
            try await engine.buildProtectedVaultV2SpendPSKB(utxo: source,
                vault: saved, destination: approved, path: "approved", feeSompi: fee)
        }
        let fallback = try await engine.prepareVaultTransactionWithFeeOption(rate: 1_000_000) { fee in
            try await engine.buildProtectedVaultV2SpendPSKB(utxo: source,
                vault: saved, destination: approved, path: "approved", feeSompi: fee)
        }
        XCTAssertTrue(fallback.requiresLowerFeeConfirmation)
        let noQuote = try await engine.prepareVaultTransactionWithFeeOption(rate: nil) { fee in
            try await engine.buildProtectedVaultV2SpendPSKB(utxo: source,
                vault: saved, destination: approved, path: "approved", feeSompi: fee)
        }
        XCTAssertTrue(noQuote.requiresLowerFeeConfirmation)
        XCTAssertEqual(noQuote.pskb, fallback.pskb)

        let fallbackPolicy = try await engine.vaultTransactionPolicy(fallback.pskb)
        XCTAssertEqual(fallback.feeSompi, fallbackPolicy.minimumRelayFee)
        XCTAssertLessThanOrEqual(fallback.feeSompi, 10_000_000)
        let preparedPolicy = try await engine.vaultTransactionPolicy(prepared.pskb)
        XCTAssertEqual(preparedPolicy.actualFee, prepared.feeSompi)
        XCTAssertGreaterThanOrEqual(prepared.feeSompi, preparedPolicy.minimumRelayFee)
        do {
            _ = try await engine.prepareVaultTransaction(rate: 100, maximumFee: 1) { fee in
                try await engine.buildProtectedVaultV2SpendPSKB(utxo: source,
                    vault: saved, destination: approved, path: "approved", feeSompi: fee)
            }
            XCTFail("Fee calculation must not silently exceed the covenant fee cap")
        } catch { }
    }

    func testHardwareRecoveryPreparationUsesPublicAccountAndRejectsWrongSigner() async throws {
        let engine = KasSignerEngine()
        let owner = try await engine.testnetHotWallet(mnemonic:
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
        let recovery = try await engine.testnetHotWallet(mnemonic:
            "legal winner thank year wave sausage worth useful legal winner thank yellow")
        let profile = WalletProfile(name: "Owner", kpub: owner.wallet.kpub,
            network: KaspaNetwork.testnet10.rawValue)
        let signer = WalletProfile(name: "Recovery", kpub: recovery.wallet.kpub,
            network: KaspaNetwork.testnet10.rawValue)
        XCTAssertFalse(TestnetSeedStore.isStored(for: signer.id))
        let approved = owner.wallet.receiveAddresses[1], destination = recovery.wallet.changeAddresses[3]
        let descriptor = try await engine.deriveProtectedVault(profile: profile, receiveIndex: 0,
            approvedAddresses: [approved], recoveryAddress: destination, emergencyAnytime: true,
            delayDAA: 600, scriptVersion: 3)
        let vault = ProtectedVault(profileID: profile.id, amount: 1,
            approvedAddresses: [approved], recoveryAddress: destination, recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1,
            ownerDerivationIndex: descriptor.ownerDerivationIndex, ownerPublicKey: descriptor.ownerPublicKey,
            redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress, scriptVersion: 3)
        let hash = (0..<32).map { UInt8(descriptor.scriptHashHex.dropFirst($0 * 2).prefix(2), radix: 16)! }
        let source = WalletUTXO(txID: String(repeating: "4", count: 64), index: 0, amount: 100_000_000,
            scriptPublicKey: [0xaa, 0x20] + hash + [0x87], blockDAAScore: 1,
            covenantID: String(repeating: "5", count: 64))
        let unsigned = try await engine.buildProtectedVaultV2SpendPSKB(utxo: source, vault: vault,
            destination: destination, path: "emergency", feeSompi: 500_000)
        let signedRecovery = try await engine.signTestnet10VaultV2PSKB(unsigned,
            mnemonic: recovery.mnemonic, chain: 1, index: 3)
        try await engine.verifyProtectedVaultApprovedSignature(signedRecovery)
        let session = try await VaultHardwareSigningSession.prepare(originalPSKB: unsigned,
            ownerProfileID: profile.id, signingKpub: signer.kpub, chain: 1, index: 3,
            network: .testnet10, engine: engine)
        XCTAssertEqual(session.originalPSKB, unsigned)
        XCTAssertNotEqual(session.review.unsignedPSKB, unsigned)
        XCTAssertEqual(session.review.destination, destination)
        XCTAssertEqual(session.review.profileID, profile.id)
        XCTAssertEqual(session.review.verifiedDigest, SHA256.hash(data: Data(session.review.unsignedPSKB.utf8))
            .map { String(format: "%02x", $0) }.joined())
        let relay = try await engine.relayPSKBToKSPT(session.review.unsignedPSKB)
        XCTAssertEqual(String(relay.dropFirst(8).prefix(2)), "05")
        let frames = try await engine.generateQRFrames(from: relay)
        XCTAssertFalse(frames.isEmpty)
        for (kpub, chain, index, network) in [
            (owner.wallet.kpub, UInt32(1), UInt32(3), KaspaNetwork.testnet10),
            (signer.kpub, UInt32(0), UInt32(3), .testnet10),
            (signer.kpub, UInt32(1), UInt32(4), .testnet10)
        ] {
            do {
                _ = try await VaultHardwareSigningSession.prepare(originalPSKB: unsigned,
                    ownerProfileID: profile.id, signingKpub: kpub, chain: chain, index: index,
                    network: network, engine: engine)
                XCTFail("Wrong account/path/network must not create a signing session")
            } catch {
                if network == .testnet10 {
                    XCTAssertTrue(error.localizedDescription.contains("Selected account or path"), error.localizedDescription)
                }
            }
        }
    }

    func testCorrectedRecoveryDescriptorsSurviveExportImportReloadAndRejectVersionTampering() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "CovenantVersions-\(UUID())")
        let sourceSuite = "CovenantVersions.Source.\(UUID())"
        let targetSuite = "CovenantVersions.Target.\(UUID())"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            targetDefaults.removePersistentDomain(forName: targetSuite)
            try? FileManager.default.removeItem(at: root)
        }
        let engine = KasSignerEngine()
        let testWallet = try await engine.testnetHotWallet(mnemonic:
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
        let sourceProfile = WalletProfile(name: "Source", kpub: testWallet.wallet.kpub,
            network: KaspaNetwork.testnet10.rawValue)
        let targetProfile = WalletProfile(name: "Restored", kpub: sourceProfile.kpub,
            network: sourceProfile.network)
        let approved = testWallet.wallet.receiveAddresses[1]
        let recovery = testWallet.wallet.receiveAddresses[2]
        let descriptor = try await engine.deriveProtectedVault(profile: sourceProfile,
            receiveIndex: 0, approvedAddresses: [approved], recoveryAddress: recovery,
            emergencyAnytime: true, delayDAA: 600, scriptVersion: 3)
        let sourceStorage = ProtectedWalletStorage(directoryURL: root.appending(path: "source"))
        let targetStorage = ProtectedWalletStorage(directoryURL: root.appending(path: "target"))
        let source = ProtectedVaultStore(defaults: sourceDefaults, protectedStorage: sourceStorage)
        let target = ProtectedVaultStore(defaults: targetDefaults, protectedStorage: targetStorage)
        let vault = ProtectedVault(profileID: sourceProfile.id, amount: 1,
            approvedAddresses: [approved], recoveryAddress: recovery, recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1,
            ownerDerivationIndex: descriptor.ownerDerivationIndex, ownerPublicKey: descriptor.ownerPublicKey,
            redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress,
            scriptVersion: descriptor.scriptVersion)
        XCTAssertTrue(source.add(vault))
        let setup = ProtectedVaultSetupDraft(profileID: sourceProfile.id, approvedAddressCount: 1,
            approvedAddresses: [approved], recoveryAddress: recovery, recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1, selectedUTXOIDs: [],
            scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
        let legacySetup = ProtectedVaultSetupDraft(profileID: sourceProfile.id, approvedAddressCount: 1,
            approvedAddresses: [approved], recoveryAddress: recovery, recoveryPath: .cancelPendingWithdrawal,
            delayDays: 0, delayHours: 0, delayMinutes: 1, selectedUTXOIDs: [])
        XCTAssertTrue(source.saveSetupDraft(setup))
        XCTAssertTrue(source.saveSetupDraft(legacySetup))
        let timeDescriptor = try await engine.deriveTimeLockedDestination(profile: sourceProfile,
            receiveIndex: 0, destination: approved, locktimeDAA: 10_000,
            nonceHex: "0303030303030303", scriptVersion: 2)
        let draft = TimeLockedVaultSetupDraft(profileID: sourceProfile.id,
            unlockDate: .now.addingTimeInterval(3600), selectedUTXOIDs: [])
        XCTAssertTrue(source.saveTimeLockedSetupDraft(draft))
        XCTAssertTrue(source.recordTimeLockedFunding(id: draft.id, transactionID: String(repeating: "a", count: 64),
            descriptor: timeDescriptor, amountSompi: 5_000_000,
            covenantID: String(repeating: "b", count: 64), outputIndex: 0))
        let document = try source.recoveryDocument(for: sourceProfile)
        let imported = try await target.restoreRecoveryDocument(document, for: targetProfile, engine: engine)
        XCTAssertEqual(imported.timeLockedVaults, 1)
        XCTAssertEqual(target.vaults.first?.effectiveScriptVersion, 3)
        XCTAssertEqual(target.timeLockedSetupDraft(id: draft.id)?.effectiveScriptVersion, 2)
        XCTAssertEqual(target.vaults.first?.vaultAddress, descriptor.vaultAddress)
        target.rename(id: vault.id, to: "Local protected name")
        target.renameTimeLockedVault(id: draft.id, to: "Local time name")
        let pendingDescriptor = try await engine.deriveProtectedVaultPendingWithRecovery(
            vault: vault, destination: approved)
        XCTAssertTrue(source.recordPendingWithdrawal(id: vault.id, destination: approved,
            pendingAddress: pendingDescriptor.pendingAddress, transactionID: String(repeating: "d", count: 64)))
        XCTAssertTrue(source.recordTimeLockedClaim(id: draft.id, transactionID: String(repeating: "e", count: 64)))
        let updatedDocument = try source.recoveryDocument(for: sourceProfile)
        let updated = try await target.restoreRecoveryDocument(updatedDocument, for: targetProfile, engine: engine)
        XCTAssertEqual(updated.totalImported, 0)
        XCTAssertEqual(updated.updatedRecords, 2)
        XCTAssertEqual(target.vaults.first?.pendingWithdrawals.count, 1)
        XCTAssertEqual(target.vaults.first?.status, .pendingWithdrawal)
        XCTAssertEqual(target.vaults.first?.displayName, "Local protected name")
        XCTAssertEqual(target.timeLockedSetupDraft(id: draft.id)?.name, "Local time name")
        XCTAssertEqual(target.timeLockedSetupDraft(id: draft.id)?.claimTransactionID, String(repeating: "e", count: 64))
        let repeated = try await target.restoreRecoveryDocument(updatedDocument, for: targetProfile, engine: engine)
        XCTAssertEqual(repeated.updatedRecords, 0)
        let stale = try await target.restoreRecoveryDocument(document, for: targetProfile, engine: engine)
        XCTAssertEqual(stale.updatedRecords, 0)
        // A conflict anywhere rejects additions to every collection.
        var conflicting = try XCTUnwrap(JSONSerialization.jsonObject(with: updatedDocument.data) as? [String: Any])
        var timeRecords = try XCTUnwrap(conflicting["timeLockedSetupDrafts"] as? [[String: Any]])
        timeRecords[0]["claimTransactionID"] = String(repeating: "f", count: 64)
        conflicting["timeLockedSetupDrafts"] = timeRecords
        let extra = ProtectedVaultSetupDraft(profileID: sourceProfile.id, approvedAddressCount: 1,
            approvedAddresses: [approved], recoveryAddress: recovery, recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1, selectedUTXOIDs: [], scriptVersion: 3)
        var setups = try XCTUnwrap(conflicting["setupDrafts"] as? [[String: Any]])
        setups.append(try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(extra)) as? [String: Any]))
        conflicting["setupDrafts"] = setups
        do {
            _ = try await target.restoreRecoveryDocument(ProtectedVaultRecoveryDocument(
                data: JSONSerialization.data(withJSONObject: conflicting)), for: targetProfile, engine: engine)
            XCTFail("Conflicting claim must reject the whole import")
        } catch { XCTAssertTrue(error.localizedDescription.contains("conflicts")) }
        XCTAssertNil(target.setupDraft(id: extra.id))
        let reloaded = ProtectedVaultStore(defaults: targetDefaults, protectedStorage: targetStorage)
        XCTAssertEqual(reloaded.vaults.first?.effectiveScriptVersion, 3)
        XCTAssertEqual(reloaded.setupDraft(id: setup.id)?.effectiveScriptVersion, CovenantCreationPolicy.protectedScriptVersion)
        XCTAssertEqual(reloaded.setupDraft(id: setup.id)?.recoveryPath, .emergencyAnytime)
        XCTAssertEqual(reloaded.setupDraft(id: legacySetup.id)?.effectiveScriptVersion, 2)
        XCTAssertEqual(reloaded.setupDraft(id: legacySetup.id)?.recoveryPath, .cancelPendingWithdrawal)
        XCTAssertEqual(reloaded.timeLockedSetupDraft(id: draft.id)?.effectiveScriptVersion, 2)
        XCTAssertEqual(reloaded.vaults.first?.pendingWithdrawals.count, 1)
        XCTAssertEqual(reloaded.timeLockedSetupDraft(id: draft.id)?.step, .spent)
        XCTAssertTrue(reloaded.recordApprovedSpend(id: vault.id, transactionID: String(repeating: "c", count: 64)))
        XCTAssertEqual(reloaded.vaults.first?.effectiveScriptVersion, 3)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        let originalSetupDrafts = try XCTUnwrap(object["setupDrafts"] as? [[String: Any]])
        for version in [3, 99] {
            var drafts = originalSetupDrafts
            let index = try XCTUnwrap(drafts.firstIndex(where: { $0["id"] as? String == legacySetup.id.uuidString }))
            drafts[index]["scriptVersion"] = version
            object["setupDrafts"] = drafts
            do {
                _ = try await target.restoreRecoveryDocument(ProtectedVaultRecoveryDocument(
                    data: JSONSerialization.data(withJSONObject: object)), for: targetProfile, engine: engine)
                XCTFail("Invalid setup policies must be rejected even when the draft is already saved")
            } catch { }
        }
        object["setupDrafts"] = originalSetupDrafts
        var vaults = try XCTUnwrap(object["vaults"] as? [[String: Any]])
        vaults[0]["scriptVersion"] = 2
        object["vaults"] = vaults
        do {
            _ = try await target.restoreRecoveryDocument(ProtectedVaultRecoveryDocument(
                data: JSONSerialization.data(withJSONObject: object)), for: targetProfile, engine: engine)
            XCTFail("A changed contract version must not reinterpret a funded script")
        } catch { }
        object = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        var timeDrafts = try XCTUnwrap(object["timeLockedSetupDrafts"] as? [[String: Any]])
        timeDrafts[0]["scriptVersion"] = 1
        object["timeLockedSetupDrafts"] = timeDrafts
        do {
            _ = try await target.restoreRecoveryDocument(ProtectedVaultRecoveryDocument(
                data: JSONSerialization.data(withJSONObject: object)), for: targetProfile, engine: engine)
            XCTFail("A time-lock version downgrade must be rejected")
        } catch { }
    }
}

@MainActor
final class VaultRefreshCoordinatorTests: XCTestCase {
    private let context = VaultRefreshCoordinator.Context(network: "testnet-10", node: ["nodeURL":"ws://test-a"])

    func testListAndDetailJoinOneRefreshAndCompletedWorkCanRefreshAgain() async throws {
        let coordinator = VaultRefreshCoordinator(), key = VaultRefreshCoordinator.Key.vault(UUID())
        let started = expectation(description: "Started"), joined = expectation(description: "Joined")
        var release: CheckedContinuation<[WalletUTXO], Error>?
        var calls = 0
        let first = Task { try await coordinator.run(key: key, context: context) {
            calls += 1
            return try await withCheckedThrowingContinuation { release = $0; started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 2)
        let second = Task {
            joined.fulfill()
            return try await coordinator.run(key: key, context: context) { calls += 1; return [] }
        }
        await fulfillment(of: [joined], timeout: 2)
        await Task.yield()
        XCTAssertEqual(calls, 1)
        release?.resume(returning: [])
        _ = try await first.value; _ = try await second.value
        _ = try await coordinator.run(key: key, context: context) { calls += 1; return [] }
        XCTAssertEqual(calls, 2)
    }

    func testClosingListDoesNotCancelSharedVaultCheck() async throws {
        let coordinator = VaultRefreshCoordinator(), key = VaultRefreshCoordinator.Key.timeLocked(UUID())
        let started = expectation(description: "Started")
        var release: CheckedContinuation<[WalletUTXO], Error>?
        var calls = 0
        let list = Task { try await coordinator.run(key: key, context: context) {
            calls += 1
            return try await withCheckedThrowingContinuation { release = $0; started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 2)
        list.cancel()
        let joining = expectation(description: "Detail joined")
        let detail = Task { joining.fulfill(); return try await coordinator.run(key: key, context: context) { calls += 1; return [] } }
        await fulfillment(of: [joining], timeout: 2)
        release?.resume(returning: [])
        _ = try await detail.value; _ = try await list.value
        XCTAssertEqual(calls, 1)
    }

    func testNodeSwitchSupersedesOldWorkWithoutRemovingReplacement() async throws {
        let coordinator = VaultRefreshCoordinator(), key = VaultRefreshCoordinator.Key.vault(UUID())
        let started = expectation(description: "Old started"), replacementStarted = expectation(description: "New started")
        var oldRelease: CheckedContinuation<[WalletUTXO], Error>?
        var newRelease: CheckedContinuation<[WalletUTXO], Error>?
        var newCalls = 0
        let old = Task { try await coordinator.run(key: key, context: context) {
            try await withCheckedThrowingContinuation { oldRelease = $0; started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 2)
        let replacementContext = VaultRefreshCoordinator.Context(network: "testnet-10", node: ["nodeURL":"ws://test-b"])
        let replacement = Task { try await coordinator.run(key: key, context: replacementContext) {
            newCalls += 1
            return try await withCheckedThrowingContinuation { newRelease = $0; replacementStarted.fulfill() }
        } }
        await fulfillment(of: [replacementStarted], timeout: 2)
        oldRelease?.resume(returning: [])
        do { _ = try await old.value; XCTFail("Old node result must be cancelled") } catch { XCTAssertTrue(error is CancellationError) }
        let joining = expectation(description: "Replacement joined")
        let joined = Task { joining.fulfill(); return try await coordinator.run(key: key, context: replacementContext) { newCalls += 1; return [] } }
        await fulfillment(of: [joining], timeout: 2)
        newRelease?.resume(returning: [])
        _ = try await replacement.value; _ = try await joined.value
        XCTAssertEqual(newCalls, 1)
    }

    func testFailureDoesNotPreventRetryOrOtherVaultRefresh() async throws {
        let coordinator = VaultRefreshCoordinator(), id = UUID()
        do {
            _ = try await coordinator.run(key: .vault(id), context: context) { throw CancellationError() }
            XCTFail("Failure must propagate")
        } catch { XCTAssertTrue(error is CancellationError) }
        _ = try await coordinator.run(key: .vault(id), context: context) { [] }
        _ = try await coordinator.run(key: .timeLocked(id), context: context) { [] }
    }
}

final class StandardSendFeeTests: XCTestCase {
    @MainActor
    func testActualRuntimeBuildsPassFeeGateForEveryOrdinarySendMode() async throws {
        let engine = KasSignerEngine()
        let wallet = try await engine.testnetHotWallet(mnemonic:
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about")
        let profile = WalletProfile(name: "Fee regression", kpub: wallet.wallet.kpub,
            network: KaspaNetwork.testnet10.rawValue, receiveAddresses: wallet.wallet.receiveAddresses,
            changeAddresses: wallet.wallet.changeAddresses)
        let key = try await engine.deriveVaultSigningPublicKey(kpub: profile.kpub, chain: 0, index: 0)
        let keyBytes = stride(from: 0, to: key.count, by: 2).map { UInt8(key.dropFirst($0).prefix(2), radix: 16)! }
        for tagged in [false,true] {
            let source = WalletUTXO(txID: String(repeating: "3", count: 64), index: 0, amount: 1_000_000_000,
                scriptPublicKey: [0x20] + keyBytes + [0xac], blockDAAScore: 1,
                covenantID: tagged ? String(repeating: "a", count: 64) : nil,
                derivationChain: "receive", derivationIndex: 0)
            for rate in [1.0,10.0,100.0001,150.123] {
                for (mode,max,count) in [(SendTransactionType.standard,false,0),(.standard,true,0),(.privacyFocused,false,3),(.decoy,false,4)] {
                    var changes = (0..<count).map { PlannedChangeOutput(addressIndex: $0,
                        address: profile.changeAddresses[$0],
                        amountSompi: mode == .decoy ? [200_000_000,150_000_000,170_000_000,280_000_000][$0] : 200_000_000) }
                    let recipients = [SendDraftRecipient(address: profile.receiveAddresses[1], amountSompi: 200_000_000)]
                    func draft(_ fee: UInt64) throws -> SendDraft {
                        try SendDraft(profile: profile, transactionType: mode, selectedUTXOs: [source],
                            recipients: recipients, feeSompi: fee, feeRateSompiPerGram: rate,
                            usesExactFee: false, sendMax: max, changeOutputs: changes)
                    }
                    var fee: UInt64 = 1
                    if count > 0 {
                        let plan = try await engine.planChangeOutputs(from: draft(fee))
                        fee = plan.feeSompi
                        changes = zip(changes,plan.amountsSompi).map {
                            PlannedChangeOutput(addressIndex: $0.0.addressIndex, address: $0.0.address, amountSompi: $0.1)
                        }
                    }
                    let wire = try await engine.buildUnsignedPSKB(from: draft(fee))
                    let summary = try await engine.summarizePSKB(wire, network: .testnet10)
                    XCTAssertEqual(summary.inputs?.first?.covenantID, source.covenantID)
                    let required = try XCTUnwrap(StandardSendFee.requiredFee(summary: summary, rate: rate))
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(summary.feeSompi), required,
                        "\(mode) max=\(max) tagged=\(tagged) rate=\(rate)")
                }
            }
        }
    }

    func testFractionalNodeQuoteAcceptsTheRuntimeRoundedFee() throws {
        let summary = PSKTSummary(totalInputSompi: 100_000_000, totalOutputSompi: 99_837_600,
            feeSompi: 162_400, inputCount: 1, outputCount: 1,
            inputs: [PSKTSummaryInput(txID: "test", index: 0, amountSompi: 100_000_000,
                scriptHex: String(repeating: "00", count: 34))],
            outputs: [PSKTSummaryOutput(address: "test", amountSompi: 99_837_600,
                scriptHex: String(repeating: "00", count: 34))])
        XCTAssertEqual(StandardSendFee.requiredFee(summary: summary, rate: 100.0001), 162_400)
    }

    func testRelativeDelayUsesExactInputDAABoundaryAndRejectsOverflow() {
        XCTAssertFalse(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1_599, blockDAA: 1_000, delayDAA: 600))
        XCTAssertTrue(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1_600, blockDAA: 1_000, delayDAA: 600))
        XCTAssertTrue(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1_601, blockDAA: 1_000, delayDAA: 600))
        XCTAssertFalse(CovenantDAAMaturity.pendingIsSpendable(currentDAA: .max, blockDAA: .max, delayDAA: 600))
        XCTAssertFalse(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1_600, blockDAA: 0, delayDAA: 600))
    }

    func testTimeLockMaturityUsesStrictConsensusBoundary() {
        XCTAssertFalse(CovenantDAAMaturity.timeLockIsSpendable(currentDAA: 999, locktimeDAA: 1_000))
        XCTAssertFalse(CovenantDAAMaturity.timeLockIsSpendable(currentDAA: 1_000, locktimeDAA: 1_000))
        XCTAssertTrue(CovenantDAAMaturity.timeLockIsSpendable(currentDAA: 1_001, locktimeDAA: 1_000))
        XCTAssertFalse(CovenantDAAMaturity.timeLockIsSpendable(currentDAA: .max, locktimeDAA: .max))
    }

    func testNormalSendPreservesAndValidatesTaggedInputMetadata() throws {
        func input(_ id: String?) -> WalletUTXO {
            WalletUTXO(txID: String(repeating: "a", count: 64), index: 0, amount: 100_000_000,
                scriptPublicKey: [0x20] + Array(repeating: 1, count: 32) + [0xac],
                blockDAAScore: 123, covenantID: id, derivationChain: "receive", derivationIndex: 0)
        }
        let draft = try SendDraftInput(utxo: input(String(repeating: "B", count: 64)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        XCTAssertEqual(object["covenant_id"] as? String, String(repeating: "b", count: 64))
        XCTAssertNil(try SendDraftInput(utxo: input(nil)).covenantID)
        XCTAssertThrowsError(try SendDraftInput(utxo: input("bad")))
    }

    func testFeeScalesWithOneThroughEightInputsAndActualOutputCount() throws {
        for inputs in 1...8 {
            for outputs in [1, 2, 3, 5, 8] {
                let mass = 94 + 1_118 * inputs + 412 * outputs
                XCTAssertEqual(StandardSendFee.estimate(inputCount: inputs,
                    outputScriptLengths: Array(repeating: 34, count: outputs), rate: 100), UInt64(mass * 100))
            }
        }
        // Exact node rejection from the two-input Send Max regression.
        XCTAssertEqual(StandardSendFee.estimate(inputCount: 2, outputScriptLengths: [34], rate: 100), 274_200)
        XCTAssertEqual(StandardSendFee.estimate(inputCount: 2, outputScriptLengths: [35], rate: 100), 275_300)
    }

    func testRelayFloorRateChangesAndInvalidQuotes() {
        XCTAssertEqual(StandardSendFee.estimate(inputCount: 2, outputScriptLengths: [34], rate: 0), 274_200)
        XCTAssertEqual(StandardSendFee.estimate(inputCount: 2, outputScriptLengths: [34], rate: 150), 411_300)
        XCTAssertNil(StandardSendFee.estimate(inputCount: 0, outputScriptLengths: [34], rate: 100))
        XCTAssertNil(StandardSendFee.estimate(inputCount: 2, outputScriptLengths: [34], rate: .nan))
    }

    func testDecodedTransactionIncludesStorageMassAndFeeErrorIsConcise() throws {
        let summary = PSKTSummary(totalInputSompi: 200_000_000, totalOutputSompi: 100_000,
            feeSompi: 199_900_000, inputCount: 2, outputCount: 1,
            inputs: (0..<2).map { PSKTSummaryInput(txID: "tx\($0)", index: 0,
                amountSompi: 100_000_000, scriptHex: String(repeating: "00", count: 34)) },
            outputs: [PSKTSummaryOutput(address: "destination", amountSompi: 100_000,
                scriptHex: String(repeating: "00", count: 34))])
        XCTAssertEqual(StandardSendFee.requiredFee(summary: summary, rate: 100), 998_000_000)
        XCTAssertEqual(StandardSendFee.errorMessage("Node rejected: transaction has 230000 fees which is under the required amount of 274200 for compute mass 2742"),
            "Fee too low. Required: 274200 sompi. Go back to update the transaction.")
    }
}

@MainActor
private final class IsolatedWalletStoreFixture {
    let rootURL: URL
    let suiteName: String
    let defaults: UserDefaults
    let storage: ProtectedWalletStorage
    let store: WalletStore

    init() throws {
        rootURL = FileManager.default.temporaryDirectory
            .appending(path: "KasSignerWalletTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        suiteName = "KasSignerWalletTest.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        storage = ProtectedWalletStorage(directoryURL: rootURL)
        store = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: rootURL.appending(
                path: "history",
                directoryHint: .isDirectory
            ),
            removeTestnetSeed: { _ in }
        )
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: rootURL)
    }
}

final class IsolatedWalletStoreFixtureTests: XCTestCase {
    @MainActor
    func testFixtureWritesOnlyToItsTemporaryStorage() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }

        XCTAssertNotEqual(
            fixture.storage.directoryURL,
            ProtectedWalletStorage.shared.directoryURL
        )
        XCTAssertNotEqual(fixture.suiteName, Bundle.main.bundleIdentifier)

        XCTAssertTrue(fixture.store.add(WalletProfile(
            name: "Isolated Fixture Test",
            kpub: "kpub-isolated-fixture-test"
        )))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.rootURL.appending(path: "wallet-state.json").path
        ))
    }
}

final class Testnet10AddressActivityClientTests: XCTestCase {
    func testBatchRequestsUseTestnet10EndpointAndChunkAt250Addresses() throws {
        let addresses = (0..<251).map { "kaspatest:address-\($0)" }
        let requests = try Testnet10AddressActivityClient.requests(for: addresses)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST"])
        XCTAssertEqual(requests.compactMap(\.url?.host), [
            "api-tn10.kaspa.org",
            "api-tn10.kaspa.org"
        ])
        XCTAssertEqual(requests.compactMap(\.url?.path), [
            "/addresses/active",
            "/addresses/active"
        ])
        let payloads = try requests.compactMap(\.httpBody).map {
            try JSONDecoder().decode(TestnetAddressActivityRequestBody.self, from: $0)
        }
        XCTAssertEqual(payloads.map { $0.addresses.count }, [250, 1])
        XCTAssertEqual(payloads[0].addresses, Array(addresses.prefix(250)))
        XCTAssertEqual(payloads[1].addresses, [addresses[250]])
    }

    func testEmptyAddressListProducesNoRequests() throws {
        XCTAssertTrue(try Testnet10AddressActivityClient.requests(for: []).isEmpty)
    }

    func testResponseParserReturnsActiveAddressesCaseInsensitively() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            ["address": "KASPATEST:USED", "active": true],
            ["address": "kaspatest:fresh", "active": false]
        ])

        XCTAssertEqual(
            try Testnet10AddressActivityClient.activeAddresses(from: data),
            ["kaspatest:used"]
        )
    }

    func testNonSuccessResponseThrows() throws {
        let response = HTTPURLResponse(
            url: URL(string: "https://api-tn10.kaspa.org/addresses/active")!,
            statusCode: 503,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!

        XCTAssertThrowsError(try Testnet10AddressActivityClient.validate(response))
    }
}

private struct TestnetAddressActivityRequestBody: Decodable {
    let addresses: [String]
}

final class ProtectedVaultFundingPlanTests: XCTestCase {
    private let profileID = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!

    func testSendMaxSetupCanChooseFeeAfterPolicyPreparation() throws {
        // Rules are prepared before fee selection. The funding plan must derive
        // the real deposit from selected inputs, never from the nominal amount.
        let draft = ProtectedVault(profileID: profileID, amount: 2,
            usesSendMaxFunding: true, approvedAddresses: ["kaspa:test"],
            delayDays: 1, delayHours: 0, delayMinutes: 0)
        let inputs = [utxo(amount: 200_000_000)]
        let normal = try ProtectedVaultFundingPlan(vault: draft, inputs: inputs, feeSompi: 230_000)
        let custom = try ProtectedVaultFundingPlan(vault: draft, inputs: inputs, feeSompi: 500_000)
        XCTAssertEqual(normal.depositSompi, 199_770_000)
        XCTAssertEqual(custom.depositSompi, 199_500_000)
        XCTAssertEqual(normal.changeSompi, 0)
        XCTAssertEqual(custom.changeSompi, 0)
        XCTAssertThrowsError(try ProtectedVaultFundingPlan(vault: draft, inputs: inputs, feeSompi: 200_000_000))
    }

    func testApprovedAddressListPersistsAndLegacyDraftsRemainReadable() throws {
        let original = ProtectedVault(
            profileID: profileID,
            amount: 1,
            approvedAddresses: ["kaspa:first", "kaspa:second"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0
        )
        let encoded = try JSONEncoder().encode(original)
        XCTAssertEqual(try JSONDecoder().decode(ProtectedVault.self, from: encoded).approvedAddresses,
                       ["kaspa:first", "kaspa:second"])

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "approvedAddresses")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertEqual(try JSONDecoder().decode(ProtectedVault.self, from: legacyData).approvedAddresses,
                       ["kaspa:first"])
    }

    func testFundingSelectionSessionClearsOnlyOnceForSameProfile() {
        var session = ProtectedVaultFundingSelectionSession()

        XCTAssertTrue(session.begin(profileID: profileID))
        XCTAssertFalse(session.begin(profileID: profileID))
        XCTAssertTrue(session.begin(profileID: UUID()))
    }

    func testVaultStageKeepsCovenantOutputSpendableBesideUnsupportedDeposit() {
        let original = WalletUTXO(
            txID: String(repeating: "a", count: 64),
            index: 0,
            amount: 250_000_000,
            scriptPublicKey: [0],
            blockDAAScore: 42,
            covenantID: String(repeating: "b", count: 64)
        )
        let unsupportedDeposit = WalletUTXO(
            txID: String(repeating: "c", count: 64),
            index: 1,
            amount: 10_000_000,
            scriptPublicKey: [0],
            blockDAAScore: 43,
            covenantID: nil
        )

        let outputs = ProtectedVaultStageOutput.classify([original, unsupportedDeposit])
        let spendable = outputs.filter { $0.canCoverFee(1_000_000) }
        let unsupported = outputs.filter { !$0.isCovenantTagged }

        XCTAssertEqual(outputs.count, 2)
        XCTAssertEqual(spendable.map(\.id), [original.id.lowercased()])
        XCTAssertEqual(spendable.first?.utxo, original)
        XCTAssertEqual(unsupported.map(\.id), [unsupportedDeposit.id.lowercased()])
        XCTAssertFalse(unsupported.first?.canCoverFee(1_000_000) ?? true)
    }

    func testMultipleInputsProduceRequestedFeeAndWalletChange() throws {
        let plan = try ProtectedVaultFundingPlan(
            vault: vault(amount: Decimal(string: "1.25")!),
            inputs: [
                utxo(amount: 100_000_000, index: 0),
                utxo(amount: 50_000_000, index: 1)
            ],
            feeSompi: 1_000
        )

        XCTAssertEqual(plan.depositSompi, 125_000_000)
        XCTAssertEqual(plan.feeSompi, 1_000)
        XCTAssertEqual(plan.inputTotalSompi, 150_000_000)
        XCTAssertEqual(plan.changeSompi, 24_999_000)
    }

    func testCustomFeeMustFitSelectedInputs() {
        XCTAssertThrowsError(
            try ProtectedVaultFundingPlan(
                vault: vault(amount: 1),
                inputs: [utxo(amount: 100_000_500)],
                feeSompi: 1_000
            )
        ) { error in
            XCTAssertEqual(error as? ProtectedVaultFundingPlanError, .insufficientInput)
        }
    }

    func testZeroFeeIsRejected() {
        XCTAssertThrowsError(
            try ProtectedVaultFundingPlan(
                vault: vault(amount: 1),
                inputs: [utxo(amount: 200_000_000)],
                feeSompi: 0
            )
        ) { error in
            XCTAssertEqual(error as? ProtectedVaultFundingPlanError, .invalidFee)
        }
    }

    func testSubSompiDepositIsRejected() {
        XCTAssertThrowsError(
            try ProtectedVaultFundingPlan(
                vault: vault(amount: Decimal(string: "1.000000001")!),
                inputs: [utxo(amount: 200_000_000)],
                feeSompi: 1_000
            )
        ) { error in
            XCTAssertEqual(error as? ProtectedVaultFundingPlanError, .invalidDepositAmount)
        }
    }

    func testFundingSummaryVerifiesExactInputsDepositChangeAndFee() throws {
        let inputs = [
            utxo(amount: 100_000_000, index: 0),
            utxo(amount: 50_000_000, index: 1)
        ]
        let plan = try ProtectedVaultFundingPlan(
            vault: vault(amount: Decimal(string: "1.25")!),
            inputs: inputs,
            feeSompi: 1_000
        )

        let verified = try ProtectedVaultFundingVerifier.verify(
            summary: summary(
                inputs: inputs,
                outputs: [
                    ("kaspa:vault", 125_000_000),
                    ("kaspa:change", 24_999_000)
                ],
                fee: 1_000
            ),
            plan: plan,
            vaultAddress: "kaspa:vault",
            expectedChangeAddress: "kaspa:change",
            requiresExactFee: true
        )

        XCTAssertEqual(verified.depositSompi, 125_000_000)
        XCTAssertEqual(verified.feeSompi, 1_000)
        XCTAssertEqual(verified.changeSompi, 24_999_000)
        XCTAssertEqual(verified.inputCount, 2)
    }

    func testFundingSummaryRejectsUnknownOutput() throws {
        let inputs = [utxo(amount: 150_000_000)]
        let plan = try ProtectedVaultFundingPlan(
            vault: vault(amount: 1),
            inputs: inputs,
            feeSompi: 1_000
        )

        XCTAssertThrowsError(
            try ProtectedVaultFundingVerifier.verify(
                summary: summary(
                    inputs: inputs,
                    outputs: [
                        ("kaspa:vault", 100_000_000),
                        ("kaspa:attacker", 49_999_000)
                    ],
                    fee: 1_000
                ),
                plan: plan,
                vaultAddress: "kaspa:vault",
                expectedChangeAddress: "kaspa:change",
                requiresExactFee: true
            )
        ) { error in
            XCTAssertEqual(
                error as? ProtectedVaultFundingVerificationError,
                .unknownOutput
            )
        }
    }

    func testFundingSummaryRejectsDifferentSelectedOutpoint() throws {
        let inputs = [utxo(amount: 150_000_000)]
        let plan = try ProtectedVaultFundingPlan(
            vault: vault(amount: 1),
            inputs: inputs,
            feeSompi: 1_000
        )
        let differentInput = WalletUTXO(
            txID: String(repeating: "b", count: 64),
            index: 0,
            amount: 150_000_000,
            scriptPublicKey: [0],
            blockDAAScore: 42,
            covenantID: nil
        )

        XCTAssertThrowsError(
            try ProtectedVaultFundingVerifier.verify(
                summary: summary(
                    inputs: [differentInput],
                    outputs: [
                        ("kaspa:vault", 100_000_000),
                        ("kaspa:change", 49_999_000)
                    ],
                    fee: 1_000,
                    totalInput: 150_000_000
                ),
                plan: plan,
                vaultAddress: "kaspa:vault",
                expectedChangeAddress: "kaspa:change",
                requiresExactFee: true
            )
        ) { error in
            XCTAssertEqual(
                error as? ProtectedVaultFundingVerificationError,
                .inputOutpointMismatch
            )
        }
    }

    func testSignedFundingRequiresUnchangedTransactionAndAllSignatures() throws {
        let input = utxo(amount: 150_000_000)
        let unsigned = signedSummary(input: input, signatureCount: 0, ready: false)
        let signed = signedSummary(input: input, signatureCount: 1, ready: true)

        XCTAssertNoThrow(
            try SignedProtectedVaultFundingVerifier.verify(
                unsigned: unsigned,
                signed: signed
            )
        )
    }

    func testSignedFundingRejectsMissingSignature() {
        let input = utxo(amount: 150_000_000)
        let unsigned = signedSummary(input: input, signatureCount: 0, ready: false)

        XCTAssertThrowsError(
            try SignedProtectedVaultFundingVerifier.verify(
                unsigned: unsigned,
                signed: unsigned
            )
        ) { error in
            XCTAssertEqual(
                error as? SignedProtectedVaultFundingVerificationError,
                .missingSignatures
            )
        }
    }

    func testSignedFundingRejectsChangedOutput() {
        let input = utxo(amount: 150_000_000)
        let unsigned = signedSummary(input: input, signatureCount: 0, ready: false)
        var changed = signedSummary(input: input, signatureCount: 1, ready: true)
        changed = PSKTSummary(
            totalInputSompi: changed.totalInputSompi,
            totalOutputSompi: 149_998_999,
            feeSompi: 1_001,
            inputCount: changed.inputCount,
            outputCount: changed.outputCount,
            inputs: changed.inputs,
            outputs: [PSKTSummaryOutput(
                address: "kaspa:vault",
                amountSompi: 149_998_999,
                scriptHex: "bb"
            )],
            finalizeReady: true
        )

        XCTAssertThrowsError(
            try SignedProtectedVaultFundingVerifier.verify(
                unsigned: unsigned,
                signed: changed
            )
        ) { error in
            XCTAssertEqual(
                error as? SignedProtectedVaultFundingVerificationError,
                .transactionChanged
            )
        }
    }

    private func vault(amount: Decimal) -> ProtectedVault {
        ProtectedVault(
            profileID: profileID,
            amount: amount,
            approvedAddresses: ["kaspa:test"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            covenantIDs: []
        )
    }

    private func utxo(amount: UInt64, index: UInt32 = 0) -> WalletUTXO {
        WalletUTXO(
            txID: String(repeating: "a", count: 64),
            index: index,
            amount: amount,
            scriptPublicKey: [0],
            blockDAAScore: 42,
            covenantID: nil
        )
    }

    private func summary(
        inputs: [WalletUTXO],
        outputs: [(String, UInt64)],
        fee: UInt64,
        totalInput: UInt64? = nil
    ) -> PSKTSummary {
        let inputTotal = totalInput ?? inputs.reduce(0) { $0 + $1.amount }
        let outputTotal = outputs.reduce(0) { $0 + $1.1 }
        return PSKTSummary(
            totalInputSompi: inputTotal,
            totalOutputSompi: outputTotal,
            feeSompi: fee,
            inputCount: inputs.count,
            outputCount: outputs.count,
            inputs: inputs.map {
                PSKTSummaryInput(txID: $0.txID, index: $0.index)
            },
            outputs: outputs.map {
                PSKTSummaryOutput(
                    address: $0.0,
                    amountSompi: $0.1,
                    covenantAuthorizingInput: $0.0 == "kaspa:vault" ? 0 : nil,
                    covenantID: $0.0 == "kaspa:vault"
                        ? String(repeating: "c", count: 64)
                        : nil
                )
            },
            transactionVersion: 1
        )
    }

    private func signedSummary(
        input: WalletUTXO,
        signatureCount: Int,
        ready: Bool
    ) -> PSKTSummary {
        PSKTSummary(
            totalInputSompi: input.amount,
            totalOutputSompi: 149_999_000,
            feeSompi: 1_000,
            inputCount: 1,
            outputCount: 1,
            inputs: [PSKTSummaryInput(
                txID: input.txID,
                index: input.index,
                amountSompi: input.amount,
                scriptHex: "aa",
                signaturesPresent: signatureCount
            )],
            outputs: [PSKTSummaryOutput(
                address: "kaspa:vault",
                amountSompi: 149_999_000,
                scriptHex: "bb"
            )],
            finalizeReady: ready
        )
    }
}

@MainActor
final class ProtectedVaultRecoveryPersistenceTests: XCTestCase {
    func testTimeLockedRecoveryMergePreservesLocalChoicesAndRejectsConflicts() throws {
        var current = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now,
            selectedUTXOIDs: [], destination: "kaspatest:destination")
        current.name = "Local name"
        current.archivedAt = Date(timeIntervalSince1970: 1234)
        current.scriptVersion = 2
        var funded = current
        funded.name = "Backup name"
        funded.archivedAt = nil
        funded.fundingTransactionID = String(repeating: "a", count: 64)
        funded.fundingOutputIndex = 3
        funded.claimTransactionID = String(repeating: "b", count: 64)
        funded.step = .spent
        let merged = try VaultRecoveryMerge.timeLocked(current, funded)
        XCTAssertEqual(merged.name, current.name)
        XCTAssertEqual(merged.archivedAt, current.archivedAt)
        XCTAssertEqual(merged.fundingOutputIndex, 3)
        XCTAssertEqual(merged.step, .spent)
        XCTAssertEqual(try VaultRecoveryMerge.timeLocked(merged, current), merged)
        var bad = funded
        bad.fundingTransactionID = String(repeating: "c", count: 64)
        XCTAssertThrowsError(try VaultRecoveryMerge.timeLocked(merged, bad))
        bad = funded
        bad.destination = "kaspatest:other"
        XCTAssertThrowsError(try VaultRecoveryMerge.timeLocked(merged, bad))
        bad = funded
        bad.scriptVersion = 1
        XCTAssertThrowsError(try VaultRecoveryMerge.timeLocked(merged, bad))
    }

    func testPendingRecoveryMergeRetainsCompletionAndRejectsDifferentTransactions() throws {
        let id = UUID()
        let pending = ProtectedVault.PendingWithdrawal(id: id, destinationAddress: "kaspatest:destination",
            pendingAddress: "kaspatest:pending", transactionID: String(repeating: "a", count: 64))
        let complete = ProtectedVault.PendingWithdrawal(id: id, destinationAddress: pending.destinationAddress,
            pendingAddress: pending.pendingAddress, transactionID: pending.transactionID,
            completionTransactionID: String(repeating: "b", count: 64), completionOutcome: .recovery,
            completedAt: Date(timeIntervalSince1970: 1234))
        let merged = try VaultRecoveryMerge.pending(pending, complete)
        XCTAssertEqual(merged.completionTransactionID, complete.completionTransactionID)
        XCTAssertEqual(merged.completedAt, complete.completedAt)
        XCTAssertEqual(try VaultRecoveryMerge.pending(merged, pending), merged)
        let conflict = ProtectedVault.PendingWithdrawal(id: id, destinationAddress: pending.destinationAddress,
            pendingAddress: pending.pendingAddress, transactionID: String(repeating: "c", count: 64))
        XCTAssertThrowsError(try VaultRecoveryMerge.pending(merged, conflict))
        let hint = ProtectedVault.PendingWithdrawal(destinationAddress: pending.destinationAddress,
            pendingAddress: pending.pendingAddress, transactionID: "")
        XCTAssertEqual(try VaultRecoveryMerge.pending(merged, hint), merged)
    }

    func testRecoveryExportAndImportPreserveVaultSnapshotFieldsAndDeduplicate() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultRecoveryRoundTrip-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sourceSuite = "VaultRecoveryRoundTrip.Source.\(UUID().uuidString)"
        let destinationSuite = "VaultRecoveryRoundTrip.Destination.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        let destinationDefaults = try XCTUnwrap(UserDefaults(suiteName: destinationSuite))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            destinationDefaults.removePersistentDomain(forName: destinationSuite)
            try? FileManager.default.removeItem(at: root)
        }

        let sourceProfile = WalletProfile(name: "Source", kpub: "round-trip-same-wallet",
                                          network: KaspaNetwork.testnet10.rawValue)
        let restoredProfile = WalletProfile(name: "Restored", kpub: "round-trip-same-wallet",
                                            network: KaspaNetwork.testnet10.rawValue)
        let sourceStore = ProtectedVaultStore(
            defaults: sourceDefaults,
            protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "source", directoryHint: .isDirectory))
        )
        let destinationStore = ProtectedVaultStore(
            defaults: destinationDefaults,
            protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "destination", directoryHint: .isDirectory))
        )
        let createdAt = Date(timeIntervalSince1970: 1_800_000_100)
        let fundedAt = Date(timeIntervalSince1970: 1_800_000_200)
        let archivedAt = Date(timeIntervalSince1970: 1_800_000_300)
        let protectedVault = ProtectedVault(
            profileID: sourceProfile.id,
            name: "Archived Protected",
            amount: 42,
            approvedAddresses: ["kaspatest:destination"],
            recoveryAddress: "kaspatest:recovery",
            recoveryPath: .emergencyAnytime,
            delayDays: 2,
            delayHours: 3,
            delayMinutes: 4,
            createdAt: createdAt,
            status: .spent,
            fundingTransactionID: String(repeating: "a", count: 64),
            approvedWithdrawalTransactionID: String(repeating: "b", count: 64),
            fundedAt: fundedAt,
            lockedSompi: 0,
            fundingOutpoints: ["funding-outpoint"],
            covenantIDs: ["covenant-id"],
            archivedAt: archivedAt
        )
        let timeLockedVault = TimeLockedVaultSetupDraft(
            profileID: sourceProfile.id,
            createdAt: createdAt,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: ["selected-outpoint"],
            destination: "kaspatest:timelock-destination",
            amountText: "9.5",
            changeAddressIndex: 7,
            usesCustomFee: true,
            customFeeText: "0.02",
            archivedAt: archivedAt,
            step: .fundingDetails
        )
        var namedTimeLockedVault = timeLockedVault
        namedTimeLockedVault.name = "Archived Time-Locked"
        XCTAssertTrue(sourceStore.add(protectedVault))
        XCTAssertTrue(sourceStore.saveTimeLockedSetupDraft(namedTimeLockedVault))

        let document = try sourceStore.recoveryDocument(for: sourceProfile)
        let backup = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        let decoder = JSONDecoder()
        let exportedProtectedVaults = try decoder.decode(
            [ProtectedVault].self,
            from: JSONSerialization.data(withJSONObject: try XCTUnwrap(backup["vaults"] as? [[String: Any]]))
        )
        let exportedTimeLockedVaults = try decoder.decode(
            [TimeLockedVaultSetupDraft].self,
            from: JSONSerialization.data(withJSONObject: try XCTUnwrap(backup["timeLockedSetupDrafts"] as? [[String: Any]]))
        )
        XCTAssertEqual(exportedProtectedVaults, [protectedVault])
        XCTAssertEqual(exportedTimeLockedVaults, [namedTimeLockedVault])
        let reassociatedProtectedVault = protectedVault.reassociated(to: restoredProfile.id)
        XCTAssertEqual(reassociatedProtectedVault.profileID, restoredProfile.id)
        XCTAssertEqual(reassociatedProtectedVault.name, protectedVault.name)
        XCTAssertEqual(reassociatedProtectedVault.archivedAt, archivedAt)
        XCTAssertEqual(reassociatedProtectedVault.fundingTransactionID, protectedVault.fundingTransactionID)
        XCTAssertEqual(reassociatedProtectedVault.approvedWithdrawalTransactionID,
                       protectedVault.approvedWithdrawalTransactionID)
        XCTAssertEqual(reassociatedProtectedVault.createdAt, createdAt)
        XCTAssertEqual(reassociatedProtectedVault.fundedAt, fundedAt)

        var timeLockedOnlyBackup = backup
        timeLockedOnlyBackup["vaults"] = []
        timeLockedOnlyBackup["setupDrafts"] = []
        let timeLockedOnlyDocument = ProtectedVaultRecoveryDocument(
            data: try JSONSerialization.data(withJSONObject: timeLockedOnlyBackup)
        )

        let importedCount = try await destinationStore.restoreRecoveryDocument(
            timeLockedOnlyDocument,
            for: restoredProfile,
            engine: KasSignerEngine()
        )
        XCTAssertEqual(importedCount.totalImported, 1)
        XCTAssertEqual(importedCount.timeLockedSetupDrafts, 1)
        XCTAssertEqual(destinationStore.timeLockedSetupDrafts(for: restoredProfile.id), [namedTimeLockedVault.reassociated(to: restoredProfile.id)])

        let repeatedImportCount = try await destinationStore.restoreRecoveryDocument(
            timeLockedOnlyDocument,
            for: restoredProfile,
            engine: KasSignerEngine()
        )
        XCTAssertEqual(repeatedImportCount.totalImported, 0)
        XCTAssertEqual(destinationStore.timeLockedSetupDrafts(for: restoredProfile.id).count, 1)
    }

    func testRecoveryImportRejectsForeignAccountIDCollisionsAtomically() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultRecoveryCollision-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suite = "VaultRecoveryCollision.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let profile = WalletProfile(name: "Import", kpub: "collision-wallet",
                                    network: KaspaNetwork.testnet10.rawValue)
        let other = UUID()
        let storage = ProtectedWalletStorage(directoryURL: root)
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let id = UUID()
        let foreign = TimeLockedVaultSetupDraft(id: id, profileID: other,
            unlockDate: .now, selectedUTXOIDs: [], destination: "foreign")
        XCTAssertTrue(store.saveTimeLockedSetupDraft(foreign))
        let setup = ProtectedVaultSetupDraft(id: id, profileID: profile.id,
            approvedAddressCount: 1, approvedAddresses: [], recoveryAddress: "",
            recoveryPath: .emergencyAnytime, delayDays: 1, delayHours: 0, delayMinutes: 0,
            selectedUTXOIDs: [])
        let vault = ProtectedVault(id: id, profileID: profile.id, amount: 1,
            approvedAddresses: ["kaspatest:placeholder"], delayDays: 1, delayHours: 0, delayMinutes: 0)
        let time = foreign.reassociated(to: profile.id)
        let encoder = JSONEncoder()
        let base = try XCTUnwrap(JSONSerialization.jsonObject(
            with: store.recoveryDocument(for: profile).data) as? [String: Any])
        for (key, data) in [("vaults", try encoder.encode([vault])),
                            ("setupDrafts", try encoder.encode([setup])),
                            ("timeLockedSetupDrafts", try encoder.encode([time]))] {
            var json = base
            json[key] = try JSONSerialization.jsonObject(with: data)
            let document = ProtectedVaultRecoveryDocument(data: try JSONSerialization.data(withJSONObject: json))
            do {
                _ = try await store.restoreRecoveryDocument(document, for: profile, engine: KasSignerEngine())
                XCTFail("Cross-account UUID collision must fail for \(key).")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("another account"), error.localizedDescription)
            }
            XCTAssertTrue(store.vaults(for: profile.id).isEmpty)
            XCTAssertTrue(store.setupDrafts(for: profile.id).isEmpty)
            XCTAssertTrue(store.timeLockedSetupDrafts(for: profile.id).isEmpty)
            XCTAssertEqual(store.timeLockedSetupDraft(id: id), foreign)
        }
        let reloaded = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(reloaded.timeLockedSetupDraft(id: id), foreign)
        XCTAssertTrue(reloaded.vaults(for: profile.id).isEmpty)
    }

    func testLegacyRecoveryFileWithoutTimeLockedDraftsStillImports() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "LegacyVaultRecovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "LegacyVaultRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let profile = WalletProfile(name: "Legacy Recovery", kpub: "legacy-recovery-wallet",
                                    network: KaspaNetwork.testnet10.rawValue)
        let store = ProtectedVaultStore(defaults: defaults,
                                        protectedStorage: ProtectedWalletStorage(directoryURL: root))
        let currentDocument = try store.recoveryDocument(for: profile)
        var legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: currentDocument.data) as? [String: Any])
        legacyJSON.removeValue(forKey: "timeLockedSetupDrafts")
        let legacyDocument = ProtectedVaultRecoveryDocument(
            data: try JSONSerialization.data(withJSONObject: legacyJSON)
        )

        let importedCount = try await store.restoreRecoveryDocument(
            legacyDocument,
            for: profile,
            engine: KasSignerEngine()
        )
        XCTAssertEqual(importedCount.totalImported, 0)
        XCTAssertTrue(store.timeLockedSetupDrafts(for: profile.id).isEmpty)
    }

    func testRecoveryExportContainsOnlyRequestedProfilesVaults() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultExportScope-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "VaultExportScope.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storage = ProtectedWalletStorage(directoryURL: root)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let requestedProfile = WalletProfile(name: "Requested", kpub: "export-scope-one",
                                             network: KaspaNetwork.testnet10.rawValue)
        let otherProfile = WalletProfile(name: "Other", kpub: "export-scope-two",
                                         network: KaspaNetwork.testnet10.rawValue)
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let requestedProtectedVault = ProtectedVault(
            profileID: requestedProfile.id,
            amount: 2,
            approvedAddresses: ["kaspatest:requested"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            status: .active
        )
        let otherProtectedVault = ProtectedVault(
            profileID: otherProfile.id,
            amount: 3,
            approvedAddresses: ["kaspatest:other"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            status: .active
        )
        let requestedTimeLockedVault = TimeLockedVaultSetupDraft(
            profileID: requestedProfile.id,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: []
        )
        let otherTimeLockedVault = TimeLockedVaultSetupDraft(
            profileID: otherProfile.id,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_100),
            selectedUTXOIDs: []
        )
        let requestedSetupDraft = ProtectedVaultSetupDraft(
            profileID: requestedProfile.id,
            approvedAddressCount: 1,
            approvedAddresses: ["kaspatest:requested"],
            recoveryAddress: "kaspatest:recovery",
            recoveryPath: .emergencyAnytime,
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            selectedUTXOIDs: []
        )
        let otherSetupDraft = ProtectedVaultSetupDraft(
            profileID: otherProfile.id,
            approvedAddressCount: 1,
            approvedAddresses: ["kaspatest:other"],
            recoveryAddress: "kaspatest:other-recovery",
            recoveryPath: .emergencyAnytime,
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            selectedUTXOIDs: []
        )
        XCTAssertTrue(store.add(requestedProtectedVault))
        XCTAssertTrue(store.add(otherProtectedVault))
        XCTAssertTrue(store.saveSetupDraft(requestedSetupDraft))
        XCTAssertTrue(store.saveSetupDraft(otherSetupDraft))
        XCTAssertTrue(store.saveTimeLockedSetupDraft(requestedTimeLockedVault))
        XCTAssertTrue(store.saveTimeLockedSetupDraft(otherTimeLockedVault))

        let document = try store.recoveryDocument(for: requestedProfile)
        let backup = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        let protectedVaults = try XCTUnwrap(backup["vaults"] as? [[String: Any]])
        let setupDrafts = try XCTUnwrap(backup["setupDrafts"] as? [[String: Any]])
        let timeLockedVaults = try XCTUnwrap(backup["timeLockedSetupDrafts"] as? [[String: Any]])
        XCTAssertEqual(protectedVaults.compactMap { $0["id"] as? String }, [requestedProtectedVault.id.uuidString])
        XCTAssertEqual(setupDrafts.compactMap { $0["id"] as? String }, [requestedSetupDraft.id.uuidString])
        XCTAssertEqual(timeLockedVaults.compactMap { $0["id"] as? String }, [requestedTimeLockedVault.id.uuidString])
    }

    func testRecoveryImportAssociatesTimeLockedVaultsOnlyWithRequestedProfile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultImportScope-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "VaultImportScope.\(UUID().uuidString)"
        let destinationSuiteName = "VaultImportDestination.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storage = ProtectedWalletStorage(directoryURL: root)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            UserDefaults.standard.removePersistentDomain(forName: destinationSuiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let sourceProfile = WalletProfile(name: "Source", kpub: "import-scope-same-wallet",
                                          network: KaspaNetwork.testnet10.rawValue)
        let requestedProfile = WalletProfile(name: "Restored", kpub: "import-scope-same-wallet",
                                             network: KaspaNetwork.testnet10.rawValue)
        let otherProfile = WalletProfile(name: "Other", kpub: "import-scope-other-wallet",
                                         network: KaspaNetwork.testnet10.rawValue)
        let sourceStore = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let timeLockedVault = TimeLockedVaultSetupDraft(
            profileID: sourceProfile.id,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: [],
            step: .fundingDetails
        )
        XCTAssertTrue(sourceStore.saveTimeLockedSetupDraft(timeLockedVault))
        let document = try sourceStore.recoveryDocument(for: sourceProfile)

        let destinationDefaults = try XCTUnwrap(UserDefaults(suiteName: destinationSuiteName))
        let destinationStore = ProtectedVaultStore(defaults: destinationDefaults,
                                                   protectedStorage: ProtectedWalletStorage(
                                                       directoryURL: root.appending(path: "destination", directoryHint: .isDirectory)
                                                   ))
        let importedCount = try await destinationStore.restoreRecoveryDocument(
            document,
            for: requestedProfile,
            engine: KasSignerEngine()
        )

        XCTAssertEqual(importedCount.totalImported, 1)
        XCTAssertEqual(destinationStore.timeLockedSetupDrafts(for: requestedProfile.id).map(\.id), [timeLockedVault.id])
        XCTAssertTrue(destinationStore.timeLockedSetupDrafts(for: otherProfile.id).isEmpty)
    }

    func testRecoveryImportReportsVaultAndDraftCountsSeparately() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultRecoveryCounts-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sourceSuite = "VaultRecoveryCounts.Source.\(UUID().uuidString)"
        let destinationSuite = "VaultRecoveryCounts.Destination.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        let destinationDefaults = try XCTUnwrap(UserDefaults(suiteName: destinationSuite))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            destinationDefaults.removePersistentDomain(forName: destinationSuite)
            try? FileManager.default.removeItem(at: root)
        }

        // Public BIP39 test vector, used only to derive valid recovery descriptors.
        let engine = KasSignerEngine()
        let wallet = try await engine.testnetHotWallet(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        )
        let source = WalletProfile(name: "Source", kpub: wallet.wallet.kpub,
                                  network: KaspaNetwork.testnet10.rawValue)
        let target = WalletProfile(name: "Target", kpub: source.kpub,
                                   network: KaspaNetwork.testnet10.rawValue)
        let destination = try XCTUnwrap(wallet.wallet.receiveAddresses.first)
        let recovery = try XCTUnwrap(wallet.wallet.receiveAddresses.dropFirst().first)
        let descriptor = try await engine.deriveProtectedVault(
            profile: source, receiveIndex: 0, approvedAddresses: [destination],
            recoveryAddress: recovery, emergencyAnytime: true, delayDAA: 864_000
        )
        let sourceStore = ProtectedVaultStore(defaults: sourceDefaults,
                                              protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "source")))
        let destinationStore = ProtectedVaultStore(defaults: destinationDefaults,
                                                   protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "destination")))
        let protectedDraft = ProtectedVaultSetupDraft(
            profileID: source.id, approvedAddressCount: 1,
            approvedAddresses: [destination], recoveryAddress: recovery,
            recoveryPath: .emergencyAnytime, delayDays: 1, delayHours: 0, delayMinutes: 0,
            selectedUTXOIDs: []
        )
        let timeLockedDraft = TimeLockedVaultSetupDraft(
            profileID: source.id, unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: [], step: .fundingDetails
        )
        let protectedVaultDraft = ProtectedVault(
            profileID: source.id, amount: 0, approvedAddresses: [destination],
            recoveryAddress: recovery, recoveryPath: .emergencyAnytime,
            delayDays: 1, delayHours: 0, delayMinutes: 0,
            ownerDerivationIndex: 0, ownerPublicKey: descriptor.ownerPublicKey,
            redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress,
            status: .localDraft
        )
        XCTAssertTrue(sourceStore.saveSetupDraft(protectedDraft))
        XCTAssertTrue(sourceStore.saveTimeLockedSetupDraft(timeLockedDraft))
        XCTAssertTrue(sourceStore.add(protectedVaultDraft))

        let imported = try await destinationStore.restoreRecoveryDocument(
            sourceStore.recoveryDocument(for: source), for: target, engine: engine
        )
        XCTAssertEqual(imported.totalImported, 3)
        XCTAssertEqual(imported.recordsInFile, 3)
        XCTAssertEqual(imported.protectedVaults, 0)
        XCTAssertEqual(imported.timeLockedVaults, 0)
        XCTAssertEqual(imported.protectedSetupDrafts, 2)
        XCTAssertEqual(imported.timeLockedSetupDrafts, 1)

        let repeated = try await destinationStore.restoreRecoveryDocument(
            sourceStore.recoveryDocument(for: source), for: target, engine: engine
        )
        XCTAssertEqual(repeated.totalImported, 0)
        XCTAssertEqual(repeated.recordsInFile, 3)
    }

    func testStaleTimeLockedSetupSavesPreserveFundedAndSpentRecords() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "TimeLockSetupGuard-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suite = "TimeLockSetupGuard.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let storage = ProtectedWalletStorage(directoryURL: root)
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        var setup = TimeLockedVaultSetupDraft(
            profileID: UUID(), unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: ["selected-input"], step: .fundingDetails
        )
        XCTAssertTrue(store.saveTimeLockedSetupDraft(setup))
        setup.step = .rules
        XCTAssertTrue(store.saveTimeLockedSetupDraft(setup))
        XCTAssertEqual(store.timeLockedSetupDraft(id: setup.id)?.step, .rules)

        let descriptor = TimeLockedDestinationDescriptor(
            ownerDerivationIndex: 2, ownerPublicKey: "owner", destinationAddress: "destination",
            locktimeDAA: 700_000_000, maximumClaimFeeSompi: 10_000_000,
            nonceHex: "0102030405060708", redeemScriptHex: "script", vaultAddress: "vault"
        )
        XCTAssertTrue(store.recordTimeLockedFunding(
            id: setup.id, transactionID: String(repeating: "a", count: 64),
            descriptor: descriptor, amountSompi: 100_000_000,
            covenantID: String(repeating: "b", count: 64), outputIndex: 3
        ))
        let funded = try XCTUnwrap(store.timeLockedSetupDraft(id: setup.id))
        for step in [TimeLockedVaultSetupDraft.Step.rules, .fundingDetails] {
            // Both a captured pre-funding draft and a callback using the latest
            // record must be unable to downgrade or overwrite funding metadata.
            setup.step = step
            XCTAssertTrue(store.saveTimeLockedSetupDraft(setup))
            var rewritten = funded
            rewritten.step = step
            rewritten.fundingOutputIndex = nil
            rewritten.destination = "stale destination"
            XCTAssertTrue(store.saveTimeLockedSetupDraft(rewritten))
            XCTAssertEqual(store.timeLockedSetupDraft(id: setup.id), funded)
        }
        XCTAssertTrue(store.recordTimeLockedClaim(
            id: setup.id, transactionID: String(repeating: "c", count: 64)
        ))
        let spent = try XCTUnwrap(store.timeLockedSetupDraft(id: setup.id))
        XCTAssertTrue(store.saveTimeLockedSetupDraft(setup))
        XCTAssertEqual(store.timeLockedSetupDraft(id: setup.id), spent)
        let relaunched = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(relaunched.timeLockedSetupDraft(id: setup.id), spent)
    }

    func testLegacyFundedTimeLockedRecordWithoutOutputIndexImportsAndDescriptorIsVerified() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "LegacyFundedTimeLockRecovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sourceSuite = "LegacyFundedTimeLockRecovery.Source.\(UUID().uuidString)"
        let targetSuite = "LegacyFundedTimeLockRecovery.Target.\(UUID().uuidString)"
        let tamperedSuite = "LegacyFundedTimeLockRecovery.Tampered.\(UUID().uuidString)"
        let sourceDefaults = try XCTUnwrap(UserDefaults(suiteName: sourceSuite))
        let targetDefaults = try XCTUnwrap(UserDefaults(suiteName: targetSuite))
        let tamperedDefaults = try XCTUnwrap(UserDefaults(suiteName: tamperedSuite))
        defer {
            sourceDefaults.removePersistentDomain(forName: sourceSuite)
            targetDefaults.removePersistentDomain(forName: targetSuite)
            tamperedDefaults.removePersistentDomain(forName: tamperedSuite)
            try? FileManager.default.removeItem(at: root)
        }

        // Public BIP39 test vector; no wallet secret is used or stored.
        let engine = KasSignerEngine()
        let wallet = try await engine.testnetHotWallet(
            mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        )
        let sourceProfile = WalletProfile(name: "Legacy source", kpub: wallet.wallet.kpub,
                                          network: KaspaNetwork.testnet10.rawValue)
        let restoredProfile = WalletProfile(name: "Legacy restored", kpub: wallet.wallet.kpub,
                                            network: KaspaNetwork.testnet10.rawValue)
        let destination = try XCTUnwrap(wallet.wallet.receiveAddresses.first)
        let locktime: UInt64 = 700_000_000
        let descriptor = try await engine.deriveTimeLockedDestination(
            profile: sourceProfile, receiveIndex: 0, destination: destination,
            locktimeDAA: locktime, nonceHex: "0102030405060708"
        )
        let legacyFundedRecord = TimeLockedVaultSetupDraft(
            profileID: sourceProfile.id,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: [],
            destination: descriptor.destinationAddress,
            amountText: "1",
            nonceHex: descriptor.nonceHex,
            locktimeDAA: descriptor.locktimeDAA,
            ownerDerivationIndex: descriptor.ownerDerivationIndex,
            ownerPublicKey: descriptor.ownerPublicKey,
            redeemScriptHex: descriptor.redeemScriptHex,
            vaultAddress: descriptor.vaultAddress,
            amountSompi: 100_000_000,
            covenantID: String(repeating: "c", count: 64),
            fundingTransactionID: String(repeating: "d", count: 64),
            fundingOutputIndex: nil,
            step: .funded
        )
        let sourceStore = ProtectedVaultStore(
            defaults: sourceDefaults,
            protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "source"))
        )
        XCTAssertTrue(sourceStore.saveTimeLockedSetupDraft(legacyFundedRecord))
        let document = try sourceStore.recoveryDocument(for: sourceProfile)

        let targetStore = ProtectedVaultStore(
            defaults: targetDefaults,
            protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "target"))
        )
        let imported = try await targetStore.restoreRecoveryDocument(
            document, for: restoredProfile, engine: engine
        )
        XCTAssertEqual(imported.timeLockedVaults, 1)
        XCTAssertEqual(targetStore.timeLockedSetupDrafts(for: restoredProfile.id).first?.fundingOutputIndex, nil)

        var tamperedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
        var records = try XCTUnwrap(tamperedJSON["timeLockedSetupDrafts"] as? [[String: Any]])
        records[0]["ownerPublicKey"] = String(repeating: "0", count: descriptor.ownerPublicKey.count)
        tamperedJSON["timeLockedSetupDrafts"] = records
        let tamperedDocument = ProtectedVaultRecoveryDocument(
            data: try JSONSerialization.data(withJSONObject: tamperedJSON)
        )
        let tamperedStore = ProtectedVaultStore(
            defaults: tamperedDefaults,
            protectedStorage: ProtectedWalletStorage(directoryURL: root.appending(path: "tampered"))
        )
        do {
            _ = try await tamperedStore.restoreRecoveryDocument(
                tamperedDocument, for: restoredProfile, engine: engine
            )
            XCTFail("A funded record with a modified owner key must not be imported.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not match this wallet"))
        }
        XCTAssertTrue(tamperedStore.timeLockedSetupDrafts(for: restoredProfile.id).isEmpty)
    }

    func testRecoveryRejectsIncompleteFundedTimeLockedRecordWithoutPartialImport() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultRecoveryAtomic-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "VaultRecoveryAtomic.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let profile = WalletProfile(name: "Recovery", kpub: "atomic-import-wallet",
                                    network: KaspaNetwork.testnet10.rawValue)
        let store = ProtectedVaultStore(defaults: defaults,
                                        protectedStorage: ProtectedWalletStorage(directoryURL: root))
        let incomplete = TimeLockedVaultSetupDraft(
            profileID: profile.id, unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: [], fundingTransactionID: String(repeating: "a", count: 64),
            step: .funded
        )
        let setupDraft = ProtectedVaultSetupDraft(
            profileID: profile.id, approvedAddressCount: 1,
            approvedAddresses: ["kaspatest:approved"], recoveryAddress: "kaspatest:recovery",
            recoveryPath: .emergencyAnytime, delayDays: 1, delayHours: 0, delayMinutes: 0,
            selectedUTXOIDs: []
        )
        // Build the payload through a same-profile export, then insert the invalid record.
        let emptyDocument = try store.recoveryDocument(for: profile)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: emptyDocument.data) as? [String: Any])
        let encoder = JSONEncoder()
        json["setupDrafts"] = try JSONSerialization.jsonObject(with: encoder.encode([setupDraft]))
        json["timeLockedSetupDrafts"] = try JSONSerialization.jsonObject(with: encoder.encode([incomplete]))
        let document = ProtectedVaultRecoveryDocument(data: try JSONSerialization.data(withJSONObject: json))

        do {
            _ = try await store.restoreRecoveryDocument(document, for: profile, engine: KasSignerEngine())
            XCTFail("An incomplete funded Time-Locked Vault must be rejected.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("incomplete funded"))
        }
        XCTAssertTrue(store.setupDrafts(for: profile.id).isEmpty, "Import must be atomic when validation fails.")
        XCTAssertTrue(store.timeLockedSetupDrafts(for: profile.id).isEmpty)
    }

    func testArchivedVaultStatePersistsForBothVaultTypesAndRemainsAccountScoped() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "ArchivedVaults-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "ArchivedVaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storage = ProtectedWalletStorage(directoryURL: root)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let profileID = UUID()
        let otherProfileID = UUID()
        let archivedAt = Date(timeIntervalSince1970: 1_800_000_789)
        let protectedVault = ProtectedVault(
            profileID: profileID,
            name: "Archive Protected",
            amount: 2,
            approvedAddresses: ["kaspatest:destination"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            vaultAddress: "kaspatest:protected-vault",
            status: .active,
            fundingTransactionID: String(repeating: "a", count: 64)
        )
        let timeLockedVault = TimeLockedVaultSetupDraft(
            profileID: profileID,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: [],
            destination: "kaspatest:claim-destination",
            amountSompi: 500_000_000,
            covenantID: String(repeating: "c", count: 64),
            fundingTransactionID: String(repeating: "b", count: 64),
            claimTransactionID: String(repeating: "d", count: 64),
            step: .spent
        )
        let protectedDraft = ProtectedVault(
            profileID: profileID,
            amount: 1,
            approvedAddresses: ["kaspatest:draft"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            status: .localDraft
        )
        let protectedSetupDraft = ProtectedVaultSetupDraft(
            profileID: profileID,
            approvedAddressCount: 1,
            approvedAddresses: ["kaspatest:setup-draft"],
            recoveryAddress: "kaspatest:recovery",
            recoveryPath: .emergencyAnytime,
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0,
            selectedUTXOIDs: []
        )
        let timeLockedDraft = TimeLockedVaultSetupDraft(
            profileID: profileID,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_100),
            selectedUTXOIDs: []
        )
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertTrue(store.add(protectedVault))
        XCTAssertTrue(store.saveTimeLockedSetupDraft(timeLockedVault))
        XCTAssertTrue(store.add(protectedDraft))
        XCTAssertTrue(store.saveSetupDraft(protectedSetupDraft))
        XCTAssertTrue(store.saveTimeLockedSetupDraft(timeLockedDraft))
        XCTAssertFalse(store.setArchived(true, for: protectedDraft.id, type: .protected, at: archivedAt))
        XCTAssertFalse(store.setArchived(true, for: timeLockedDraft.id, type: .timeLocked, at: archivedAt))
        XCTAssertTrue(store.setArchived(true, for: protectedVault.id, type: .protected, at: archivedAt))
        XCTAssertTrue(store.setArchived(true, for: timeLockedVault.id, type: .timeLocked, at: archivedAt))
        XCTAssertFalse(store.setArchived(true, for: protectedVault.id, type: .protected, at: archivedAt))

        let relaunched = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(relaunched.vaults(for: profileID).first(where: { $0.id == protectedVault.id })?.archivedAt,
                       archivedAt)
        let archivedProtected = try XCTUnwrap(relaunched.vaults(for: profileID).first { $0.id == protectedVault.id })
        XCTAssertEqual(archivedProtected.displayName, "Archive Protected")
        XCTAssertEqual(archivedProtected.vaultAddress, "kaspatest:protected-vault")
        XCTAssertEqual(archivedProtected.fundingTransactionID, protectedVault.fundingTransactionID)
        let archivedTimeLocked = try XCTUnwrap(relaunched.timeLockedSetupDraft(id: timeLockedVault.id))
        XCTAssertEqual(archivedTimeLocked.archivedAt, archivedAt)
        XCTAssertEqual(archivedTimeLocked.destination, timeLockedVault.destination)
        XCTAssertEqual(archivedTimeLocked.covenantID, timeLockedVault.covenantID)
        XCTAssertEqual(archivedTimeLocked.fundingTransactionID, timeLockedVault.fundingTransactionID)
        XCTAssertEqual(archivedTimeLocked.claimTransactionID, timeLockedVault.claimTransactionID)
        XCTAssertEqual(archivedTimeLocked.step, .spent)
        XCTAssertTrue(relaunched.timeLockedSetupDrafts(for: otherProfileID).isEmpty)
        XCTAssertFalse(relaunched.setArchived(true, for: UUID(), type: .timeLocked, at: archivedAt))
        relaunched.remove(id: protectedDraft.id)
        relaunched.removeSetupDraft(id: protectedSetupDraft.id)
        relaunched.removeTimeLockedSetupDraft(id: timeLockedDraft.id)
        XCTAssertNil(relaunched.vaults(for: profileID).first { $0.id == protectedDraft.id })
        XCTAssertNil(relaunched.setupDraft(id: protectedSetupDraft.id))
        XCTAssertNil(relaunched.timeLockedSetupDraft(id: timeLockedDraft.id))

        XCTAssertTrue(relaunched.setArchived(false, for: protectedVault.id, type: .protected))
        XCTAssertTrue(relaunched.setArchived(false, for: timeLockedVault.id, type: .timeLocked))
        let restored = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertNil(restored.vaults(for: profileID).first(where: { $0.id == protectedVault.id })?.archivedAt)
        let restoredTimeLocked = try XCTUnwrap(restored.timeLockedSetupDraft(id: timeLockedVault.id))
        XCTAssertNil(restoredTimeLocked.archivedAt)
        XCTAssertEqual(restoredTimeLocked.destination, timeLockedVault.destination)
        XCTAssertEqual(restoredTimeLocked.claimTransactionID, timeLockedVault.claimTransactionID)
        XCTAssertTrue(restored.setupDrafts(for: profileID).isEmpty)
        XCTAssertNil(restored.vaults(for: profileID).first { $0.id == protectedDraft.id })
        XCTAssertNil(restored.setupDraft(id: protectedSetupDraft.id))
        XCTAssertNil(restored.timeLockedSetupDraft(id: timeLockedDraft.id))
        XCTAssertFalse(restored.setArchived(false, for: UUID(), type: .protected))
        XCTAssertFalse(restored.setArchived(false, for: UUID(), type: .timeLocked))
    }

    func testRefreshFailureRetainsVerifiedTimestampAndSuccessfulRetryClearsStaleState() throws {
        let firstCheck = Date(timeIntervalSince1970: 1_800_000_000)
        let verified = ProtectedVaultRefreshInfo(
            checkedAt: firstCheck,
            network: "Testnet 10",
            nodeLabel: "Automatic Nodes"
        )
        var state = ProtectedVaultRefreshState()
        state.begin(at: firstCheck, network: "Testnet 10", nodeLabel: "Automatic Nodes")
        state.succeed(with: verified)

        let failedAttempt = firstCheck.addingTimeInterval(60)
        state.begin(at: failedAttempt, network: "Testnet 10", nodeLabel: "Automatic Nodes")
        state.fail(message: "Could not refresh on-chain data.")

        XCTAssertTrue(state.isStale)
        XCTAssertFalse(state.isRefreshing)
        XCTAssertEqual(state.lastSuccessfulInfo, verified)
        XCTAssertEqual(state.lastAttemptAt, failedAttempt)
        XCTAssertEqual(state.errorMessage, "Could not refresh on-chain data.")

        let retryCheck = firstCheck.addingTimeInterval(120)
        let refreshed = ProtectedVaultRefreshInfo(
            checkedAt: retryCheck,
            network: "Testnet 10",
            nodeLabel: "Automatic Nodes"
        )
        state.begin(at: retryCheck, network: "Testnet 10", nodeLabel: "Automatic Nodes")
        state.succeed(with: refreshed)

        XCTAssertFalse(state.isStale)
        XCTAssertFalse(state.isRefreshing)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.lastSuccessfulInfo, refreshed)
    }

    func testInterruptedRefreshCannotEndReplacementOrSuccessfulRetry() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        let second = first.addingTimeInterval(1)
        var state = ProtectedVaultRefreshState()
        state.begin(at: first, network: "Testnet 10", nodeLabel: "Node A")
        state.begin(at: second, network: "Testnet 10", nodeLabel: "Node B")
        XCTAssertFalse(state.interrupt(ifStartedAt: first))
        XCTAssertTrue(state.isRefreshing)
        XCTAssertTrue(state.interrupt(ifStartedAt: second))
        XCTAssertFalse(state.isRefreshing)
        XCTAssertTrue(state.isStale)
        let info = ProtectedVaultRefreshInfo(checkedAt: second, network: "Testnet 10", nodeLabel: "Node B")
        state.succeed(with: info)
        XCTAssertFalse(state.interrupt(ifStartedAt: second))
        XCTAssertFalse(state.isStale)
        XCTAssertEqual(state.lastSuccessfulInfo, info)
    }

    func testCachedStatusSurvivesInterruptedRefreshAndRetry() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let info = ProtectedVaultRefreshInfo(checkedAt: date, network: "Testnet 10", nodeLabel: "Node A")
        var state = ProtectedVaultRefreshState(lastSuccessfulInfo: info)
        for title in ["Active", "Spent", "Security Delay"] {
            XCTAssertEqual(state.statusTitle(lastKnown: title), title)
        }
        state.begin(at: date, network: "Testnet 10", nodeLabel: "Node A")
        XCTAssertTrue(state.interrupt(ifStartedAt: date))
        for title in ["Active", "Spent", "Security Delay"] {
            XCTAssertEqual(state.statusTitle(lastKnown: title), title)
        }
        XCTAssertEqual(state.lastSuccessfulInfo, info)
        state.begin(at: date.addingTimeInterval(1), network: "Testnet 10", nodeLabel: "Node A")
        state.succeed(with: info)
        XCTAssertEqual(state.statusTitle(lastKnown: "Spent"), "Spent")
        XCTAssertNil(state.errorMessage)
    }

    func testRefreshStateRoundTripsForProtectedPersistence() throws {
        let info = ProtectedVaultRefreshInfo(
            checkedAt: Date(timeIntervalSince1970: 1_800_000_000),
            network: "Mainnet",
            nodeLabel: "example.org:443"
        )
        var state = ProtectedVaultRefreshState(lastSuccessfulInfo: info)
        state.begin(at: info.checkedAt.addingTimeInterval(30), network: "Mainnet", nodeLabel: "example.org:443")
        state.fail(message: "Could not refresh on-chain data.")

        let data = try JSONEncoder().encode(state)
        let restored = try JSONDecoder().decode(ProtectedVaultRefreshState.self, from: data)

        XCTAssertEqual(restored, state)
        XCTAssertTrue(restored.isStale)
        XCTAssertEqual(restored.lastSuccessfulInfo, info)
    }

    func testUnverifiedFailureCannotDisplayCachedStatus() {
        var state = ProtectedVaultRefreshState()
        state.begin(at: .now, network: "Mainnet", nodeLabel: "Node")
        state.fail(message: "Offline")
        XCTAssertEqual(state.statusTitle(lastKnown: "Spent"), "Unavailable")
        XCTAssertNil(state.lastSuccessfulInfo)
    }

    func testInterruptedRefreshRestoresCachedStatusAndDAAFromDisk() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultStatus-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storage = ProtectedWalletStorage(directoryURL: root)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VaultStatus.\(UUID().uuidString)"))
        let id = UUID()
        let info = ProtectedVaultRefreshInfo(checkedAt: .now, network: "Mainnet", nodeLabel: "Node", currentDAAScore: 123)
        var state = ProtectedVaultRefreshState(lastSuccessfulInfo: info)
        state.begin(at: .now, network: "Mainnet", nodeLabel: "Node")
        struct Snapshot: Encodable {
            let version = 1
            let vaults: [ProtectedVault] = []
            let setupDrafts: [ProtectedVaultSetupDraft] = []
            let lastOpenedAtByItemKey: [String: Date] = [:]
            let walletFingerprintsByProfileID: [String: String] = [:]
            let refreshStatesByVaultID: [String: ProtectedVaultRefreshState]
        }
        XCTAssertTrue(storage.save(Snapshot(refreshStatesByVaultID: [id.uuidString: state]), fileName: "protected-vault-state.json"))
        let restored = ProtectedVaultStore(defaults: defaults, protectedStorage: storage).refreshState(for: id)
        XCTAssertFalse(restored.isRefreshing)
        XCTAssertTrue(restored.isStale)
        XCTAssertEqual(restored.lastSuccessfulInfo, info)
        XCTAssertEqual(restored.statusTitle(lastKnown: "Security Delay"), "Security Delay")
        // A cached DAA score is a display snapshot, not a live maturity proof.
        XCTAssertEqual(restored.lastSuccessfulInfo?.currentDAAScore, 123)
    }

    func testLegacyVerificationInfoDecodesWithoutCachedDAA() throws {
        let data = Data(#"{"checkedAt":0,"network":"Mainnet","nodeLabel":"Node"}"#.utf8)
        let info = try JSONDecoder().decode(ProtectedVaultRefreshInfo.self, from: data)
        XCTAssertNil(info.currentDAAScore)
    }

    func testLegacyVaultMigrationAndSameWalletReassociationSurviveRelaunch() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultRecovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storage = ProtectedWalletStorage(directoryURL: root)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VaultRecovery.\(UUID().uuidString)"))
        let oldProfile = WalletProfile(name: "Original", kpub: "kpub-recovery-test",
                                       network: KaspaNetwork.testnet10.rawValue)
        let vault = ProtectedVault(profileID: oldProfile.id, amount: 1,
                                   approvedAddresses: ["kaspatest:approved"],
                                   delayDays: 1, delayHours: 0, delayMinutes: 0)
        defaults.set(try JSONEncoder().encode([vault]), forKey: "kassigner.protectedVaults.v1")

        let migrated = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertNil(migrated.storageError)
        XCTAssertEqual(migrated.vaults(for: oldProfile.id).count, 1)
        XCTAssertTrue(storage.contains(fileName: "protected-vault-state.json"))
        XCTAssertNil(defaults.data(forKey: "kassigner.protectedVaults.v1"))
        XCTAssertTrue(migrated.registerWallet(oldProfile))

        let restoredProfile = WalletProfile(name: "Restored", kpub: oldProfile.kpub,
                                            network: oldProfile.network)
        XCTAssertTrue(migrated.reassociateVaults(to: restoredProfile))
        XCTAssertTrue(migrated.vaults(for: oldProfile.id).isEmpty)
        XCTAssertEqual(migrated.vaults(for: restoredProfile.id).first?.id, vault.id)

        let relaunched = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(relaunched.vaults(for: restoredProfile.id).first?.id, vault.id)
    }

    func testLastOpenedTimestampPersistsWithoutRewritingVaultRegistry() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultLastOpened-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "VaultLastOpened.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storage = ProtectedWalletStorage(directoryURL: root)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let registryURL = root.appending(path: "protected-vault-state.json")
        let profileID = UUID()
        let vaultID = UUID()
        let openedAt = Date(timeIntervalSince1970: 1_800_000_123)
        let vault = ProtectedVault(
            id: vaultID,
            profileID: profileID,
            amount: 1,
            approvedAddresses: ["kaspatest:approved"],
            delayDays: 1,
            delayHours: 0,
            delayMinutes: 0
        )
        XCTAssertTrue(store.add(vault))
        let registryBeforeOpen = try Data(contentsOf: registryURL)

        store.recordOpened(id: vaultID, profileID: profileID, at: openedAt)

        XCTAssertEqual(try Data(contentsOf: registryURL), registryBeforeOpen)
        XCTAssertEqual(store.lastOpenedAt(id: vaultID, profileID: profileID), openedAt)
        XCTAssertNil(store.lastOpenedAt(id: vaultID, profileID: UUID()))
        XCTAssertNotNil(defaults.data(forKey: "kassigner.protectedVaultLastOpened.v1"))

        store.rename(id: vaultID, to: "Renamed Vault")
        XCTAssertTrue(store.recordFundingBroadcast(id: vaultID, transactionID: String(repeating: "a", count: 64)))
        XCTAssertEqual(store.lastOpenedAt(id: vaultID, profileID: profileID), openedAt)

        let relaunched = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(relaunched.lastOpenedAt(id: vaultID, profileID: profileID), openedAt)
        XCTAssertEqual(relaunched.vaults(for: profileID).first?.displayName, "Renamed Vault")
        XCTAssertFalse(relaunched.remove(id: vaultID), "Funded records must not be deleted as drafts")
        XCTAssertEqual(relaunched.lastOpenedAt(id: vaultID, profileID: profileID), openedAt)
    }

    func testVaultLastOpenedOrderingUsesRecencyThenDeterministicCreationAndIDTieBreakers() {
        let olderID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let newerID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let olderCreation = Date(timeIntervalSince1970: 100)
        let newerCreation = Date(timeIntervalSince1970: 200)
        let firstOpen = Date(timeIntervalSince1970: 300)
        let recentOpen = Date(timeIntervalSince1970: 400)

        XCTAssertTrue(VaultLastOpenedOrder.precedes(
            id: olderID, createdAt: olderCreation, lastOpenedAt: recentOpen,
            id: newerID, createdAt: newerCreation, lastOpenedAt: firstOpen
        ))
        XCTAssertTrue(VaultLastOpenedOrder.precedes(
            id: olderID, createdAt: olderCreation, lastOpenedAt: firstOpen,
            id: newerID, createdAt: newerCreation, lastOpenedAt: nil
        ))
        XCTAssertTrue(VaultLastOpenedOrder.precedes(
            id: olderID, createdAt: newerCreation, lastOpenedAt: nil,
            id: newerID, createdAt: olderCreation, lastOpenedAt: nil
        ))
        XCTAssertTrue(VaultLastOpenedOrder.precedes(
            id: olderID, createdAt: olderCreation, lastOpenedAt: nil,
            id: newerID, createdAt: olderCreation, lastOpenedAt: nil
        ))
    }

    func testTimeLockedVaultRenamePreservesOrderAndRemovalClearsIt() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "TimeLockedVaultLastOpened-\(UUID().uuidString)", directoryHint: .isDirectory)
        let suiteName = "TimeLockedVaultLastOpened.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let storage = ProtectedWalletStorage(directoryURL: root)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }

        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let profileID = UUID()
        let draftID = UUID()
        let openedAt = Date(timeIntervalSince1970: 1_800_000_456)
        var draft = TimeLockedVaultSetupDraft(
            id: draftID,
            profileID: profileID,
            unlockDate: Date(timeIntervalSince1970: 1_900_000_000),
            selectedUTXOIDs: [],
            fundingTransactionID: String(repeating: "b", count: 64),
            step: .funded
        )
        draft.name = "Original Time Lock"
        XCTAssertTrue(store.saveTimeLockedSetupDraft(draft))

        store.recordOpened(id: draftID, profileID: profileID, at: openedAt)
        store.renameTimeLockedVault(id: draftID, to: "Renamed Time Lock")
        XCTAssertEqual(store.lastOpenedAt(id: draftID, profileID: profileID), openedAt)

        let relaunched = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(relaunched.lastOpenedAt(id: draftID, profileID: profileID), openedAt)
        XCTAssertEqual(relaunched.timeLockedSetupDraft(id: draftID)?.displayName, "Renamed Time Lock")
        XCTAssertFalse(relaunched.removeTimeLockedSetupDraft(id: draftID), "Funded time locks must not be deleted as drafts")
        XCTAssertEqual(relaunched.lastOpenedAt(id: draftID, profileID: profileID), openedAt)
    }

    func testCorruptProtectedVaultFileIsNotReplacedByLegacyData() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultCorrupt-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "protected-vault-state.json")
        let corrupt = Data("invalid vault JSON".utf8)
        try corrupt.write(to: file)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VaultCorrupt.\(UUID().uuidString)"))
        let store = ProtectedVaultStore(defaults: defaults,
                                        protectedStorage: ProtectedWalletStorage(directoryURL: root))
        XCTAssertNotNil(store.storageError)
        XCTAssertFalse(store.add(ProtectedVault(profileID: UUID(), amount: 1,
                                                approvedAddresses: ["kaspatest:approved"],
                                                delayDays: 1, delayHours: 0, delayMinutes: 0)))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testWalletImportDoesNotPublishProfileWhenProtectedSaveFails() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "WalletSaveFailure-\(UUID().uuidString)")
        try Data("not a directory".utf8).write(to: root)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "WalletSaveFailure.\(UUID().uuidString)"))
        let wallet = WalletStore(protectedStorage: ProtectedWalletStorage(directoryURL: root),
                                 defaults: defaults)
        let profile = WalletProfile(name: "Must Not Appear", kpub: "kpub-save-failure")
        XCTAssertFalse(wallet.add(profile))
        XCTAssertTrue(wallet.profiles.isEmpty)
        XCTAssertNil(wallet.selectedProfile)
    }

    func testRecoveryFileRejectsAnotherWallet() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "VaultWrongWallet-\(UUID().uuidString)", directoryHint: .isDirectory)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VaultWrongWallet.\(UUID().uuidString)"))
        let store = ProtectedVaultStore(defaults: defaults,
                                        protectedStorage: ProtectedWalletStorage(directoryURL: root))
        let original = WalletProfile(name: "Original", kpub: "kpub-one",
                                     network: KaspaNetwork.testnet10.rawValue)
        let other = WalletProfile(name: "Other", kpub: "kpub-two",
                                  network: KaspaNetwork.testnet10.rawValue)
        let document = try store.recoveryDocument(for: original)
        do {
            _ = try await store.restoreRecoveryDocument(document, for: other,
                                                        engine: KasSignerEngine())
            XCTFail("A vault recovery file must not load into another wallet.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not belong"))
        }
    }
}

@MainActor
final class UTXOBadgePersistenceTests: XCTestCase {
    private func utxo(_ id: String) -> WalletUTXO {
        WalletUTXO(
            txID: id, index: 0, amount: 100_000_000,
            scriptPublicKey: [], blockDAAScore: 1, covenantID: nil
        )
    }

    func testManualBadgeSurvivesReloadAndDefaultDoesNotReplaceIt() {
        let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("utxo-badges-\(UUID().uuidString)"))
        let defaults = UserDefaults(suiteName: "utxo-badges-\(UUID().uuidString)")!
        let profile = WalletProfile(name: "Wallet", kpub: "badge-test")
        let output = utxo("existing")
        let first = UTXOCoinControlStore(protectedStorage: storage, defaults: defaults)
        first.activate(profile: profile)
        first.applyDefaultKYCStatus(to: [output], defaultStatus: .kyc)
        first.setKYCStatus(.nonKYC, for: output)
        XCTAssertNil(first.persistenceAlert)

        let reloaded = UTXOCoinControlStore(protectedStorage: storage, defaults: defaults)
        reloaded.activate(profile: profile)
        reloaded.applyDefaultKYCStatus(to: [output, utxo("new")], defaultStatus: .kyc)
        XCTAssertEqual(reloaded.kycStatus(for: output), .nonKYC)
        XCTAssertEqual(reloaded.kycStatus(for: utxo("new")), .kyc)
    }

    func testFailedBadgeSaveLeavesPreviousValueAndShowsError() throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("utxo-badges-blocked-\(UUID().uuidString)")
        try Data().write(to: parent)
        let storage = ProtectedWalletStorage(directoryURL: parent)
        let defaults = UserDefaults(suiteName: "utxo-badges-\(UUID().uuidString)")!
        let store = UTXOCoinControlStore(protectedStorage: storage, defaults: defaults)
        let output = utxo("manual")
        store.activate(profile: WalletProfile(name: "Wallet", kpub: "badge-test"))
        store.setKYCStatus(.nonKYC, for: output)
        XCTAssertNil(store.kycStatus(for: output))
        XCTAssertNotNil(store.persistenceAlert)
    }

    func testUnreadableSavedBadgesBlockChanges() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("utxo-badges-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = WalletProfile(name: "Wallet", kpub: "badge-test")
        let profileID = profile.id
        try Data("invalid".utf8).write(to: directory.appendingPathComponent(
            "utxo-kyc-statuses-\(profileID.uuidString.lowercased()).json"
        ))
        let defaults = UserDefaults(suiteName: "utxo-badges-\(UUID().uuidString)")!
        let store = UTXOCoinControlStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: directory), defaults: defaults
        )
        let output = utxo("manual")
        store.activate(profile: profile)
        store.setKYCStatus(.nonKYC, for: output)
        XCTAssertNil(store.kycStatus(for: output))
        XCTAssertNotNil(store.persistenceAlert)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(
            "utxo-kyc-statuses-\(profileID.uuidString.lowercased()).json"
        )), Data("invalid".utf8))
    }
}

final class PortfolioCalculationsTests: XCTestCase {
    func testTimeLockedRefreshRecognizesOnlyAcceptedExactClaimSpend() {
        let fundingID = String(repeating: "a", count: 64)
        let claimID = String(repeating: "b", count: 64)
        let vaultAddress = "kaspatest:qvault"
        let destination = "kaspatest:qdestination"
        let claim = IndexedTransaction(
            transactionID: claimID,
            blockTime: nil,
            isAccepted: true,
            acceptingBlockTime: nil,
            acceptingBlockBlueScore: 123,
            inputs: [IndexedTransactionInput(
                previousOutpointHash: fundingID,
                previousOutpointIndex: 1,
                previousOutpointAddress: vaultAddress,
                previousOutpointAmount: 1_000_000
            )],
            outputs: [IndexedTransactionOutput(
                amount: 999_000,
                scriptPublicKeyAddress: destination
            )]
        )

        XCTAssertEqual(
            Testnet10TimeLockedClaimVerifier.confirmedClaimTransactionID(
                in: [claim],
                fundingTransactionID: fundingID,
                fundingOutputIndex: 1,
                destinationAddress: destination,
                amountSompi: 1_000_000,
                maximumFeeSompi: 10_000
            ),
            claimID
        )

        let unaccepted = IndexedTransaction(
            transactionID: claimID,
            blockTime: nil,
            isAccepted: false,
            acceptingBlockTime: nil,
            acceptingBlockBlueScore: nil,
            inputs: claim.inputs,
            outputs: claim.outputs
        )
        XCTAssertNil(Testnet10TimeLockedClaimVerifier.confirmedClaimTransactionID(
            in: [unaccepted], fundingTransactionID: fundingID,
            fundingOutputIndex: 1, destinationAddress: destination,
            amountSompi: 1_000_000, maximumFeeSompi: 10_000
        ))
    }

    func testTimeLockedRefreshRejectsWrongOutpointDestinationAndExcessiveFee() {
        let fundingID = String(repeating: "a", count: 64)
        let claimID = String(repeating: "b", count: 64)
        let transaction = IndexedTransaction(
            transactionID: claimID,
            blockTime: nil,
            isAccepted: true,
            acceptingBlockTime: nil,
            acceptingBlockBlueScore: 123,
            inputs: [IndexedTransactionInput(
                previousOutpointHash: String(repeating: "c", count: 64),
                previousOutpointIndex: 1,
                previousOutpointAddress: "kaspatest:qvault",
                previousOutpointAmount: 1_000_000
            )],
            outputs: [IndexedTransactionOutput(
                amount: 900_000,
                scriptPublicKeyAddress: "kaspatest:qother"
            )]
        )
        XCTAssertNil(Testnet10TimeLockedClaimVerifier.confirmedClaimTransactionID(
            in: [transaction], fundingTransactionID: fundingID,
            fundingOutputIndex: 1, destinationAddress: "kaspatest:qdestination",
            amountSompi: 1_000_000, maximumFeeSompi: 10_000
        ))
    }

    func testTransactionGraphRejectsMissingInputOrOutputLists() {
        let client = TransactionHistoryClient()
        let input = IndexedTransactionInput(
            previousOutpointAddress: "kaspa:qqqqqqqqq",
            previousOutpointAmount: 200
        )
        let output = IndexedTransactionOutput(
            amount: 190,
            scriptPublicKeyAddress: "kaspa:qqqqqqqqq"
        )

        func indexed(
            inputs: [IndexedTransactionInput]?,
            outputs: [IndexedTransactionOutput]?
        ) -> IndexedTransaction {
            IndexedTransaction(
                transactionID: "abc",
                blockTime: nil,
                isAccepted: nil,
                acceptingBlockTime: nil,
                acceptingBlockBlueScore: nil,
                inputs: inputs,
                outputs: outputs
            )
        }

        XCTAssertThrowsError(
            try client.makeTransactionGraph(indexed(inputs: nil, outputs: [output]), fallbackID: "abc")
        )
        XCTAssertThrowsError(
            try client.makeTransactionGraph(indexed(inputs: [input], outputs: nil), fallbackID: "abc")
        )
        let graph = try? client.makeTransactionGraph(
            indexed(inputs: [input], outputs: [output]),
            fallbackID: "abc"
        )
        XCTAssertEqual(graph?.feeSompi, 10)
    }

    func testGraphAddressFormatRejectsIncompleteAddresses() {
        XCTAssertFalse(TransactionGraphAddress.hasPlausibleFormat("kaspa:"))
        XCTAssertFalse(TransactionGraphAddress.hasPlausibleFormat("kaspa:qqqqqqqq"))
        XCTAssertFalse(TransactionGraphAddress.hasPlausibleFormat("kaspa:qqqqqqqqb"))
        XCTAssertFalse(TransactionGraphAddress.hasPlausibleFormat("https://example.com"))
        XCTAssertTrue(TransactionGraphAddress.hasPlausibleFormat("kaspa:qqqqqqqqq"))
    }

    @MainActor
    func testPartialGraphCacheRefreshesAndPersistsCompleteGraph() async {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("graph-cache-test-\(UUID().uuidString)")
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let cache = TransactionGraphCache(storage: storage)
        let profileID = UUID()
        let partial = TransactionGraphDetails(
            transactionID: "abc",
            inputs: [TransactionGraphInput(outpoint: "prior:0", address: nil, amountSompi: nil)],
            outputs: [TransactionGraphOutput(index: 0, address: "kaspa:qqqqqqqqq", amountSompi: 190)],
            feeSompi: nil
        )

        await cache.save([partial], profileID: profileID)
        XCTAssertTrue(cache.shouldRefresh(partial, profileID: profileID))
        await cache.save([partial], profileID: profileID, markRefreshed: true)
        XCTAssertFalse(cache.shouldRefresh(partial, profileID: profileID))

        let complete = TransactionGraphDetails(
            transactionID: "abc",
            inputs: [TransactionGraphInput(
                outpoint: "prior:0",
                address: "kaspa:qqqqqqqqq",
                amountSompi: 200
            )],
            outputs: partial.outputs,
            feeSompi: 10
        )
        await cache.save([complete], profileID: profileID)
        XCTAssertFalse(cache.shouldRefresh(complete, profileID: profileID))
        await cache.save([partial], profileID: profileID)
        let reloadedGraph = await TransactionGraphCache(storage: storage).graph(
            profileID: profileID,
            transactionID: "ABC"
        )
        XCTAssertEqual(reloadedGraph, complete)
    }

    @MainActor
    func testGraphCacheReadsEarlierDiskFormat() async {
        struct EarlierDiskCache: Encodable {
            let schemaVersion: Int
            let graphs: [String: TransactionGraphDetails]
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("graph-cache-legacy-test-\(UUID().uuidString)")
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let profileID = UUID()
        let graph = TransactionGraphDetails(
            transactionID: "abc",
            inputs: [],
            outputs: [TransactionGraphOutput(
                index: 0,
                address: "kaspa:qqqqqqqqq",
                amountSompi: 100
            )],
            feeSompi: nil
        )
        let name = "transaction-graphs-\(profileID.uuidString.lowercased()).json"
        XCTAssertTrue(storage.save(
            EarlierDiskCache(schemaVersion: 1, graphs: ["abc": graph]),
            fileName: name
        ))

        let loaded = await TransactionGraphCache(storage: storage).graph(
            profileID: profileID,
            transactionID: "abc"
        )
        XCTAssertEqual(loaded, graph)
    }

    @MainActor
    func testCopyToastShowsFirstAndLastSixCharacters() {
        let feedback = CopyFeedbackCenter()

        feedback.showCopied("kaspa:exampleaddress1234")

        XCTAssertEqual(feedback.message, "Address exampl...ss1234 copied")
    }

    func testCompactKpubPayloadAcceptsExactM5Format() throws {
        var raw = [UInt8](repeating: 0, count: 78)
        raw.replaceSubrange(0..<4, with: [0x03, 0x8f, 0x33, 0x2e])
        raw[4] = 3
        raw.replaceSubrange(9..<13, with: [0x80, 0x00, 0x00, 0x00])
        raw[45] = 0x02
        let payload = [UInt8(0x01)] + raw
        let payloadHex = payload.map { String(format: "%02x", $0) }.joined()

        XCTAssertEqual(
            try KpubQRPayload.rawKpubHex(from: payloadHex),
            raw.map { String(format: "%02x", $0) }.joined()
        )
    }

    func testCompactKpubPayloadRejectsPrivateOrUnknownFormats() {
        var raw = [UInt8](repeating: 0, count: 78)
        raw.replaceSubrange(0..<4, with: [0x03, 0x8f, 0x33, 0x2e])
        raw[4] = 3
        raw.replaceSubrange(9..<13, with: [0x80, 0x00, 0x00, 0x00])
        raw[45] = 0x02

        func hex(_ bytes: [UInt8]) -> String {
            bytes.map { String(format: "%02x", $0) }.joined()
        }

        XCTAssertThrowsError(
            try KpubQRPayload.rawKpubHex(from: hex([0x02] + raw))
        )

        var wrongVersion = raw
        wrongVersion[0] = 0x04
        XCTAssertThrowsError(
            try KpubQRPayload.rawKpubHex(from: hex([0x01] + wrongVersion))
        )

        XCTAssertThrowsError(
            try KpubQRPayload.rawKpubHex(
                from: hex([0x01] + Array(raw.dropLast()))
            )
        )
    }

    @MainActor
    func testCompactKpubUsesStandardBundledImporter() async throws {
        let engine = KasSignerEngine()
        _ = engine.attachedWebView()
        let raw =
            "038f332e" + "03" + "00000000" + "80000000" +
            String(repeating: "01", count: 32) +
            "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let canonicalKpub = try KpubQRPayload.canonicalKpub(
            from: "01" + raw
        )
        let imported = try await engine.importKpub(canonicalKpub)

        XCTAssertTrue(canonicalKpub.hasPrefix("kpub"))
        XCTAssertTrue(imported.kpub.hasPrefix("kpub"))
        XCTAssertFalse(imported.receiveAddresses.isEmpty)
        XCTAssertFalse(imported.changeAddresses.isEmpty)
    }

    @MainActor
    func testCompactKpubFramesReassembleOutOfOrderWithoutEarlyImport() async throws {
        let engine = KasSignerEngine()
        _ = engine.attachedWebView()
        let rawHex =
            "038f332e" + "03" + "00000000" + "80000000" +
            String(repeating: "01", count: 32) +
            "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let payloadHex = "01" + rawHex
        let payload = stride(from: 0, to: payloadHex.count, by: 2).map { offset in
            let start = payloadHex.index(payloadHex.startIndex, offsetBy: offset)
            let end = payloadHex.index(start, offsetBy: 2)
            return UInt8(payloadHex[start..<end], radix: 16)!
        }
        let digest = Array(SHA256.hash(data: Data(payload)))
        func frame(index: UInt8, fragment: ArraySlice<UInt8>) -> String {
            var bytes: [UInt8] = [0x4b, 0x51, 0x02, 0x02]
            bytes += digest[16..<24]
            bytes += [UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
            bytes += digest[0..<16]
            bytes += [index, 0x02, UInt8(fragment.count)]
            bytes += fragment
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let firstFrame = frame(index: 0, fragment: payload[0..<40])
        let secondFrame = frame(index: 1, fragment: payload[40..<79])

        try await engine.resetQRDecoder()
        let incomplete = try await engine.decodeQRFrame(secondFrame)
        XCTAssertNil(incomplete)
        let duplicate = try await engine.decodeQRFrame(secondFrame)
        XCTAssertNil(duplicate)
        let completed = try await engine.decodeQRFrame(firstFrame)

        XCTAssertEqual(completed, payloadHex)
        let canonical = try KpubQRPayload.canonicalKpub(
            from: XCTUnwrap(completed)
        )
        let imported = try await engine.importKpub(canonical)
        XCTAssertTrue(imported.kpub.hasPrefix("kpub"))
    }

    @MainActor
    func testStrictSignedReturnVerifierIsAvailableThroughBundledWebAssembly() async {
        let engine = KasSignerEngine()
        let firstWebView = engine.attachedWebView()
        // A valid canonical PSKB/relay isolates malformed signer returns from
        // the verifier's earlier original-transaction authentication gate.
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let original: String
        let relay: String
        do {
            let imported = try await engine.importKpub(KpubQRPayload.canonicalKpub(from: "01" + raw), network: .mainnet)
            let profile = WalletProfile(name: "Verifier fixture", kpub: imported.kpub, network: "mainnet",
                receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
            let descriptor = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
                destination: imported.receiveAddresses[2], locktimeDAA: 10000, nonceHex: "0303030303030303",
                scriptVersion: CovenantCreationPolicy.timeLockedScriptVersion)
            let key = descriptor.ownerPublicKey
            let bytes = stride(from: 0, to: key.count, by: 2).map { UInt8(key.dropFirst($0).prefix(2), radix: 16)! }
            let input = WalletUTXO(txID: String(repeating: "3", count: 64), index: 0, amount: 100_000_000,
                scriptPublicKey: [0x20] + bytes + [0xac], blockDAAScore: 1, covenantID: nil, derivationChain: "receive", derivationIndex: 0)
            let wire = try await engine.buildProtectedVaultFundingPSKB(profile: profile, selectedInputs: [input],
                vaultAddress: descriptor.vaultAddress, amountSompi: 50_000_000, feeSompi: 500_000,
                descriptorJSON: try XCTUnwrap(descriptor.fundingDescriptorJSON))
            original = try await engine.prepareNetworkSigningPSKB(wire, profile: profile, network: .mainnet)
            relay = try await engine.relayPSKBToKSPT(original)
        } catch {
            XCTFail("Could not construct canonical verifier fixture: \(error)")
            return
        }

        do {
            _ = try await engine.verifyAndMergeSignedKSPTIntoPSKB(
                signedKSPTHex: "00",
                originalRelayKSPTHex: relay,
                originalPSKBHex: original
            )
            XCTFail("Malformed KSPT input unexpectedly passed verification.")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("KSPT truncated:"), error.localizedDescription)
        }

        do {
            _ = try await engine.verifyAndMergeSignedKSPTIntoPSKB(
                signedKSPTHex: "4b5350540101",
                originalRelayKSPTHex: relay,
                originalPSKBHex: original
            )
            XCTFail("Truncated M5 KSPT v1 input unexpectedly passed verification.")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("KSPT truncated:"), error.localizedDescription)
        }

        let secondEngine = KasSignerEngine()
        let secondWebView = secondEngine.attachedWebView()
        do {
            _ = try await secondEngine.verifyAndMergeSignedKSPTIntoPSKB(
                signedKSPTHex: "00",
                originalRelayKSPTHex: relay,
                originalPSKBHex: original
            )
            XCTFail("Malformed KSPT input unexpectedly passed verification.")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("KSPT truncated:"), error.localizedDescription)
        }

        do {
            _ = try await engine.verifyAndMergeSignedKSPTIntoPSKB(signedKSPTHex: "00",
                originalRelayKSPTHex: "00", originalPSKBHex: "00")
            XCTFail("Invalid canonical transaction unexpectedly passed verification.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Not a PSKT/PSKB payload")
        }
        XCTAssertNotEqual(firstWebView.url, secondWebView.url)
    }

    func testVerifiedSignedPSKBGateArmsOnlyAfterAcceptance() {
        var gate = VerifiedSignedPSKBGate()
        XCTAssertFalse(gate.isArmed)
        XCTAssertNil(gate.payload)

        gate.accept("verified-pskb")

        XCTAssertTrue(gate.isArmed)
        XCTAssertEqual(gate.payload, "verified-pskb")
    }

    func testVerifiedSignedPSKBGateClearsPreviouslyAcceptedPayload() {
        var gate = VerifiedSignedPSKBGate()
        gate.accept("previously-verified-pskb")

        gate.clear()

        XCTAssertFalse(gate.isArmed)
        XCTAssertNil(gate.payload)
    }

    private let portfolioID = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testSompiFormattingUsesSelectedDecimalPlaces() {
        XCTAssertEqual(
            KasBalanceFormatter.string(fromSompi: 2_550_000_000, decimalPlaces: .zero),
            "26"
        )
        XCTAssertEqual(
            KasBalanceFormatter.string(fromSompi: 2_550_000_000, decimalPlaces: .two),
            "25.50"
        )
        XCTAssertEqual(
            KasBalanceFormatter.string(fromSompi: 2_500_000_000, decimalPlaces: .four),
            "25.0000"
        )
    }

    @MainActor
    func testBroadcastTransactionPublishesImmediately() {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: root.appending(path: "history", directoryHint: .isDirectory)
        )
        let profileID = UUID()
        let transactionID = String(repeating: "a", count: 64)

        store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: transactionID,
            destination: "kaspa:testdestination",
            amountSompi: 100_000_000,
            feeSompi: 1_000
        )

        XCTAssertEqual(store.pendingTransactions.count, 1)
        XCTAssertEqual(store.pendingTransactions.first?.transactionID, transactionID)
        XCTAssertTrue(store.transactions.contains {
            $0.profileID == profileID && $0.transactionID == transactionID
        })
    }

    @MainActor
    func testOutOfOrderChangeAddressIsMarkedUsedWithoutMovingCursorBackward() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let profileID = UUID()
        let changeAddresses = (0..<6).map { "kaspa:change-\($0)" }
        store.add(
            WalletProfile(
                id: profileID,
                name: "Change Address Test",
                kpub: "kpub-test",
                changeAddresses: changeAddresses,
                nextChangeIndex: 5
            )
        )

        store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: String(repeating: "d", count: 64),
            destination: "kaspa:destination",
            amountSompi: 100_000_000,
            feeSompi: 1_000,
            committedChangeIndices: [1]
        )

        XCTAssertTrue(
            store.isChangeAddressLocallyUsed(changeAddresses[1], profileID: profileID)
        )
        XCTAssertEqual(
            store.profiles.first(where: { $0.id == profileID })?.nextChangeIndex,
            5
        )

        if let index = store.profiles.firstIndex(where: { $0.id == profileID }) {
            store.remove(at: IndexSet(integer: index))
        }
    }

    @MainActor
    func testNonContiguousChangeAddressesAreAllMarkedUsedAndAdvanceCursor() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let profileID = UUID()
        let changeAddresses = (0..<6).map { "kaspa:change-\($0)" }
        store.add(
            WalletProfile(
                id: profileID,
                name: "Multiple Change Address Test",
                kpub: "kpub-test",
                changeAddresses: changeAddresses,
                nextChangeIndex: 1
            )
        )

        let recorded = store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: String(repeating: "e", count: 64),
            destination: "kaspa:destination",
            amountSompi: 100_000_000,
            feeSompi: 1_000,
            committedChangeIndices: [1, 3, 5]
        )

        XCTAssertTrue(recorded)
        XCTAssertTrue(store.isChangeAddressLocallyUsed(changeAddresses[1], profileID: profileID))
        XCTAssertTrue(store.isChangeAddressLocallyUsed(changeAddresses[3], profileID: profileID))
        XCTAssertTrue(store.isChangeAddressLocallyUsed(changeAddresses[5], profileID: profileID))
        XCTAssertFalse(store.isChangeAddressLocallyUsed(changeAddresses[2], profileID: profileID))
        XCTAssertFalse(store.isChangeAddressLocallyUsed(changeAddresses[4], profileID: profileID))
        XCTAssertEqual(
            store.profiles.first(where: { $0.id == profileID })?.nextChangeIndex,
            6
        )
    }

    @MainActor
    func testInvalidChangeIndexRejectsBroadcastRecordWithoutPartialMarking() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let profileID = UUID()
        let changeAddresses = (0..<3).map { "kaspa:change-\($0)" }
        store.add(
            WalletProfile(
                id: profileID,
                name: "Invalid Change Address Test",
                kpub: "kpub-test",
                changeAddresses: changeAddresses,
                nextChangeIndex: 0
            )
        )

        let recorded = store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: String(repeating: "f", count: 64),
            destination: "kaspa:destination",
            amountSompi: 100_000_000,
            feeSompi: 1_000,
            committedChangeIndices: [0, 4]
        )

        XCTAssertFalse(recorded)
        XCTAssertFalse(store.isChangeAddressLocallyUsed(changeAddresses[0], profileID: profileID))
        XCTAssertEqual(
            store.profiles.first(where: { $0.id == profileID })?.nextChangeIndex,
            0
        )
    }

    func testAutoSplitPreservesExactTotalAndMinimumAcrossRepeatedRuns() throws {
        let minimum: UInt64 = 66_900
        let available: UInt64 = 42_000_000_000
        let outputs = (0..<4).map {
            PlannedChangeOutput(
                addressIndex: $0,
                address: "kaspa:change-\($0)",
                amountSompi: 0
            )
        }

        for _ in 0..<128 {
            let split = try ChangeOutputPlanner.autoSplit(
                availableChangeSompi: available,
                selectedOutputs: outputs,
                minimumOutputSompi: minimum
            )

            XCTAssertEqual(split.count, outputs.count)
            XCTAssertTrue(split.allSatisfy { $0.amountSompi >= minimum })
            XCTAssertEqual(
                split.reduce(UInt64(0)) { $0 + $1.amountSompi },
                available
            )
        }
    }

    func testAutoSplitRejectsDuplicateAddresses() {
        let outputs = [
            PlannedChangeOutput(
                addressIndex: 0,
                address: "kaspa:duplicate",
                amountSompi: 0
            ),
            PlannedChangeOutput(
                addressIndex: 1,
                address: " KASPA:DUPLICATE ",
                amountSompi: 0
            )
        ]

        XCTAssertThrowsError(
            try ChangeOutputPlanner.autoSplit(
                availableChangeSompi: 1_000_000,
                selectedOutputs: outputs,
                minimumOutputSompi: 66_900
            )
        ) { error in
            XCTAssertEqual(
                error as? ChangeOutputPlanningError,
                .duplicateAddress
            )
        }
    }

    func testAutoSplitRejectsInsufficientChangeWithoutOverflow() {
        let outputs = (0..<4).map {
            PlannedChangeOutput(
                addressIndex: $0,
                address: "kaspa:change-\($0)",
                amountSompi: 0
            )
        }

        XCTAssertThrowsError(
            try ChangeOutputPlanner.autoSplit(
                availableChangeSompi: 267_599,
                selectedOutputs: outputs,
                minimumOutputSompi: 66_900
            )
        ) { error in
            XCTAssertEqual(
                error as? ChangeOutputPlanningError,
                .insufficientChange
            )
        }
    }

    @MainActor
    func testBroadcastToOwnedReceiveAddressMarksItUsedImmediately() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let profileID = UUID()
        let receiveAddress = "kaspa:owned-receive-address"
        store.add(
            WalletProfile(
                id: profileID,
                name: "Receive Address Test",
                kpub: "kpub-test",
                receiveAddresses: [receiveAddress]
            )
        )

        store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: String(repeating: "e", count: 64),
            destination: receiveAddress,
            amountSompi: 100_000_000,
            feeSompi: 1_000
        )

        XCTAssertTrue(
            store.isReceiveAddressLocallyUsed(receiveAddress, profileID: profileID)
        )

        if let index = store.profiles.firstIndex(where: { $0.id == profileID }) {
            store.remove(at: IndexSet(integer: index))
        }
    }

    @MainActor
    func testKnownWalletBroadcastPreservesInternalTransferAmountWhenConfirmed() {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: root.appending(path: "history", directoryHint: .isDirectory)
        )
        let profileID = UUID()
        let internalAddress = "kaspa:internal"
        let transactionID = String(repeating: "b", count: 64)
        let profile = WalletProfile(
            id: profileID,
            name: "Internal Transfer Test",
            kpub: "kpub-test",
            receiveAddresses: [internalAddress]
        )
        store.add(profile)

        store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: transactionID,
            destination: internalAddress,
            amountSompi: 250_000_000,
            feeSompi: 1_000
        )

        XCTAssertEqual(store.pendingTransactions.first?.kind, .internalTransfer)
        XCTAssertEqual(store.pendingTransactions.first?.destination, "Internal Transfer")
        XCTAssertEqual(store.pendingTransactions.first?.amountSompi, 250_000_000)

        store.mergeSyncedTransactions(
            [
                WalletTransaction(
                    profileID: profileID,
                    transactionID: transactionID,
                    destination: "Self transfer",
                    amountSompi: 0,
                    feeSompi: 1_000,
                    broadcastAt: Date(),
                    direction: .sent,
                    status: .confirmed
                )
            ],
            profileID: profileID
        )

        let confirmed = store.transactions.first { $0.transactionID == transactionID }
        XCTAssertEqual(confirmed?.kind, .internalTransfer)
        XCTAssertEqual(confirmed?.destination, "Internal Transfer")
        XCTAssertEqual(confirmed?.amountSompi, 250_000_000)
        XCTAssertEqual(confirmed?.status, .confirmed)
    }

    @MainActor
    func testLocallyBroadcastTransferToUncachedWalletAddressBecomesInternalWhenConfirmed() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let profileID = UUID()
        let transactionID = String(repeating: "c", count: 64)
        let profile = WalletProfile(
            id: profileID,
            name: "Uncached Internal Transfer Test",
            kpub: "kpub-test"
        )
        store.add(profile)

        store.recordBroadcastedTransaction(
            profileID: profileID,
            transactionID: transactionID,
            destination: "kaspa:uncached-wallet-address",
            amountSompi: 375_000_000,
            feeSompi: 1_000
        )

        XCTAssertTrue(store.transactions.contains {
            $0.transactionID == transactionID && $0.amountSompi == 375_000_000
        })

        store.mergeResolvedTransactions(
            [
                WalletTransaction(
                    profileID: profileID,
                    transactionID: transactionID,
                    destination: "Self transfer",
                    amountSompi: 0,
                    feeSompi: 1_000,
                    broadcastAt: Date(),
                    direction: .sent,
                    status: .confirmed
                )
            ],
            profileID: profileID
        )

        let confirmed = store.transactions.first { $0.transactionID == transactionID }
        XCTAssertEqual(confirmed?.kind, .internalTransfer)
        XCTAssertEqual(confirmed?.destination, "Internal Transfer")
        XCTAssertEqual(confirmed?.amountSompi, 375_000_000)
        XCTAssertEqual(confirmed?.status, .confirmed)
    }

    @MainActor
    func testAddedUTXOTransactionPublishesImmediately() {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: root.appending(path: "history", directoryHint: .isDirectory)
        )
        let profileID = UUID()
        let transactionID = String(repeating: "b", count: 64)

        store.recordObservedUTXOTransactions(
            profileID: profileID,
            addedUTXOs: [
                WalletUTXO(
                    txID: transactionID,
                    index: 0,
                    amount: 75_000_000,
                    scriptPublicKey: [],
                    blockDAAScore: 1,
                    covenantID: nil
                ),
                WalletUTXO(
                    txID: transactionID,
                    index: 1,
                    amount: 25_000_000,
                    scriptPublicKey: [],
                    blockDAAScore: 1,
                    covenantID: nil
                )
            ]
        )

        let transaction = store.transactions.first {
            $0.profileID == profileID && $0.transactionID == transactionID
        }
        XCTAssertEqual(transaction?.amountSompi, 100_000_000)
        XCTAssertEqual(transaction?.direction, .received)
        XCTAssertEqual(transaction?.status, .checking)
        XCTAssertEqual(transaction?.confirmationPresentation(currentBlueScore: 1000), .checking)
        XCTAssertNil(transaction?.acceptingBlockBlueScore)
        XCTAssertEqual(store.pendingTransactions.map(\.transactionID), [transactionID])
    }

    func testMultipleBuysUseWeightedAverageCost() {
        let summary = PortfolioHoldingSummary(transactions: [
            transaction(.buy, amount: 100, price: 0.02, offset: 0),
            transaction(.buy, amount: 300, price: 0.04, offset: 60)
        ])

        XCTAssertEqual(summary.holdings, 400, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 14, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 14, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.averageCost!, 0.035, accuracy: 0.000_000_01)
    }

    func testBuyFeeDoesNotChangeCMCCostBasis() {
        let summary = PortfolioHoldingSummary(transactions: [
            transaction(.buy, amount: 100, price: 0.02, fee: 0.50, offset: 0)
        ])

        XCTAssertEqual(summary.holdings, 100, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 2, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 2, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.averageCost!, 0.02, accuracy: 0.000_000_01)
    }

    func testPartialSellRemovesWeightedAverageCost() {
        let summary = PortfolioHoldingSummary(transactions: [
            transaction(.buy, amount: 100, price: 0.02, offset: 0),
            transaction(.buy, amount: 300, price: 0.04, offset: 60),
            transaction(.sell, amount: 100, price: 0.05, offset: 120)
        ])

        XCTAssertEqual(summary.holdings, 300, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 14, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 10.5, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.averageCost!, 0.035, accuracy: 0.000_000_01)
    }

    func testTransferOutRemovesProportionalBasisWithoutCreatingPurchaseCost() {
        let summary = PortfolioHoldingSummary(transactions: [
            transaction(.buy, amount: 100, price: 0.03, offset: 0),
            transaction(.transferIn, amount: 50, price: 0.20, offset: 60),
            transaction(.transferOut, amount: 25, price: 0.50, offset: 120)
        ])

        XCTAssertEqual(summary.holdings, 125, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 3, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 2.5, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.averageCost!, 0.03, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.totalTransferredIn, 50, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.totalTransferredOut, 25, accuracy: 0.000_000_01)
    }

    func testOversellCannotCreateNegativeHoldingsOrCostBasis() {
        let summary = PortfolioHoldingSummary(transactions: [
            transaction(.buy, amount: 10, price: 0.03, offset: 0),
            transaction(.sell, amount: 20, price: 0.05, offset: 60)
        ])

        XCTAssertEqual(summary.holdings, 0, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 0.3, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 0, accuracy: 0.000_000_01)
    }

    func testTransferOutCannotMakeLaterHoldingsDisappear() {
        let summary = PortfolioHoldingSummary(transactions: [
            transaction(.transferOut, amount: 20, price: 0, offset: 0),
            transaction(.transferIn, amount: 10, price: 0, offset: 60)
        ])

        XCTAssertEqual(summary.holdings, 10, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 0, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 0, accuracy: 0.000_000_01)
    }

    func testEqualTimestampsUseCreationOrder() {
        let sameTimestamp = baseDate
        let sellFirst = PortfolioTransaction(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            portfolioID: portfolioID,
            type: PortfolioTransactionType.sell.rawValue,
            kasAmount: 10,
            kasPriceUSD: 0.04,
            timestamp: sameTimestamp,
            notes: "",
            createdAt: sameTimestamp
        )
        let buySecond = PortfolioTransaction(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            portfolioID: portfolioID,
            type: PortfolioTransactionType.buy.rawValue,
            kasAmount: 10,
            kasPriceUSD: 0.02,
            timestamp: sameTimestamp,
            notes: "",
            createdAt: sameTimestamp.addingTimeInterval(1)
        )

        let summary = PortfolioHoldingSummary(transactions: [buySecond, sellFirst])
        XCTAssertLessThan(sellFirst.createdAt, buySecond.createdAt)
        XCTAssertEqual(
            [buySecond, sellFirst].sorted(by: PortfolioTransactionOrder.ascending).map(\.type),
            [PortfolioTransactionType.sell.rawValue, PortfolioTransactionType.buy.rawValue]
        )
        XCTAssertEqual(summary.holdings, 10, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.costBasis, 0.2, accuracy: 0.000_000_01)
        XCTAssertEqual(summary.remainingCostBasis, 0.2, accuracy: 0.000_000_01)
    }

    func testChartStartsAtFirstTransactionAndNotBefore() {
        let prices = [
            price(0.01, offset: 0),
            price(0.02, offset: 100),
            price(0.03, offset: 200)
        ]
        let buy = transaction(.buy, amount: 100, price: 0.02, offset: 50)

        let points = PortfolioChartBuilder.points(transactions: [buy], prices: prices)

        XCTAssertEqual(points.first?.timestamp, buy.timestamp)
        XCTAssertEqual(points.first!.valueUSD, 1.5, accuracy: 0.000_000_01)
        XCTAssertTrue(points.allSatisfy { $0.timestamp >= buy.timestamp })
    }

    func testChartNeverStartsBeforeEarliestPrice() {
        let transactionBeforeHistory = transaction(
            .buy,
            amount: 100,
            price: 0.005,
            offset: -10_000
        )
        let prices = [
            price(0.01, offset: 0),
            price(0.02, offset: 100)
        ]

        let points = PortfolioChartBuilder.points(
            transactions: [transactionBeforeHistory],
            prices: prices
        )

        XCTAssertEqual(points.first?.timestamp, prices.first?.timestamp)
        XCTAssertTrue(points.allSatisfy { $0.timestamp >= prices[0].timestamp })
    }

    func testChartAppliesTransactionsAtTheirHistoricalTimes() {
        let points = PortfolioChartBuilder.points(
            transactions: [
                transaction(.buy, amount: 100, price: 0.01, offset: -10),
                transaction(.sell, amount: 40, price: 0.03, offset: 150)
            ],
            prices: [
                price(0.02, offset: 0),
                price(0.03, offset: 100),
                price(0.04, offset: 200)
            ]
        )

        XCTAssertEqual(points.count, 5)
        for (actual, expected) in zip(points.map(\.valueUSD), [2, 3, 3.5, 2.1, 2.4]) {
            XCTAssertEqual(actual, expected, accuracy: 0.000001)
        }
        XCTAssertEqual(points[2].timestamp, baseDate.addingTimeInterval(150))
        XCTAssertEqual(points[3].timestamp, baseDate.addingTimeInterval(150))
        XCTAssertEqual(points[2].phase, .beforeTransaction)
        XCTAssertEqual(points[3].phase, .afterTransaction)
    }

    func testChartValueDomainFollowsRealSpreadInsteadOfPortfolioMagnitude() {
        let points = [
            PortfolioChartPoint(timestamp: baseDate, valueUSD: 1_000),
            PortfolioChartPoint(timestamp: baseDate.addingTimeInterval(60), valueUSD: 1_010)
        ]

        let domain = PortfolioChartBuilder.valueDomain(for: points)

        XCTAssertEqual(domain.lowerBound, 998.8, accuracy: 0.000_000_01)
        XCTAssertEqual(domain.upperBound, 1_011.2, accuracy: 0.000_000_01)
    }

    func testChartValueDomainDoesNotForceOneDollarRangeForSmallPortfolio() {
        let points = [
            PortfolioChartPoint(timestamp: baseDate, valueUSD: 0.10),
            PortfolioChartPoint(timestamp: baseDate.addingTimeInterval(60), valueUSD: 0.11)
        ]

        let domain = PortfolioChartBuilder.valueDomain(for: points)

        XCTAssertLessThan(domain.upperBound - domain.lowerBound, 0.02)
        XCTAssertGreaterThan(domain.upperBound, 0.11)
        XCTAssertLessThan(domain.lowerBound, 0.10)
    }

    func testDownsamplingPreservesEndpointsAndExtremes() {
        let points = (0..<20).map { index in
            PortfolioChartPoint(
                timestamp: baseDate.addingTimeInterval(Double(index)),
                valueUSD: index == 9 ? 1_000 : Double(index)
            )
        }

        let sampled = PortfolioChartBuilder.downsampled(points, maximumCount: 8)

        XCTAssertEqual(sampled.first, points.first)
        XCTAssertEqual(sampled.last, points.last)
        XCTAssertTrue(sampled.contains(where: { $0.valueUSD == 1_000 }))
    }

    func testBundledHistoryParserValidatesAndOrdersCandles() throws {
        let csv = """
        timestamp,open,high,low,close
        2022-06-02T23:59:59.999Z,0.2,0.4,0.1,0.3
        2022-06-01T23:59:59.999Z,0.1,0.3,0.05,0.2
        """

        let candles = try HistoricalPriceCacheStore.parseBundledCSV(Data(csv.utf8))

        XCTAssertEqual(candles.count, 2)
        XCTAssertLessThan(candles[0].timestamp, candles[1].timestamp)
        XCTAssertEqual(candles[0].closeUSD, 0.2, accuracy: 0.000_000_01)
    }

    func testBundledHistoryParserRejectsDuplicateTimestamps() {
        let csv = """
        timestamp,open,high,low,close
        2022-06-01T23:59:59.999Z,0.1,0.3,0.05,0.2
        2022-06-01T23:59:59.999Z,0.1,0.3,0.05,0.2
        """

        XCTAssertThrowsError(
            try HistoricalPriceCacheStore.parseBundledCSV(Data(csv.utf8))
        )
    }

    func testPackagedHistoryHasExpectedHardBoundary() throws {
        let candles = try HistoricalPriceCacheStore.bundledCandles()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        XCTAssertEqual(candles.count, 1_535)
        XCTAssertEqual(
            candles.first?.timestamp,
            formatter.date(from: "2022-06-01T23:59:59.999Z")
        )
        XCTAssertEqual(
            candles.last?.timestamp,
            formatter.date(from: "2026-08-13T23:59:59.999Z")
        )
    }

    func testHistoricalDiskCacheRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("history.json")
        let cache = HistoricalPriceDiskCache(
            schemaVersion: HistoricalPriceCacheStore.schemaVersion,
            bundledVersion: HistoricalPriceCacheStore.bundledVersion,
            dailyCandles: [
                DailyPriceCandle(
                    timestamp: baseDate,
                    openUSD: 0.01,
                    highUSD: 0.03,
                    lowUSD: 0.005,
                    closeUSD: 0.02
                )
            ],
            hourlyPoints: [price(0.025, offset: 60)],
            lastRefreshAttemptDayUTC: "2026-08-14"
        )

        try HistoricalPriceCacheStore.save(cache, to: url)
        XCTAssertEqual(HistoricalPriceCacheStore.load(from: url), cache)
    }

    func testPortfolioCSVImportParsesQuotedAmountsAndFixedTimezone() throws {
        let csv = """
        Date (UTC-4:00),Token,Type,Price (USD),Amount,Total value (USD),Fee,Fee Currency,Notes
        "2026-03-04 11:40:00","KAS","buy","0.03202","1,178.32","37.73","0.","USD","Fold rewards, converted"
        """
        let now = ISO8601DateFormatter().date(from: "2026-08-14T12:00:00Z")!

        let preview = try PortfolioCSVImporter.preview(
            data: Data(csv.utf8),
            fileName: "transactions.csv",
            portfolioID: portfolioID,
            existingTransactions: [],
            now: now
        )

        XCTAssertEqual(preview.transactions.count, 1)
        XCTAssertEqual(preview.transactions[0].kasAmount, 1_178.32, accuracy: 0.000_000_01)
        XCTAssertEqual(preview.transactions[0].kasPriceUSD, 0.03202, accuracy: 0.000_000_01)
        XCTAssertEqual(preview.transactions[0].notes, "Fold rewards, converted")
        XCTAssertEqual(
            preview.transactions[0].timestamp,
            ISO8601DateFormatter().date(from: "2026-03-04T15:40:00Z")
        )
        XCTAssertTrue(preview.issues.isEmpty)
    }

    func testPortfolioCSVImportSkipsExistingAndFileDuplicates() throws {
        let csv = """
        Date (UTC-4:00),Token,Type,Price (USD),Amount,Total value (USD),Fee,Fee Currency,Notes
        2026-06-02 22:30:00,KAS,buy,0.02888,687.02,19.84,0,USD,Fold rewards
        2026-06-02 22:30:00,KAS,buy,0.02888,687.02,19.84,0,USD,Fold rewards
        """
        let timestamp = ISO8601DateFormatter().date(from: "2026-06-03T02:30:00Z")!
        let existing = PortfolioTransaction(
            portfolioID: portfolioID,
            type: PortfolioTransactionType.buy.rawValue,
            kasAmount: 687.02,
            kasPriceUSD: 0.02888,
            timestamp: timestamp,
            notes: "Fold rewards"
        )

        let preview = try PortfolioCSVImporter.preview(
            data: Data(csv.utf8),
            fileName: "transactions.csv",
            portfolioID: portfolioID,
            existingTransactions: [existing],
            now: ISO8601DateFormatter().date(from: "2026-08-14T12:00:00Z")!
        )

        XCTAssertTrue(preview.transactions.isEmpty)
        XCTAssertEqual(preview.duplicateCount, 2)
        XCTAssertTrue(preview.issues.isEmpty)
    }

    func testPortfolioCSVImportAcceptsFeeAndRejectsOversell() throws {
        let csv = """
        Date (UTC-4:00),Token,Type,Price (USD),Amount,Total value (USD),Fee,Fee Currency,Notes
        2026-06-01 12:00:00,KAS,buy,0.03,10,0.30,0,USD,
        2026-06-02 12:00:00,KAS,sell,0.04,20,0.80,0,USD,
        2026-06-03 12:00:00,KAS,buy,0.05,10,0.50,1,USD,
        """

        let preview = try PortfolioCSVImporter.preview(
            data: Data(csv.utf8),
            fileName: "transactions.csv",
            portfolioID: portfolioID,
            existingTransactions: [],
            now: ISO8601DateFormatter().date(from: "2026-08-14T12:00:00Z")!
        )

        XCTAssertEqual(preview.transactions.count, 2)
        XCTAssertEqual(preview.transactions[0].type, .buy)
        XCTAssertEqual(preview.transactions[1].feeUSD, 1)
        XCTAssertEqual(preview.issues.count, 1)
        XCTAssertTrue(preview.issues.contains { $0.message.contains("exceeds holdings") })
    }

    func testPortfolioCSVImportAcceptsCMCTransfersWithoutPurchasePriceOrFee() throws {
        let csv = """
        Date (UTC-4:00),Token,Type,Price (USD),Amount,Total value (USD),Fee,Fee Currency,Notes
        2026-07-05 12:00:00,KAS,transferIn,0,250,7.729,,,Received
        2026-07-05 13:00:00,KAS,transferOut,0,250,7.765,0,KAS,Sent
        """

        let preview = try PortfolioCSVImporter.preview(
            data: Data(csv.utf8),
            fileName: "cmc-transfers.csv",
            portfolioID: portfolioID,
            existingTransactions: [],
            now: ISO8601DateFormatter().date(from: "2026-08-14T12:00:00Z")!
        )

        XCTAssertEqual(preview.transactions.count, 2)
        XCTAssertEqual(preview.transactions[0].type, .transferIn)
        XCTAssertEqual(preview.transactions[0].kasPriceUSD, 7.729 / 250, accuracy: 0.000_000_01)
        XCTAssertEqual(preview.transactions[1].type, .transferOut)
        XCTAssertEqual(preview.transactions[1].kasPriceUSD, 7.765 / 250, accuracy: 0.000_000_01)
        XCTAssertTrue(preview.issues.isEmpty)
    }

    func testPortfolioCSVImportIdentifiesRenamedNumbersDocument() {
        var data = Data([0x50, 0x4b, 0x03, 0x04])
        data.append(Data("Index/Document.iwa".utf8))

        XCTAssertThrowsError(
            try PortfolioCSVImporter.preview(
                data: data,
                fileName: "renamed.csv",
                portfolioID: portfolioID,
                existingTransactions: []
            )
        ) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "This is an Apple Numbers document, not a CSV. In Numbers, choose Export → CSV, then try again."
            )
        }
    }

    func testPortfolioCSVImportParsesNumbersExportCRLFLineEndings() throws {
        let csv = [
            "Date (UTC-4:00),Token,Type,Price (USD),Amount,Total value (USD),Fee,Fee Currency,Notes",
            "2026-08-01 01:25:00,KAS,buy,0.02729,\"1,054.59\",28.78,0,USD,$30 worth of card cash back for KAS"
        ].joined(separator: "\r\n")

        let preview = try PortfolioCSVImporter.preview(
            data: Data(csv.utf8),
            fileName: "numbers-export.csv",
            portfolioID: portfolioID,
            existingTransactions: [],
            now: ISO8601DateFormatter().date(from: "2026-08-14T12:00:00Z")!
        )

        XCTAssertEqual(preview.transactions.count, 1)
        XCTAssertEqual(preview.transactions[0].kasAmount, 1_054.59, accuracy: 0.000_001)
        XCTAssertTrue(preview.issues.isEmpty)
    }

    func testPortfolioCSVExportRoundTripsTransactionsAndEscapesNotes() throws {
        let portfolioID = UUID()
        let later = PortfolioTransaction(
            portfolioID: portfolioID,
            type: PortfolioTransactionType.sell.rawValue,
            kasAmount: 25.5,
            kasPriceUSD: 0.12345678,
            timestamp: ISO8601DateFormatter().date(from: "2026-08-14T16:30:00Z")!,
            notes: "Partial sale, \"summer\"\nlot",
            feeUSD: 1.25
        )
        let earlier = PortfolioTransaction(
            portfolioID: portfolioID,
            type: PortfolioTransactionType.buy.rawValue,
            kasAmount: 100,
            kasPriceUSD: 0.10,
            timestamp: ISO8601DateFormatter().date(from: "2026-08-13T14:00:00Z")!,
            notes: "First lot"
        )

        let exportedData = PortfolioCSVExporter.data(transactions: [later, earlier])
        let exportedText = String(decoding: exportedData, as: UTF8.self)
        XCTAssertTrue(exportedText.hasPrefix("\u{feff}Date (UTC-4:00),Coin,Type"))
        let exportedRows = exportedText.components(separatedBy: "\r\n")
        XCTAssertTrue(exportedRows[1].hasPrefix("2026-08-14 12:30:00"))
        XCTAssertTrue(exportedRows[2].hasPrefix("2026-08-13 10:00:00"))

        let preview = try PortfolioCSVImporter.preview(
            data: exportedData,
            fileName: "export.csv",
            portfolioID: portfolioID,
            existingTransactions: [],
            now: ISO8601DateFormatter().date(from: "2026-08-15T12:00:00Z")!
        )

        XCTAssertEqual(preview.transactions.count, 2)
        XCTAssertEqual(preview.transactions.map(\.type), [.sell, .buy])
        XCTAssertEqual(preview.transactions[0].notes, "Partial sale, \"summer\"\nlot")
        XCTAssertEqual(preview.transactions[0].feeUSD, 1.25, accuracy: 0.000_001)
        XCTAssertTrue(preview.issues.isEmpty)
    }

    func testPortfolioCSVExportCreatesNativeFriendlyFileName() {
        let date = ISO8601DateFormatter().date(from: "2026-08-18T12:00:00Z")!
        XCTAssertEqual(
            PortfolioCSVExporter.suggestedFileName(portfolioName: "Long Term / Wallet", date: date),
            "KasSigner-Long-Term-Wallet-Transactions-2026-08-18"
        )
    }

    func testWalletTransactionCSVExportUsesLocalDatesAndEscapesNotes() {
        let timeZone = TimeZone(secondsFromGMT: -4 * 60 * 60)!
        let earlier = WalletTransactionCSVRecord(
            timestamp: ISO8601DateFormatter().date(from: "2026-08-20T03:40:00Z")!,
            kind: .received,
            priceUSD: 0.029,
            amountKas: 9.85,
            notes: "Gift, \"summer\"\nwallet"
        )
        let later = WalletTransactionCSVRecord(
            timestamp: ISO8601DateFormatter().date(from: "2026-08-21T15:11:00Z")!,
            kind: .sent,
            priceUSD: 0.03,
            amountKas: 28,
            notes: "Payment"
        )

        let data = WalletTransactionCSVExporter.data(
            records: [later, earlier],
            timeZone: timeZone
        )
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertTrue(text.hasPrefix("\u{feff}Date (Local Time),Coin,Type,Price (USD),Amount (KAS),Value (USD),Notes\r\n"))
        XCTAssertTrue(text.contains("2026-08-19 23:40:00 -04:00,KAS,Received,0.029,9.85,0.28565"))
        XCTAssertTrue(text.contains("2026-08-21 11:11:00 -04:00,KAS,Sent,0.03,28,0.84,Payment"))
        XCTAssertTrue(text.contains("\"Gift, \"\"summer\"\"\nwallet\""))
        XCTAssertLessThan(
            text.range(of: "Sent")!.lowerBound,
            text.range(of: "Received")!.lowerBound
        )
    }

    func testWalletTransactionCSVExportCreatesWalletSpecificFileName() {
        let date = ISO8601DateFormatter().date(from: "2026-08-21T12:00:00Z")!
        XCTAssertEqual(
            WalletTransactionCSVExporter.suggestedFileName(
                walletName: "Cold / Savings Wallet",
                date: date
            ),
            "KasSigner-Cold-Savings-Wallet-Transactions-2026-08-21"
        )
    }

    func testWalletTransactionCSVExportIncludesInternalTransferValue() {
        let record = WalletTransactionCSVRecord(
            timestamp: ISO8601DateFormatter().date(from: "2026-08-21T15:11:00Z")!,
            kind: .internalTransfer,
            priceUSD: 0.03,
            amountKas: 250,
            notes: "Moved to savings"
        )

        let text = String(
            decoding: WalletTransactionCSVExporter.data(records: [record]),
            as: UTF8.self
        )
        XCTAssertTrue(text.contains(",KAS,Internal Transfer,0.03,250,7.5,Moved to savings"))
    }

    func testLegacyTransactionWithoutAcceptanceEvidenceDecodesAsChecking() throws {
        struct LegacyTransaction: Encodable {
            let id: UUID
            let profileID: UUID
            let transactionID: String
            let destination: String
            let amountSompi: UInt64
            let feeSompi: UInt64
            let broadcastAt: Date
        }

        let legacy = LegacyTransaction(
            id: UUID(),
            profileID: UUID(),
            transactionID: String(repeating: "a", count: 64),
            destination: "kaspa:destination",
            amountSompi: 100,
            feeSompi: 2,
            broadcastAt: baseDate
        )
        let decoded = try JSONDecoder().decode(
            WalletTransaction.self,
            from: JSONEncoder().encode(legacy)
        )

        XCTAssertEqual(decoded.direction, .sent)
        XCTAssertEqual(decoded.kind, .sent)
        XCTAssertEqual(decoded.status, .checking)
        XCTAssertNil(decoded.acceptingBlockBlueScore)
    }

    func testTransactionConfirmationCountUsesTwoHundredFiftyConfirmationThreshold() {
        let transaction = WalletTransaction(
            profileID: UUID(),
            transactionID: String(repeating: "a", count: 64),
            destination: "kaspa:destination",
            amountSompi: 100_000_000,
            feeSompi: 1_000,
            broadcastAt: Date(),
            direction: .sent,
            status: .confirmed,
            acceptingBlockBlueScore: 1_000
        )

        XCTAssertEqual(transaction.confirmationCount(currentBlueScore: 1_000), 0)
        XCTAssertEqual(transaction.confirmationCount(currentBlueScore: 1_249), 249)
        XCTAssertEqual(transaction.confirmationCount(currentBlueScore: 1_250), 250)
        XCTAssertTrue(transaction.needsConfirmationUpdates(currentBlueScore: 1_249))
        XCTAssertFalse(transaction.needsConfirmationUpdates(currentBlueScore: 1_250))
        XCTAssertEqual(
            transaction.confirmationPresentation(currentBlueScore: nil),
            .checking
        )
        XCTAssertEqual(
            transaction.confirmationPresentation(currentBlueScore: 1_249),
            .count(249)
        )
        XCTAssertEqual(
            transaction.confirmationPresentation(currentBlueScore: 1_250),
            .confirmed
        )
        XCTAssertEqual(
            transaction.confirmationPresentation(
                currentBlueScore: 1_250
            ),
            .confirmed
        )
    }

    @MainActor
    func testCachedVirtualBlueScoreIsAvailableBeforeNetworkRefresh() throws {
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let previousSession = WalletSyncService(defaults: defaults)
        previousSession.rememberVirtualBlueScore(1_250)
        previousSession.rememberVirtualBlueScore(1_249)
        XCTAssertEqual(
            defaults.string(forKey: WalletSyncService.cachedVirtualBlueScoreKey),
            "1250"
        )

        let service = WalletSyncService(defaults: defaults)
        XCTAssertEqual(service.virtualBlueScore, 1_250)

        service.preload(profile: WalletProfile(name: "Cached", kpub: "kpub-test"))
        XCTAssertEqual(service.virtualBlueScore, 1_250)
    }

    @MainActor
    func testLiveBlueScoreDoesNotPublishEveryNotificationAndFlushesOnBackground() throws {
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = WalletSyncService(defaults: defaults)
        service.observeVirtualBlueScore(1_250)
        XCTAssertEqual(service.virtualBlueScore, 1_250)

        service.observeVirtualBlueScore(1_251)
        service.observeVirtualBlueScore(1_252)
        XCTAssertEqual(service.virtualBlueScore, 1_250)
        XCTAssertEqual(
            defaults.string(forKey: WalletSyncService.cachedVirtualBlueScoreKey),
            "1250"
        )

        service.persistObservedVirtualBlueScore()
        XCTAssertEqual(service.virtualBlueScore, 1_252)
        XCTAssertEqual(
            defaults.string(forKey: WalletSyncService.cachedVirtualBlueScoreKey),
            "1252"
        )
    }

    @MainActor
    func testSinkBlueScoreSubscriptionAndNotificationParsing() {
        let request = KaspaLiveRPCService.sinkBlueScoreSubscriptionRequest(
            requestID: 7
        )
        XCTAssertEqual(
            [UInt8](request),
            [
                1, 7, 0, 0, 0, 0, 0, 0, 0, 3,
                12, 0, 0, 0,
                1, 0, 5, 0, 0, 0,
                2, 0, 0, 0, 1, 0
            ]
        )

        let score: UInt64 = 521_833_464
        var notification = Data([0, 0, 0, 1, 0, 5, 0, 10, 0, 0, 0, 1, 0])
        withUnsafeBytes(of: score.littleEndian) {
            notification.append(contentsOf: $0)
        }
        XCTAssertEqual(
            KaspaLiveRPCService.sinkBlueScore(from: notification),
            score
        )
    }

    func testDiscoveryRetainsFiftyAddressesAfterHighestHistoricalUse() {
        let receive = (0..<512).map { "kaspa:receive-\($0)" }
        let change = (0..<512).map { "kaspa:change-\($0)" }
        let plan = WalletSyncService.discoveryPlan(
            receiveAddresses: receive,
            changeAddresses: change,
            activeAddresses: [receive[65], change[31]],
            currentNextReceiveIndex: 0,
            currentNextChangeIndex: 0
        )

        XCTAssertEqual(plan.receiveCount, 116)
        XCTAssertEqual(plan.changeCount, 82)
        XCTAssertEqual(plan.nextReceiveIndex, 66)
        XCTAssertEqual(plan.nextChangeIndex, 32)
        XCTAssertFalse(plan.reachedSafetyLimit)
    }

    func testDiscoveryFindsActivityAfterAHistoryGap() {
        let receive = (0..<512).map { "kaspa:receive-\($0)" }
        let plan = WalletSyncService.discoveryPlan(
            receiveAddresses: receive,
            changeAddresses: [],
            activeAddresses: [receive[2], receive[107]],
            currentNextReceiveIndex: 0,
            currentNextChangeIndex: 0
        )

        XCTAssertEqual(plan.receiveCount, 158)
        XCTAssertEqual(plan.nextReceiveIndex, 108)
    }

    func testDiscoveryExpandsPastSavedRangeForSpentOnlyActivity() {
        let receive = (0..<512).map { "kaspa:receive-\($0)" }
        let change = (0..<512).map { "kaspa:change-\($0)" }
        // The wallet previously retained only indices 0–49. Historical
        // activity at 70 must still advance coverage even with no UTXO there.
        let plan = WalletSyncService.discoveryPlan(
            receiveAddresses: receive,
            changeAddresses: change,
            activeAddresses: [receive[70]],
            currentNextReceiveIndex: 0,
            currentNextChangeIndex: 0
        )

        XCTAssertEqual(plan.nextReceiveIndex, 71)
        XCTAssertEqual(plan.receiveCount, 121)
        XCTAssertEqual(plan.changeCount, 50)
    }

    func testDiscoveryRetainsFiftyFreshAddressesForUnusedWallet() {
        let receive = (0..<512).map { "kaspa:receive-\($0)" }
        let change = (0..<512).map { "kaspa:change-\($0)" }
        let plan = WalletSyncService.discoveryPlan(
            receiveAddresses: receive,
            changeAddresses: change,
            activeAddresses: [],
            currentNextReceiveIndex: 0,
            currentNextChangeIndex: 0
        )

        XCTAssertEqual(plan.receiveCount, 50)
        XCTAssertEqual(plan.changeCount, 50)
        XCTAssertEqual(plan.nextReceiveIndex, 0)
        XCTAssertEqual(plan.nextChangeIndex, 0)
        XCTAssertFalse(plan.reachedSafetyLimit)
    }

    func testDiscoveryPreservesLocalFrontierAndFiftyAddressBuffer() {
        let receive = (0..<512).map { "kaspa:receive-\($0)" }
        let change = (0..<512).map { "kaspa:change-\($0)" }
        let plan = WalletSyncService.discoveryPlan(
            receiveAddresses: receive,
            changeAddresses: change,
            activeAddresses: [receive[4], change[2]],
            currentNextReceiveIndex: 80,
            currentNextChangeIndex: 40
        )

        XCTAssertEqual(plan.receiveCount, 130)
        XCTAssertEqual(plan.changeCount, 90)
        XCTAssertEqual(plan.nextReceiveIndex, 80)
        XCTAssertEqual(plan.nextChangeIndex, 40)
        XCTAssertFalse(plan.reachedSafetyLimit)
    }

    func testDiscoveryPreservesReservedIndicesAndReportsSafetyLimit() {
        let receive = (0..<512).map { "kaspa:receive-\($0)" }
        let change = (0..<512).map { "kaspa:change-\($0)" }
        let plan = WalletSyncService.discoveryPlan(
            receiveAddresses: receive,
            changeAddresses: change,
            activeAddresses: [receive[500]],
            currentNextReceiveIndex: 507,
            currentNextChangeIndex: 9
        )

        XCTAssertEqual(plan.receiveCount, 512)
        XCTAssertEqual(plan.nextReceiveIndex, 507)
        XCTAssertEqual(plan.nextChangeIndex, 9)
        XCTAssertTrue(plan.reachedSafetyLimit)
    }

    func testLegacyWalletProfileDoesNotUnexpectedlyRequireDiscovery() throws {
        let profile = WalletProfile(
            name: "Legacy",
            kpub: "kpub-test",
            receiveAddresses: ["kaspa:receive"],
            changeAddresses: ["kaspa:change"]
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(profile))
                as? [String: Any]
        )
        object.removeValue(forKey: "requiresInitialDiscovery")
        object.removeValue(forKey: "requiresInitialHistorySync")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WalletProfile.self, from: legacyData)

        XCTAssertFalse(decoded.requiresInitialDiscovery)
        XCTAssertFalse(decoded.requiresInitialHistorySync)
    }

    func testHistoricalDiscoveryTimestampPersistsWithoutBreakingOlderProfiles() throws {
        var profile = WalletProfile(name: "Coverage", kpub: "kpub-test")
        let legacyData = try JSONEncoder().encode(profile)
        let legacy = try JSONDecoder().decode(WalletProfile.self, from: legacyData)
        XCTAssertNil(legacy.lastHistoricalDiscoveryAt)

        let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
        profile.lastHistoricalDiscoveryAt = checkedAt
        let restored = try JSONDecoder().decode(
            WalletProfile.self,
            from: JSONEncoder().encode(profile)
        )
        XCTAssertEqual(restored.lastHistoricalDiscoveryAt, checkedAt)
    }

    func testAcceptedHistoryWaitsForBlueScoreBeforeShowingConfirmed() {
        let profileID = UUID()
        let walletAddress = "kaspa:wallet"
        let indexed = IndexedTransaction(
            transactionID: String(repeating: "b", count: 64),
            blockTime: 1_700_000_000_000,
            isAccepted: true,
            acceptingBlockTime: 1_700_000_001_000,
            acceptingBlockBlueScore: nil,
            inputs: [
                IndexedTransactionInput(
                    previousOutpointAddress: "kaspa:external",
                    previousOutpointAmount: 1_000
                )
            ],
            outputs: [
                IndexedTransactionOutput(
                    amount: 1_000,
                    scriptPublicKeyAddress: walletAddress
                )
            ]
        )

        let transaction = TransactionHistoryClient().mapTransactions(
            [indexed],
            profileID: profileID,
            receiveAddresses: Set([walletAddress]),
            changeAddresses: []
        ).first

        XCTAssertEqual(transaction?.status, .confirmed)
        XCTAssertEqual(transaction?.confirmationPresentation(currentBlueScore: 1000), .checking)
        XCTAssertTrue(transaction?.requiresAcceptanceResolution ?? false)
        XCTAssertNil(transaction?.acceptingBlockBlueScore)
    }

    func testIndexedHistoryMapsIncomingAndOutgoingNetActivity() {
        let profileID = UUID()
        let walletAddress = "kaspa:wallet"
        let externalAddress = "kaspa:external"
        let client = TransactionHistoryClient()
        let incoming = IndexedTransaction(
            transactionID: String(repeating: "1", count: 64),
            blockTime: 1_700_000_000_000,
            isAccepted: true,
            acceptingBlockTime: 1_700_000_001_000,
            acceptingBlockBlueScore: 1_000,
            inputs: [
                IndexedTransactionInput(
                    previousOutpointAddress: externalAddress,
                    previousOutpointAmount: 1_000
                )
            ],
            outputs: [
                IndexedTransactionOutput(amount: 900, scriptPublicKeyAddress: walletAddress),
                IndexedTransactionOutput(amount: 90, scriptPublicKeyAddress: externalAddress)
            ]
        )
        let outgoing = IndexedTransaction(
            transactionID: String(repeating: "2", count: 64),
            blockTime: 1_700_000_002_000,
            isAccepted: true,
            acceptingBlockTime: nil,
            acceptingBlockBlueScore: 1_010,
            inputs: [
                IndexedTransactionInput(
                    previousOutpointAddress: walletAddress,
                    previousOutpointAmount: 1_000
                )
            ],
            outputs: [
                IndexedTransactionOutput(amount: 600, scriptPublicKeyAddress: externalAddress),
                IndexedTransactionOutput(amount: 390, scriptPublicKeyAddress: walletAddress)
            ]
        )

        let transactions = client.mapTransactions(
            [incoming, outgoing, incoming],
            profileID: profileID,
            receiveAddresses: Set([walletAddress]),
            changeAddresses: []
        )

        XCTAssertEqual(transactions.count, 2)
        let received = transactions.first { $0.direction == .received }
        XCTAssertEqual(received?.amountSompi, 900)
        XCTAssertEqual(received?.feeSompi, 0)
        XCTAssertEqual(received?.destination, externalAddress)
        XCTAssertEqual(received?.status, .confirmed)
        XCTAssertEqual(received?.acceptingBlockBlueScore, 1_000)

        let sent = transactions.first { $0.direction == .sent }
        XCTAssertEqual(sent?.amountSompi, 600)
        XCTAssertEqual(sent?.feeSompi, 10)
        XCTAssertEqual(sent?.destination, externalAddress)
        XCTAssertEqual(sent?.status, .confirmed)
        XCTAssertEqual(sent?.acceptingBlockBlueScore, 1_010)
    }

    func testIndexedHistoryMapsInternalDestinationSeparatelyFromChange() {
        let profileID = UUID()
        let inputAddress = "kaspa:qz5esder"
        let internalReceiveAddress = "kaspa:qq47r9e5"
        let changeAddress = "kaspa:qq0ycwwa"
        let client = TransactionHistoryClient()
        let indexed = IndexedTransaction(
            transactionID: "c29d9dc3f1ce740b9c743563483a5d0d9ab214358faa7bb7cb25bbb1d7d6b986",
            blockTime: 1_787_763_994_363,
            isAccepted: true,
            acceptingBlockTime: 1_787_763_994_583,
            acceptingBlockBlueScore: 2_000,
            inputs: [
                IndexedTransactionInput(
                    previousOutpointAddress: inputAddress,
                    previousOutpointAmount: 30_905_800_294
                )
            ],
            outputs: [
                IndexedTransactionOutput(
                    amount: 2_400_000_000,
                    scriptPublicKeyAddress: internalReceiveAddress
                ),
                IndexedTransactionOutput(
                    amount: 28_505_471_694,
                    scriptPublicKeyAddress: changeAddress
                )
            ]
        )

        let transaction = client.mapTransactions(
            [indexed],
            profileID: profileID,
            receiveAddresses: Set([inputAddress, internalReceiveAddress]),
            changeAddresses: Set([changeAddress])
        ).first

        XCTAssertEqual(transaction?.kind, .internalTransfer)
        XCTAssertEqual(transaction?.destination, "Internal Transfer")
        XCTAssertEqual(transaction?.amountSompi, 2_400_000_000)
        XCTAssertEqual(transaction?.feeSompi, 328_600)
    }

    func testOldDatedManualTransactionUsesHistoricalPriceInsteadOfLivePrice() {
        let oldTransactionDate = baseDate.addingTimeInterval(30)
        let now = baseDate.addingTimeInterval(86_400 * 30)
        let resolvedPrice = PortfolioTransactionPriceResolver.automaticPrice(
            at: oldTransactionDate,
            now: now,
            livePrice: 9.99,
            historicalPrices: [
                price(0.01, offset: 0),
                price(0.03, offset: 60)
            ],
            calendar: utcCalendar
        )

        XCTAssertEqual(resolvedPrice!, 0.02, accuracy: 0.000_000_01)
    }

    func testCurrentDatedManualTransactionUsesLivePrice() {
        let now = baseDate.addingTimeInterval(3_600)
        let resolvedPrice = PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate,
            now: now,
            livePrice: 0.0255,
            historicalPrices: [price(9.99, offset: 0)],
            calendar: utcCalendar
        )

        XCTAssertEqual(resolvedPrice!, 0.0255, accuracy: 0.000_000_01)
    }

    func testProtectedWalletStorageUsesCompleteProtectionAndBackupExclusion() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = ProtectedWalletStorage(directoryURL: root)
        let payload = ["kaspa:receive", "kaspa:change"]

        XCTAssertTrue(storage.save(payload, fileName: "test.json"))
        XCTAssertEqual(
            storage.load([String].self, fileName: "test.json"),
            payload
        )

        let fileURL = root.appending(path: "test.json")
        let attributes = try FileManager.default.attributesOfItem(
            atPath: fileURL.path
        )
        #if targetEnvironment(simulator)
        // CoreSimulator does not expose NSFileProtection attributes even when
        // the write and setAttributes calls succeed. The device build verifies
        // the actual protection class; here we still verify the protected write.
        XCTAssertEqual(try Data(contentsOf: fileURL), try JSONEncoder().encode(payload))
        #else
        XCTAssertEqual(
            attributes[.protectionKey] as? FileProtectionType,
            .complete
        )
        #endif
        XCTAssertEqual(
            try fileURL.resourceValues(
                forKeys: [.isExcludedFromBackupKey]
            ).isExcludedFromBackup,
            true
        )
    }

    @MainActor
    func testLegacyWalletMigratesButLegacySigningDraftIsPurged() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "history", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storage = ProtectedWalletStorage(directoryURL: root)
        let profile = WalletProfile(
            name: "Migrated Wallet",
            kpub: "kpub-migration-test",
            receiveAddresses: ["kaspa:receive"],
            changeAddresses: ["kaspa:change"]
        )
        defaults.set(
            try JSONEncoder().encode([profile]),
            forKey: "kassigner.walletProfiles.v1"
        )
        defaults.set(profile.id.uuidString, forKey: "kassigner.selectedWalletProfile.v1")
        defaults.set(Data("legacy-draft".utf8), forKey: "kassigner.sendSessions.v1")

        let store = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )

        XCTAssertEqual(store.profiles, [profile])
        XCTAssertTrue(store.sendSessions.isEmpty)
        XCTAssertTrue(storage.contains(fileName: "wallet-state.json"))
        XCTAssertNil(defaults.object(forKey: "kassigner.walletProfiles.v1"))
        XCTAssertNil(defaults.object(forKey: "kassigner.sendSessions.v1"))

        let relaunchedStore = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertEqual(relaunchedStore.profiles, [profile])
        XCTAssertTrue(relaunchedStore.sendSessions.isEmpty)
    }

    @MainActor
    func testFailedProtectedMigrationDoesNotDeleteLegacyWallet() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("blocks-directory-creation".utf8).write(to: root)
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = WalletProfile(
            name: "Legacy Wallet",
            kpub: "kpub-preserved-after-failed-migration"
        )
        defaults.set(
            try JSONEncoder().encode([profile]),
            forKey: "kassigner.walletProfiles.v1"
        )

        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        )

        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertNotNil(store.walletStorageAlert)
        XCTAssertNotNil(defaults.object(forKey: "kassigner.walletProfiles.v1"))
    }

    @MainActor
    func testAccountDeletionJournalContainsNoSeedAndResumesKeychainCleanup() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storage = ProtectedWalletStorage(directoryURL: root)
        var failSeedRemoval = true
        let store = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            removeTestnetSeed: { _ in
                if failSeedRemoval {
                    failSeedRemoval = false
                    throw NSError(domain: "TestSeedRemoval", code: 1)
                }
            }
        )
        let profile = WalletProfile(
            name: "Deletion journal test",
            kpub: "kpub-deletion-journal-test",
            network: KaspaNetwork.testnet10.rawValue
        )
        XCTAssertTrue(store.add(profile))

        XCTAssertEqual(store.deleteAccount(profileID: profile.id), .seedCleanupPending)
        XCTAssertTrue(store.profiles.contains(where: { $0.id == profile.id }))
        XCTAssertTrue(storage.contains(fileName: "wallet-deletion-intents.json"))
        let journalData = try Data(
            contentsOf: root.appending(path: "wallet-deletion-intents.json")
        )
        let journalJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: journalData) as? [[String: Any]]
        )
        let journalKeys = Set(try XCTUnwrap(journalJSON.first).keys)
        XCTAssertEqual(journalKeys, Set(["profileID", "network"]))

        let relaunchedStore = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            removeTestnetSeed: { _ in }
        )
        XCTAssertTrue(relaunchedStore.resumePendingAccountDeletions())
        XCTAssertFalse(storage.contains(fileName: "wallet-deletion-intents.json"))
        XCTAssertFalse(relaunchedStore.profiles.contains(where: { $0.id == profile.id }))
        XCTAssertNil(relaunchedStore.accountDeletionRecoveryMessage)
    }

    @MainActor
    func testAccountDeletionRemovesSeedBeforeRetryingFailedProfileWrite() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var seedRemovalCount = 0
        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            removeTestnetSeed: { _ in seedRemovalCount += 1 }
        )
        let profile = WalletProfile(
            name: "Failed deletion test",
            kpub: "kpub-failed-deletion-test",
            network: KaspaNetwork.testnet10.rawValue
        )
        XCTAssertTrue(store.add(profile))

        let stateURL = root.appending(path: "wallet-state.json")
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: false)

        XCTAssertEqual(store.deleteAccount(profileID: profile.id), .profilePersistenceFailed)
        XCTAssertTrue(store.profiles.contains(where: { $0.id == profile.id }))
        XCTAssertEqual(seedRemovalCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appending(path: "wallet-deletion-intents.json").path
        ))
    }

    @MainActor
    func testSendSessionsAreFreshMemoryOnlyAndRejectStaleUpdates() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "history", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storage = ProtectedWalletStorage(directoryURL: root)
        let store = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        let profile = WalletProfile(
            name: "Session Wallet",
            kpub: "kpub-session-test",
            changeAddresses: ["kaspa:change"]
        )
        store.add(profile)
        let utxo = WalletUTXO(
            txID: String(repeating: "a", count: 64),
            index: 0,
            amount: 100_000_000,
            scriptPublicKey: [0x20],
            blockDAAScore: 1,
            covenantID: nil
        )

        var first = try XCTUnwrap(
            store.beginSendSession(profileID: profile.id, selectedUTXOs: [utxo])
        )
        let second = try XCTUnwrap(
            store.beginSendSession(profileID: profile.id, selectedUTXOs: [utxo])
        )
        XCTAssertNotEqual(first.id, second.id)

        first.destination = "kaspa:stale-destination"
        store.updateSendSession(first)
        XCTAssertEqual(
            store.sendSession(id: second.id, profileID: profile.id)?.destination,
            ""
        )

        store.cancelSendSession(id: second.id, profileID: profile.id)
        XCTAssertNil(store.sendSession(id: second.id, profileID: profile.id))

        let relaunchedStore = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertTrue(relaunchedStore.sendSessions.isEmpty)
        XCTAssertEqual(relaunchedStore.profiles, [profile])
    }

    @MainActor
    func testSendSessionTransactionTypesSelectRequiredFreshChangeAddresses() throws {
        let fixture = try IsolatedWalletStoreFixture()
        defer { fixture.cleanUp() }
        let store = fixture.store
        let profile = WalletProfile(
            name: "Mode Wallet",
            kpub: "kpub-mode-test",
            changeAddresses: (0..<6).map { "kaspa:change-\($0)" },
            nextChangeIndex: 1
        )
        store.add(profile)
        let utxo = WalletUTXO(
            txID: String(repeating: "b", count: 64),
            index: 0,
            amount: 1_000_000_000,
            scriptPublicKey: [0x20],
            blockDAAScore: 1,
            covenantID: nil
        )

        let standard = try XCTUnwrap(store.beginSendSession(
            profileID: profile.id,
            selectedUTXOs: [utxo],
            transactionType: .standard
        ))
        XCTAssertEqual(standard.transactionType, .standard)
        XCTAssertEqual(standard.changeOutputs.map(\.addressIndex), [1])

        let privacy = try XCTUnwrap(store.beginSendSession(
            profileID: profile.id,
            selectedUTXOs: [utxo],
            transactionType: .privacyFocused
        ))
        XCTAssertEqual(privacy.transactionType, .privacyFocused)
        XCTAssertEqual(privacy.changeOutputs.map(\.addressIndex), [1, 2])

        let decoy = try XCTUnwrap(store.beginSendSession(
            profileID: profile.id,
            selectedUTXOs: [utxo],
            transactionType: .decoy
        ))
        XCTAssertEqual(decoy.transactionType, .decoy)
        XCTAssertEqual(decoy.changeOutputs.map(\.addressIndex), [1, 2, 3, 4])
    }

    @MainActor
    func testImportedWalletIsNotPersistedUntilDiscoveryCommits() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "history", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storage = ProtectedWalletStorage(directoryURL: root)
        let completed = WalletProfile(name: "Completed", kpub: "kpub-completed")
        let pending = WalletProfile(
            name: "Pending",
            kpub: "kpub-pending",
            requiresInitialDiscovery: true,
            requiresInitialHistorySync: true
        )
        let store = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        store.add(completed)
        store.beginPendingImport(pending)

        XCTAssertEqual(store.selectedProfile, pending)
        XCTAssertEqual(store.profiles, [completed])

        let relaunchedBeforeCommit = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertEqual(relaunchedBeforeCommit.profiles, [completed])
        XCTAssertEqual(relaunchedBeforeCommit.selectedProfile, completed)

        var discovered = pending
        discovered.requiresInitialDiscovery = false
        store.commitPendingImport(discovered)

        let relaunchedAfterCommit = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertEqual(relaunchedAfterCommit.profiles, [completed, discovered])
        XCTAssertEqual(relaunchedAfterCommit.selectedProfile, discovered)
        XCTAssertTrue(relaunchedAfterCommit.selectedProfile?.requiresInitialHistorySync == true)

        var historyComplete = discovered
        historyComplete.requiresInitialHistorySync = false
        store.update(historyComplete)

        let relaunchedAfterHistory = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertFalse(relaunchedAfterHistory.selectedProfile?.requiresInitialHistorySync ?? true)
    }

    @MainActor
    func testInitialHistoryStaysHiddenUntilCacheSaveSucceedsAndRetrySurvivesRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "history", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("blocks-cache-directory".utf8).write(to: cache)
        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        let profile = WalletProfile(
            name: "History Retry",
            kpub: "kpub-history-retry",
            requiresInitialHistorySync: true
        )
        store.add(profile)

        let transaction = WalletTransaction(
            profileID: profile.id,
            transactionID: String(repeating: "a", count: 64),
            destination: "kaspa:receive",
            amountSompi: 100_000_000,
            feeSompi: 0,
            broadcastAt: Date(),
            direction: .received,
            status: .confirmed
        )
        let history = TransactionHistorySyncResult(transactions: [transaction], graphs: [])
        let service = WalletSyncService(defaults: defaults)
        service.preload(profile: profile)

        let didInitiallySave = await service.commitIndexedTransactionHistory(
            history,
            profile: profile,
            walletStore: store
        )
        XCTAssertFalse(didInitiallySave)
        service.completeTransactionHistoryReconciliation(
            profileID: profile.id,
            walletStore: store
        )
        XCTAssertTrue(store.selectedProfile?.requiresInitialHistorySync == true)
        XCTAssertNotNil(service.transactionHistoryError)

        let beforeRetry = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertTrue(beforeRetry.selectedProfile?.requiresInitialHistorySync == true)
        XCTAssertTrue(beforeRetry.transactions.isEmpty)

        try FileManager.default.removeItem(at: cache)
        let didRetryLocally = await service.retryInitialHistoryPersistenceIfNeeded(
            profile: profile,
            walletStore: store
        )
        XCTAssertTrue(didRetryLocally)
        XCTAssertFalse(store.selectedProfile?.requiresInitialHistorySync ?? true)
        XCTAssertNil(service.transactionHistoryError)

        let afterRetry = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertFalse(afterRetry.selectedProfile?.requiresInitialHistorySync ?? true)
        XCTAssertEqual(afterRetry.transactions.map(\.transactionID), [transaction.transactionID])
    }

    @MainActor
    func testInitialHistoryStaysHiddenWhenCompletionStateCannotBeSaved() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "history", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        let profile = WalletProfile(
            name: "Completion Retry",
            kpub: "kpub-completion-retry",
            requiresInitialHistorySync: true
        )
        store.add(profile)
        let service = WalletSyncService(defaults: defaults)
        service.preload(profile: profile)
        let didSaveHistory = await service.commitIndexedTransactionHistory(
            TransactionHistorySyncResult(transactions: [], graphs: []),
            profile: profile,
            walletStore: store
        )
        XCTAssertTrue(didSaveHistory)

        let stateFile = root.appending(path: "wallet-state.json")
        try FileManager.default.removeItem(at: stateFile)
        try FileManager.default.createDirectory(at: stateFile, withIntermediateDirectories: false)
        service.completeTransactionHistoryReconciliation(
            profileID: profile.id,
            walletStore: store
        )
        XCTAssertTrue(store.selectedProfile?.requiresInitialHistorySync == true)
        XCTAssertNotNil(service.transactionHistoryError)

        try FileManager.default.removeItem(at: stateFile)
        let didRetryLocally = await service.retryInitialHistoryPersistenceIfNeeded(
            profile: profile,
            walletStore: store
        )
        XCTAssertTrue(didRetryLocally)
        XCTAssertFalse(store.selectedProfile?.requiresInitialHistorySync ?? true)
        XCTAssertNil(service.transactionHistoryError)

        let relaunched = WalletStore(
            protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertFalse(relaunched.selectedProfile?.requiresInitialHistorySync ?? true)
    }

    @MainActor
    func testHistoricalCoverageAndFreshBufferSurviveWalletStoreRelaunch() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "history", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "KasSignerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storage = ProtectedWalletStorage(directoryURL: root)
        let store = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        var profile = WalletProfile(name: "Coverage", kpub: "kpub-test")
        store.add(profile)
        profile.receiveAddresses = (0..<121).map { "kaspa:receive-\($0)" }
        profile.changeAddresses = (0..<50).map { "kaspa:change-\($0)" }
        profile.nextReceiveIndex = 71
        profile.lastHistoricalDiscoveryAt = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(store.update(profile))

        let relaunched = WalletStore(
            protectedStorage: storage,
            defaults: defaults,
            transactionCacheDirectoryURL: cache
        )
        XCTAssertEqual(relaunched.selectedProfile, profile)
        XCTAssertEqual(relaunched.selectedProfile?.receiveAddresses.count, 121)
        XCTAssertEqual(relaunched.selectedProfile?.nextReceiveIndex, 71)
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func transaction(
        _ type: PortfolioTransactionType,
        amount: Double,
        price: Double,
        fee: Double = 0,
        offset: TimeInterval
    ) -> PortfolioTransaction {
        PortfolioTransaction(
            portfolioID: portfolioID,
            type: type.rawValue,
            kasAmount: amount,
            kasPriceUSD: price,
            timestamp: baseDate.addingTimeInterval(offset),
            notes: "",
            createdAt: baseDate.addingTimeInterval(offset),
            feeUSD: fee
        )
    }

    private func price(_ value: Double, offset: TimeInterval) -> HistoricalPricePoint {
        HistoricalPricePoint(
            timestamp: baseDate.addingTimeInterval(offset),
            priceUSD: value
        )
    }
}


extension PortfolioCalculationsTests {
    func testLiveChartQuoteRefreshPreservesHistoryWithoutAccumulatingEndpoints() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let history = [
            HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(60), priceUSD: 0.03)
        ]
        let first = ChartLivePriceSeries.points(history: history, quote: 0.04, quoteTimestamp: start.addingTimeInterval(120))
        let refreshed = ChartLivePriceSeries.points(history: history, quote: 0.05, quoteTimestamp: start.addingTimeInterval(180))
        XCTAssertEqual(Array(first.dropLast()), history)
        XCTAssertEqual(Array(refreshed.dropLast()), history)
        XCTAssertEqual(refreshed.count, 3)
        XCTAssertEqual(refreshed.last?.priceUSD, 0.05)
        XCTAssertEqual((refreshed.last!.priceUSD / refreshed.first!.priceUSD - 1) * 100, 150, accuracy: 0.000001)
    }

    func testLiveChartQuoteUpdatesPortfolioValueUsingCurrentHoldings() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let buy = PortfolioTransaction(portfolioID: UUID(), type: "Buy", kasAmount: 100,
            kasPriceUSD: 0.02, timestamp: start.addingTimeInterval(-60), notes: "")
        let history = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02)]
        let prices = ChartLivePriceSeries.points(history: history, quote: 0.04, quoteTimestamp: start.addingTimeInterval(60))
        let values = PortfolioChartBuilder.points(transactions: [buy], prices: prices)
        XCTAssertEqual(values.first?.valueUSD, 2)
        XCTAssertEqual(values.last?.valueUSD, 4)
    }

    func testInvalidLiveChartQuotesDoNotReplaceValidHistory() {
        let now = Date()
        let history = [HistoricalPricePoint(timestamp: now.addingTimeInterval(-60), priceUSD: 0.02)]
        let quotes: [Double?] = [nil, 0, -1, .nan, .infinity]
        for quote in quotes {
            XCTAssertEqual(ChartLivePriceSeries.points(history: history, quote: quote, quoteTimestamp: now), history)
        }
        XCTAssertEqual(ChartLivePriceSeries.points(history: [], quote: 0.03, quoteTimestamp: now).count, 1)
    }
}


extension PortfolioCalculationsTests {
    func testSavedChartQuoteKeepsItsActualTimestamp() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let history = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02)]
        let savedAt = start.addingTimeInterval(60)
        let first = ChartLivePriceSeries.points(history: history, quote: 0.03, quoteTimestamp: savedAt)
        let reopened = ChartLivePriceSeries.points(history: history, quote: 0.03, quoteTimestamp: savedAt)
        XCTAssertEqual(first, reopened)
        XCTAssertEqual(reopened.last?.timestamp, savedAt)
    }

    func testSavedQuoteCannotReplaceNewerHistoryOrInventUnknownTimestamp() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let history = [HistoricalPricePoint(timestamp: start, priceUSD: 0.04)]
        XCTAssertEqual(ChartLivePriceSeries.points(history: history, quote: 0.03,
            quoteTimestamp: start.addingTimeInterval(-60)), history)
        XCTAssertEqual(ChartLivePriceSeries.points(history: history, quote: 0.03,
            quoteTimestamp: nil), history)
        let sameTime = ChartLivePriceSeries.points(history: history, quote: 0.05, quoteTimestamp: start)
        XCTAssertEqual(sameTime.count, 1)
        XCTAssertEqual(sameTime.last?.priceUSD, 0.05)
    }
}

extension PortfolioCalculationsTests {
    func testChartWindowInterpolatesOnlySupportedStartingBoundary() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let prices = [
            HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(120), priceUSD: 0.04)
        ]
        let result = ChartHistoryWindow.prepare(prices: prices,
            start: start.addingTimeInterval(60), now: start.addingTimeInterval(120), maximumGap: 180)
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.points.first?.timestamp, start.addingTimeInterval(60))
        XCTAssertEqual(result.points.first!.priceUSD, 0.03, accuracy: 0.000001)
        XCTAssertEqual(result.points.last, prices.last)
    }

    func testChartWindowDoesNotExtrapolateMissingBeginning() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let prices = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(60), priceUSD: 0.03)]
        let result = ChartHistoryWindow.prepare(prices: prices,
            start: start.addingTimeInterval(-60), now: start.addingTimeInterval(60), maximumGap: 120)
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.points, prices)
    }

    func testChartWindowDetectsInteriorGapsEvenWithRecentQuote() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let prices = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(86_400), priceUSD: 0.03)]
        let result = ChartHistoryWindow.prepare(prices: prices, start: start,
            now: start.addingTimeInterval(86_400), maximumGap: 2 * 60 * 60)
        XCTAssertFalse(result.isComplete)
        XCTAssertEqual(result.points, prices)
    }

    func testChartWindowRejectsStaleEndAndSinglePointCoverage() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let prices = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(60), priceUSD: 0.03)]
        XCTAssertFalse(ChartHistoryWindow.prepare(prices: prices, start: start,
            now: start.addingTimeInterval(8 * 60 * 60), maximumGap: 36 * 60 * 60).isComplete)
        XCTAssertFalse(ChartHistoryWindow.prepare(prices: [prices[0]], start: start,
            now: start, maximumGap: 36 * 60 * 60).isComplete)
    }

    func testRecentPortfolioBoundaryDoesNotRequireHistoryBeforeFirstTransaction() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let prices = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(120), priceUSD: 0.04)]
        let firstTransactionDate = start.addingTimeInterval(60)
        let result = ChartHistoryWindow.prepare(prices: prices, start: firstTransactionDate,
            now: start.addingTimeInterval(120), maximumGap: 36 * 60 * 60)
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.points.first?.timestamp, firstTransactionDate)
    }

    func testAllChartWindowStartsAtAvailableHistoryAndRetainsDailySamples() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let prices = [HistoricalPricePoint(timestamp: start, priceUSD: 0.02),
            HistoricalPricePoint(timestamp: start.addingTimeInterval(86_400), priceUSD: 0.03)]
        let result = ChartHistoryWindow.prepare(prices: prices, start: nil,
            now: start.addingTimeInterval(86_400), maximumGap: 36 * 60 * 60)
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.points, prices)
    }
}

extension PortfolioCalculationsTests {
    func testPortfolioChartShowsEachTransactionTypeAtItsExactTime() {
        for type in [PortfolioTransactionType.buy, .sell, .transferIn, .transferOut] {
            let points = PortfolioChartBuilder.points(transactions: [
                transaction(.buy, amount: 100, price: 0.01, offset: -10),
                transaction(type, amount: 20, price: 0.01, offset: 50)
            ], prices: [price(0.01, offset: 0), price(0.01, offset: 100)])
            let expectedHoldings = type == .buy || type == .transferIn ? 120.0 : 80.0
            XCTAssertEqual(points.count, 4)
            XCTAssertEqual(Set(points.map(\.id)).count, points.count)
            XCTAssertEqual(points[1].timestamp, baseDate.addingTimeInterval(50))
            XCTAssertEqual(points[2].timestamp, baseDate.addingTimeInterval(50))
            XCTAssertEqual(points[1].valueUSD, 1, accuracy: 0.000001)
            XCTAssertEqual(points[2].valueUSD, expectedHoldings * 0.01, accuracy: 0.000001)
            XCTAssertEqual(PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(49),
                in: points)!.valueUSD, 1, accuracy: 0.000001)
            XCTAssertEqual(PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(50),
                in: points)!.valueUSD, expectedHoldings * 0.01, accuracy: 0.000001)
        }
    }

    func testPortfolioChartGroupsSimultaneousTransactionsWithoutDuplicateIDs() {
        let transactions = [
            transaction(.buy, amount: 100, price: 0.01, offset: -10),
            transaction(.buy, amount: 30, price: 0.01, offset: 50),
            transaction(.sell, amount: 20, price: 0.01, offset: 50),
            transaction(.transferIn, amount: 10, price: 0.01, offset: 50),
            transaction(.transferOut, amount: 5, price: 0.01, offset: 50)
        ]
        let points = PortfolioChartBuilder.points(transactions: transactions,
            prices: [price(0.01, offset: 0), price(0.01, offset: 50), price(0.01, offset: 100)])
        XCTAssertEqual(points.count, 4)
        XCTAssertEqual(Set(points.map(\.id)).count, points.count)
        XCTAssertEqual(points[2].valueUSD, PortfolioHoldingSummary(transactions: transactions).holdings * 0.01,
            accuracy: 0.000001)
        XCTAssertEqual(points[1].phase, .beforeTransaction)
        XCTAssertEqual(points[2].phase, .afterTransaction)
    }

    func testPortfolioDownsamplingPreservesEveryTransactionJumpAndSelection() {
        let transactions = [transaction(.buy, amount: 100, price: 0.01, offset: -10)]
            + (1...20).map { transaction(.buy, amount: 1, price: 0.01, offset: Double($0 * 10 + 5)) }
        let prices = (0...250).map { price(0.01, offset: Double($0)) }
        let full = PortfolioChartBuilder.points(transactions: transactions, prices: prices)
        let sampled = PortfolioChartBuilder.downsampled(full, maximumCount: 10)
        XCTAssertEqual(sampled.filter { $0.phase != .sample }, full.filter { $0.phase != .sample })
        let before = PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(14.9), in: sampled)!
        let after = PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(15), in: sampled)!
        XCTAssertEqual(before.valueUSD, 1, accuracy: 0.000001)
        XCTAssertEqual(after.valueUSD, 1.01, accuracy: 0.000001)
    }

    func testPortfolioSelectionFollowsPriceMovementBetweenTransactions() {
        let points = PortfolioChartBuilder.points(transactions: [
            transaction(.buy, amount: 100, price: 0.01, offset: -10),
            transaction(.sell, amount: 100, price: 0.03, offset: 100)
        ], prices: [price(0.01, offset: 0), price(0.03, offset: 100), price(0.04, offset: 200)])
        XCTAssertEqual(PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(50),
            in: points)!.valueUSD, 2, accuracy: 0.000001)
        XCTAssertEqual(PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(100),
            in: points)!.valueUSD, 0, accuracy: 0.000001)
        XCTAssertEqual(PortfolioChartBuilder.selectedPoint(at: baseDate.addingTimeInterval(150),
            in: points)!.valueUSD, 0, accuracy: 0.000001)
    }
}

extension PortfolioCalculationsTests {
    func testKASChartCanSelectHistorySampleOmittedFromReducedLine() {
        let history = (0...500).map { price(0.01 + Double($0 % 17) / 10_000, offset: Double($0)) }
        let sampled = PortfolioChartBuilder.downsampledPrices(history, maximumCount: 160)
        let sampledIDs = Set(sampled.map(\.id))
        let omitted = history.first { !sampledIDs.contains($0.id) }!
        let selected = PriceChartSelection.nearestPoint(to: omitted.timestamp, in: history)
        XCTAssertEqual(selected, omitted)
        let rendered = PriceChartSelection.renderedPoints(sampled: sampled, selected: selected)
        XCTAssertTrue(rendered.contains(omitted))
        XCTAssertEqual(rendered.count, sampled.count + 1)
        XCTAssertEqual(rendered.first, sampled.first)
        XCTAssertEqual(rendered.last, sampled.last)
        XCTAssertEqual(rendered.map(\.timestamp), rendered.map(\.timestamp).sorted())
        XCTAssertEqual(PriceChartSelection.renderedPoints(sampled: sampled, selected: nil), sampled)
    }

    func testKASChartSelectionClampsEdgesAndResolvesTiesWithoutInventingPrices() {
        let history = [price(0.01, offset: 0), price(0.03, offset: 100)]
        XCTAssertNil(PriceChartSelection.nearestPoint(to: baseDate, in: []))
        XCTAssertEqual(PriceChartSelection.nearestPoint(to: baseDate.addingTimeInterval(-10), in: history), history[0])
        XCTAssertEqual(PriceChartSelection.nearestPoint(to: baseDate.addingTimeInterval(110), in: history), history[1])
        XCTAssertEqual(PriceChartSelection.nearestPoint(to: baseDate.addingTimeInterval(50), in: history), history[0])
        XCTAssertEqual(PriceChartSelection.nearestPoint(to: baseDate.addingTimeInterval(51), in: history), history[1])
        XCTAssertEqual(PriceChartSelection.renderedPoints(sampled: history, selected: history[1]), history)
        XCTAssertEqual(PriceChartSelection.renderedPoints(sampled: history, selected: price(0.05, offset: 200)), history)
    }
}

extension PortfolioCalculationsTests {
    func testHistoricalAutofillRejectsDatesOutsideAvailablePrices() {
        let now = baseDate.addingTimeInterval(30 * 86_400)
        let history = [price(0.01, offset: 0), price(0.03, offset: 60)]
        for offset in [-1.0, 61] {
            XCTAssertNil(PortfolioTransactionPriceResolver.automaticPrice(
                at: baseDate.addingTimeInterval(offset), now: now,
                livePrice: 9.99, historicalPrices: history, calendar: utcCalendar))
        }
        XCTAssertNil(PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate, now: now, livePrice: 9.99, historicalPrices: [], calendar: utcCalendar))
    }

    func testHistoricalAutofillAcceptsExactSamplesButNotLargeGaps() {
        let now = baseDate.addingTimeInterval(30 * 86_400)
        let history = [price(0.01, offset: 0), price(0.03, offset: 3 * 86_400)]
        XCTAssertEqual(PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate, now: now, livePrice: 9.99,
            historicalPrices: history, calendar: utcCalendar), 0.01)
        XCTAssertEqual(PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate.addingTimeInterval(3 * 86_400), now: now, livePrice: 9.99,
            historicalPrices: history, calendar: utcCalendar), 0.03)
        XCTAssertNil(PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate.addingTimeInterval(86_400), now: now, livePrice: 9.99,
            historicalPrices: history, calendar: utcCalendar))
    }

    func testHistoricalAutofillSupportsDailyInterpolationAndRejectsInvalidSamples() {
        let now = baseDate.addingTimeInterval(30 * 86_400)
        let resolved = PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate.addingTimeInterval(12 * 60 * 60), now: now, livePrice: 9.99,
            historicalPrices: [price(0.03, offset: 86_400), price(.nan, offset: 10), price(0.01, offset: 0)],
            calendar: utcCalendar)
        XCTAssertEqual(resolved!, 0.02, accuracy: 0.000001)
        XCTAssertNil(PortfolioTransactionPriceResolver.automaticPrice(
            at: baseDate, now: now, livePrice: 9.99,
            historicalPrices: [price(.infinity, offset: 0)], calendar: utcCalendar))
    }
}


extension PortfolioCalculationsTests {
    @MainActor
    func testPortfolioValueRowHeightRemainsStableWhileScrubbingDifferentAmounts() {
        let widths: [CGFloat] = [320, 390, 430]
        for width in widths {
            for dynamicSize in [DynamicTypeSize.large, .xxxLarge, .accessibility2] {
                var heights: [CGFloat] = []
                for value in ["$0.00", "$123.45", "$1,234,567,890.00"] {
                    let view = PortfolioValueRow(valueText: value, changeText: "+123.45%", changeColor: .green)
                        .environment(\.dynamicTypeSize, dynamicSize)
                    let host = UIHostingController(rootView: view)
                    heights.append(host.sizeThatFits(in: CGSize(width: width, height: 1_000)).height)
                }
                XCTAssertGreaterThan(heights[0], 0)
                for height in heights {
                    XCTAssertEqual(height, heights[0], accuracy: 0.5,
                        "Changing selected value must not move the surrounding cards.")
                }
            }
        }
    }
}

@MainActor
final class ExternalVaultDiscoveryTests: XCTestCase {
    private let rootAddress = "kaspatest:root"
    private func vault(fundingOutpoints: [String] = [], network: KaspaNetwork = .testnet10) -> ProtectedVault {
        ProtectedVault(profileID: UUID(), amount: 1, approvedAddresses: [network.addressPrefix + "approved"],
            recoveryAddress: network.addressPrefix + "recovery", recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1, redeemScriptHex: "00", vaultAddress: network.addressPrefix + "root",
            status: .active, fundingOutpoints: fundingOutpoints, scriptVersion: 3)
    }
    private func candidate(_ digit: String = "a", sourceIndex: UInt32 = 0, network: KaspaNetwork = .testnet10) -> VerifiedExternalPendingWithdrawal {
        VerifiedExternalPendingWithdrawal(transactionID: String(repeating: digit, count: 64),
            sourceOutpoint: String(repeating: "f", count: 64) + ":\(sourceIndex)", destinationAddress: network.addressPrefix + "destination",
            pendingAddress: network.addressPrefix + "shared-pending", amount: 50_000_000,
            scriptPublicKey: [0xaa,0x20] + Array(repeating: 1, count: 32) + [0x87],
            covenantID: String(repeating: "c", count: 64), pendingBlockDAAScore: 1_000)
    }
    private func store() throws -> (ProtectedVaultStore, () -> Void) {
        let suite = "ExternalDiscovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: ProtectedWalletStorage(directoryURL: root))
        return (store, { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) })
    }
    private var info: ProtectedVaultRefreshInfo {
        .init(checkedAt: .now, network: "Testnet 10", nodeLabel: "Test node")
    }
    private func response(_ request: URLRequest, json: Any, headers: [String:String] = [:]) throws -> (Data, HTTPURLResponse) {
        (try JSONSerialization.data(withJSONObject: json),
         try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)))
    }
    func testFundedTimeLockAddressesStayWatchedAfterSpendingForReorgAndNewDeposits() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let account = UUID()
        var funded = TimeLockedVaultSetupDraft(profileID: account, unlockDate: .now, selectedUTXOIDs: [])
        funded.vaultAddress = "kaspa:funded-time"; funded.fundingTransactionID = String(repeating: "a", count: 64)
        funded.claimTransactionID = String(repeating: "b", count: 64); funded.step = .spent
        var unfunded = TimeLockedVaultSetupDraft(profileID: account, unlockDate: .now, selectedUTXOIDs: [])
        unfunded.vaultAddress = "kaspa:unfunded-time"
        XCTAssertTrue(store.saveTimeLockedSetupDraft(funded)); XCTAssertTrue(store.saveTimeLockedSetupDraft(unfunded))
        XCTAssertEqual(store.watchedAddresses(for: account), ["kaspa:funded-time"])
        XCTAssertTrue(store.watchedAddresses(for: UUID()).isEmpty)
    }

    func testDiscoveryHistoryUsesSelectedNetworkAndRejectsCrossNetworkBeforeFetching() async throws {
        for network in KaspaNetwork.allCases {
            var requests = 0
            let client = ExternalVaultDiscoveryClient(network: network, fetch: { request in
                requests += 1
                XCTAssertEqual(request.url?.host, network == .mainnet ? "api.kaspa.org" : "api-tn10.kaspa.org")
                XCTAssertTrue(request.url?.path.contains(network.addressPrefix) == true)
                return try self.response(request, json: [])
            })
            let page = try await client.history(address: network.addressPrefix + "fixture")
            XCTAssertTrue(page.isEmpty)
            let other: KaspaNetwork = network == .mainnet ? .testnet10 : .mainnet
            do { _ = try await client.history(address: other.addressPrefix + "fixture"); XCTFail("Wrong-network history must fail before fetching") }
            catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
            XCTAssertEqual(requests, 1)
        }
    }

    func testRecoveryFilesMergeAndRejectNetworkOrContractConflictsOnBothNetworks() async throws {
        let engine = KasSignerEngine()
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let kpub = try KpubQRPayload.canonicalKpub(from: "01" + raw)
        for network in KaspaNetwork.allCases {
            let imported = try await engine.importKpub(kpub, network: network)
            let profile = WalletProfile(name: "Source", kpub: imported.kpub, network: network.rawValue)
            let restored = WalletProfile(name: "Restored", kpub: imported.kpub, network: network.rawValue)
            let (source, cleanSource) = try store(); defer { cleanSource() }
            let (target, cleanTarget) = try store(); defer { cleanTarget() }
            let approved = imported.receiveAddresses[1], recovery = imported.receiveAddresses[2], destination = imported.receiveAddresses[3]
            let descriptor = try await engine.deriveProtectedVault(profile: profile, receiveIndex: 0,
                approvedAddresses: [approved], recoveryAddress: recovery, emergencyAnytime: true,
                delayDAA: 600, scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
            let vault = ProtectedVault(profileID: profile.id, amount: 1, approvedAddresses: [approved],
                recoveryAddress: recovery, recoveryPath: .emergencyAnytime, delayDays: 0, delayHours: 0, delayMinutes: 1,
                ownerDerivationIndex: descriptor.ownerDerivationIndex, ownerPublicKey: descriptor.ownerPublicKey,
                redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress, scriptVersion: descriptor.scriptVersion)
            XCTAssertTrue(source.add(vault))
            let time = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
                destination: approved, locktimeDAA: 10_000, nonceHex: "0303030303030303",
                scriptVersion: CovenantCreationPolicy.timeLockedScriptVersion)
            let timeDraft = TimeLockedVaultSetupDraft(profileID: profile.id, unlockDate: .now.addingTimeInterval(3600), selectedUTXOIDs: [])
            XCTAssertTrue(source.saveTimeLockedSetupDraft(timeDraft))
            XCTAssertTrue(source.recordTimeLockedFunding(id: timeDraft.id, transactionID: String(repeating: "a", count: 64),
                descriptor: time, amountSompi: 50_000_000, covenantID: String(repeating: "b", count: 64), outputIndex: 0))
            let document = try source.recoveryDocument(for: profile)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
            XCTAssertEqual(object["network"] as? String, network.rawValue)
            _ = try await target.restoreRecoveryDocument(document, for: restored, engine: engine)
            XCTAssertEqual(target.vaults.first?.vaultAddress, descriptor.vaultAddress)
            XCTAssertEqual(target.timeLockedSetupDraft(id: timeDraft.id)?.vaultAddress, time.vaultAddress)
            target.rename(id: vault.id, to: "Local name")
            let pending = try await engine.deriveProtectedVaultPendingWithRecovery(vault: vault, destination: destination)
            XCTAssertTrue(source.recordPendingWithdrawal(id: vault.id, destination: destination, pendingAddress: pending.pendingAddress,
                transactionID: String(repeating: "d", count: 64)))
            let updated = try source.recoveryDocument(for: profile)
            let merged = try await target.restoreRecoveryDocument(updated, for: restored, engine: engine)
            XCTAssertEqual(merged.updatedRecords, 1)
            XCTAssertEqual(target.vaults.first?.pendingWithdrawals.count, 1)
            XCTAssertEqual(target.vaults.first?.displayName, "Local name")
            let snapshot = target.vaults
            object["network"] = network == .mainnet ? "testnet-10" : "mainnet"
            do { _ = try await target.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: object)), for: restored, engine: engine); XCTFail("Wrong-network backup must fail") } catch { }
            XCTAssertEqual(target.vaults, snapshot)
            object["network"] = network.rawValue
            var records = try XCTUnwrap(object["vaults"] as? [[String: Any]])
            records[0]["redeemScriptHex"] = "51"; object["vaults"] = records
            do { _ = try await target.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: object)), for: restored, engine: engine); XCTFail("Altered contract must fail") } catch { }
            XCTAssertEqual(target.vaults, snapshot)
        }
    }

    func testProtectedVaultMaturityPresentationUsesVerifiedScoreAndOutput() throws {
        let tx = String(repeating: "a", count: 64)
        let pending = ProtectedVault.PendingWithdrawal(destinationAddress: "destination", pendingAddress: "pending",
            transactionID: tx, outputIndex: 0, pendingBlockDAAScore: 1000)
        let vault = ProtectedVault(profileID: UUID(), amount: 1, approvedAddresses: ["approved"],
            delayDays: 0, delayHours: 0, delayMinutes: 1, status: .pendingWithdrawal,
            pendingWithdrawals: [pending])
        for network in [KaspaNetwork.mainnet.title, KaspaNetwork.testnet10.title] {
            var info = ProtectedVaultRefreshInfo(checkedAt: .now, network: network, nodeLabel: "automatic",
                                                 currentDAAScore: 1599)
            XCTAssertFalse(ProtectedVaultMaturityPresentation.isMature(vault, info: info, network: network, nodeLabel: "automatic"))
            info.currentDAAScore = 1600
            XCTAssertTrue(ProtectedVaultMaturityPresentation.isMature(vault, info: info, network: network, nodeLabel: "automatic"))
            XCTAssertFalse(ProtectedVaultMaturityPresentation.isMature(vault, info: info, network: network, nodeLabel: "other"))
            XCTAssertFalse(ProtectedVaultMaturityPresentation.hasReview(pending, info: info))
            info.matureReviewOutpoints = [tx + ":0": 1000]
            let restored = try JSONDecoder().decode(ProtectedVaultRefreshInfo.self, from: JSONEncoder().encode(info))
            XCTAssertTrue(ProtectedVaultMaturityPresentation.hasReview(pending, info: restored))
            let different = ProtectedVault.PendingWithdrawal(destinationAddress: "destination", pendingAddress: "pending",
                transactionID: String(repeating: "b", count: 64), outputIndex: 0, pendingBlockDAAScore: 1000)
            XCTAssertFalse(ProtectedVaultMaturityPresentation.hasReview(different, info: restored))
        }
    }

    func testCovenantNetworkActivationKeepsMainnetHardwareOnly() {
        XCTAssertTrue(CovenantNetworkPolicy.supports(.mainnet))
        XCTAssertTrue(CovenantNetworkPolicy.supports(.testnet10))
        XCTAssertFalse(CovenantNetworkPolicy.permitsLocalSigning(.mainnet), "Mainnet must never load a Testnet hot seed")
        XCTAssertTrue(CovenantNetworkPolicy.permitsLocalSigning(.testnet10))
    }

    func testLiveOutputEligibilityDoesNotDependOnHistoryAndRejectsWrongSources() throws {
        let script: [UInt8] = [0xaa,0x20] + Array(repeating: 1, count: 32) + [0x87]
        let funding = String(repeating: "a", count: 64), covenant = String(repeating: "c", count: 64)
        func output(amount: UInt64 = 50_000_000, spk: [UInt8]? = nil, tag: String? = nil, tx: String? = nil, index: UInt32 = 0) -> WalletUTXO {
            .init(txID: tx ?? funding, index: index, amount: amount, scriptPublicKey: spk ?? script,
                  blockDAAScore: 1_000, covenantID: tag ?? covenant)
        }
        let live = output()
        XCTAssertEqual(try VaultLiveOutputVerifier.verified([live], script: script), [live])
        XCTAssertTrue(try VaultLiveOutputVerifier.verified([], script: script).isEmpty, "Absence is not evidence authorizing a spend")
        XCTAssertTrue(try VaultLiveOutputVerifier.verified([output(amount: 0)], script: script).isEmpty)
        XCTAssertTrue(try VaultLiveOutputVerifier.verified([output(spk: [0x51])], script: script).isEmpty)
        XCTAssertTrue(try VaultLiveOutputVerifier.verified([output(tag: "bad")], script: script).isEmpty)
        XCTAssertThrowsError(try VaultLiveOutputVerifier.verified([live,live], script: script))
        var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
        draft.fundingTransactionID = funding; draft.fundingOutputIndex = 0; draft.amountSompi = live.amount; draft.covenantID = covenant
        XCTAssertEqual(try VaultLiveOutputVerifier.timeLocked([live], draft: draft, script: script), live)
        XCTAssertNil(try VaultLiveOutputVerifier.timeLocked([output(index: 1)], draft: draft, script: script))
        XCTAssertNil(try VaultLiveOutputVerifier.timeLocked([output(amount: 1)], draft: draft, script: script))
        XCTAssertNil(try VaultLiveOutputVerifier.timeLocked([output(tag: String(repeating: "d", count: 64))], draft: draft, script: script))
        XCTAssertTrue(VaultLiveOutputVerifier.unchanged(live, reviewed: live))
        XCTAssertFalse(VaultLiveOutputVerifier.unchanged(output(amount: 1), reviewed: live))
        XCTAssertFalse(VaultLiveOutputVerifier.unchanged(output(spk: [0x51]), reviewed: live))
        XCTAssertFalse(VaultLiveOutputVerifier.unchanged(output(tag: String(repeating: "d", count: 64)), reviewed: live))
        XCTAssertFalse(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1_599, blockDAA: live.blockDAAScore, delayDAA: 600))
        XCTAssertTrue(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1_600, blockDAA: live.blockDAAScore, delayDAA: 600))
    }

    func testSignedBodyIsDurableBeforeBroadcastAndStorageFailureThrows() async throws {
        let wire = "50534b423562376232323637366336663632363136633232336137623232363636313663366336323631363336623463366636333662353436393664363532323361366537353663366332633232363936343232336136653735366336633263323236393665373037353734343336663735366537343232336133313263323236393665373037353734373334643666363436393636363936313632366336353232336136363631366337333635326332323666373537343730373537343433366637353665373432323361333232633232366637353734373037353734373334643666363436393636363936313632366336353232336136363631366337333635326332323730373236663730373236393635373436313732363936353733323233613762323236363735366536343639366536373465363537343737366637323662323233613331326332323665363537343737366637323662353336393637366536393665363735303631373436383733323233613562356233313263333035643263356233303263333035643263356233323263333035643564326332323736363137353663373434363735366536343639366536373232336137343732373536353764326332323734373835363635373237333639366636653232336133313263323237363635373237333639366636653232336133303263323237383730373536323733323233613762376437643263323236393665373037353734373332323361356237623232363236393730333333323434363537323639373636313734363936663665373332323361376237643263323236363639366536313663353336333732363937303734353336393637323233613665373536633663326332323664363936653534363936643635323233613665373536633663326332323730363137323734363936313663353336393637373332323361376232323330333233313632363136333635363133383334363336313337333233313633333933353634333633373635363336313633363533313339363236333334333933393631333733373633333033333337333233363632363333383337333333393631363633363333333736323633363433383339363136323631363136363330333533383232336137623232373336333638366536663732373232323361323233313338333936323336363233363338333136353635363133373631363336363635363336363338333136333636333933323636363336313336333936333636363533343331363236323635363433303335333833363337363136363330363533393331363236313333363233383633363436363333363533373632333036363635333833363331363233353338363336323337333136333631333433363338333033303635363636353339363133313334333433353331333736323330333233363335333336343635333236313330363533333332333136353330333633383332333233343336333733383331333836363339333033383339333636353333323237643764326332323730373236353736363936663735373334663735373437303666363936653734323233613762323236393665363436353738323233613330326332323734373236313665373336313633373436393666366534393634323233613232333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333333332323764326332323730373236663730373236393635373436313732363936353733323233613762323236623631373335333639363736653635373234343635373236393736363137343639366636653232336137623232363336383631363936653232336132323732363536333635363937363635323232633232363936653634363537383232336133303764376432633232373236353634363536353664353336333732363937303734323233613665373536633663326332323733363537313735363536653633363532323361333032633232373336393637346637303433366637353665373432323361333132633232373336393637363836313733363835343739373036353232336133313263323237353734373836663435366537343732373932323361376232323631366436663735366537343232336133313330333033303330333033303330333033303330326332323632366336663633366234343631363135333633366637323635323233613331333033303330326332323639373334333666363936653632363137333635323233613636363136633733363532633232373336333732363937303734353037353632366336393633346236353739323233613232333033303330333033323330333136323631363336353631333833343633363133373332333136333339333536343336333736353633363136333635333133393632363333343339333936313337333736333330333333373332333636323633333833373333333936313636333633333337363236333634333833393631363236313631363633303335333836313633323237643764356432633232366637353734373037353734373332323361356237623232363136643666373536653734323233613335333033303330333033303330333033303330326332323632363937303333333234343635373236393736363137343639366636653733323233613762376432633232363336663736363536653631366537343432363936653634363936653637323233613762323236313735373436383666373236393761363936653637343936653730373537343232336133303263323236333666373636353665363136653734343936343232336132323331333436333337363636323330333936343331363233383633363436353336333836323334363233353636333133353330333633363633333633363332333736363632363333323632333036323636333433373334333333363335333433343339333536353632333836323338363536363330333533333336333833323339323237643263323237303732366637303732363936353734363137323639363537333232336137623764326332323732363536343635363536643533363337323639373037343232336136653735366336633263323237333633373236393730373435303735363236633639363334623635373932323361323233303330333033303631363133323330333733373332333233363330333336353333333633303636333333393633363433383337333736343633363336323636363533313339363233323631363233343331333233353339363633383333333736323338363633333632363533393635363136313339333833303338333236313337333833323636333333373336333733383337323237643263376232323631366436663735366537343232336133343339333933393335333033303330333033303263323236323639373033333332343436353732363937363631373436393666366537333232336137623764326332323633366637363635366536313665373434323639366536343639366536373232336136653735366336633263323237303732366637303732363936353734363137323639363537333232336137623764326332323732363536343635363536643533363337323639373037343232336136653735366336633263323237333633373236393730373435303735363236633639363334623635373932323361323233303330333033303332333033323337333633323332333236323337363236363336333236363636363336353334333433383332363333333633333433303631363136313332333536353332333136353636333033363634333233373633363333393331363333323331333736323334333633343339333833323634333033343332363433333333363636353631363332323764356437643564"
        let engine = KasSignerEngine()
        let suite = "VaultHistoryPersistence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let source = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let profileID = UUID()
        try await source.rememberSignedVaultTransaction(wire, profileID: profileID, engine: engine)
        XCTAssertEqual(source.historyBodies(for: profileID).count, 1)
        XCTAssertTrue(source.vaults.isEmpty, "Saving a body is not proof of funding or a spend")
        let reloaded = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(reloaded.historyBodies(for: profileID), source.historyBodies(for: profileID))
        try await reloaded.rememberSignedVaultTransaction(wire, profileID: profileID, engine: engine)
        XCTAssertEqual(reloaded.historyBodies(for: profileID).count, 1)
        let blocked = directory.appending(path: "not-a-directory")
        try Data("blocked".utf8).write(to: blocked)
        let failed = ProtectedVaultStore(defaults: defaults, protectedStorage: ProtectedWalletStorage(directoryURL: blocked))
        do { try await failed.rememberSignedVaultTransaction(wire, profileID: profileID, engine: engine); XCTFail("Storage failure must prevent broadcast preparation") } catch { }
        XCTAssertTrue(failed.historyBodies(for: profileID).isEmpty)
        XCTAssertNotNil(failed.storageError)
    }

    func testDurableHistoryRoundTripsAndRejectsTamperingWithoutChangingVaultState() async throws {
        let engine = KasSignerEngine()
        let id = "6396a62fb138f37cd5b3f2aad2b86a321e41166b7ff558e4ab92522dd89a586e"
        let publicBody = #"{"gas":"0","inputs":[{"computeBudget":10,"previousOutpoint":{"index":1,"transactionId":"27cf7cf8216e1a14ea49e638fb75297fd1fa9b051b5b902a568f0998d6154303"},"sequence":"0","sigOpCount":0,"signatureScript":"41d1327f0f3a0fcbb2d1eb5cb942b3ef1132f0e218255e4253a60797127f517f330bc18db172ffda700c756aa9478cc7dd0a8bbb20c57c10f4ac6394633e3f74ad01"}],"lockTime":"0","mass":"1800","outputs":[{"amount":"2500000000","covenant":{"authorizingInput":0,"covenantId":"3bbf97ff676cb14ac902d9b892ce5596623c9fa2a38032cd2ef6e8fd1d309bb4"},"scriptPublicKey":{"scriptPublicKey":"aa2001225e8a0ebe0f0bf60a6d1e6ff6548ff1dcfd4f4602c919f26f067926c3262d87","version":0}},{"amount":"2499566400","covenant":null,"scriptPublicKey":{"scriptPublicKey":"206667dcd6b123fdefcc98440b54ac34b876d269b18602adfbfc5995d7aa2851c4ac","version":0}}],"payload":"","subnetworkId":"0000000000000000000000000000000000000000","version":1}"#
        for network in KaspaNetwork.allCases {
            let (source, cleanSource) = try store(); defer { cleanSource() }
            let (target, cleanTarget) = try store(); defer { cleanTarget() }
            let profile = WalletProfile(name: "Source", kpub: "public-history-account", network: network.rawValue)
            let restored = WalletProfile(name: "Restored", kpub: profile.kpub, network: network.rawValue)
            let draft = TimeLockedVaultSetupDraft(profileID: profile.id, unlockDate: .now, selectedUTXOIDs: [])
            XCTAssertTrue(source.saveTimeLockedSetupDraft(draft))
            let oldDocument = try source.recoveryDocument(for: profile)
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: oldDocument.data) as? [String: Any])
            object["historyBodies"] = [["transactionID": id, "body": publicBody]]
            let enriched = ProtectedVaultRecoveryDocument(data: try JSONSerialization.data(withJSONObject: object))
            _ = try await source.restoreRecoveryDocument(enriched, for: profile, engine: engine)
            let canonical = try await engine.verifyVaultHistoryBody(publicBody, transactionID: id)
            XCTAssertEqual(source.historyBodies(for: profile.id), [.init(transactionID: id, body: canonical)])
            XCTAssertEqual(source.timeLockedSetupDraft(id: draft.id)?.step, draft.step, "Historical bodies cannot change current vault status")
            let exported = try source.recoveryDocument(for: profile)
            _ = try await target.restoreRecoveryDocument(exported, for: restored, engine: engine)
            XCTAssertEqual(target.historyBodies(for: restored.id), source.historyBodies(for: profile.id))
            XCTAssertTrue(target.historyBodies(for: profile.id).isEmpty, "History belongs to the restored account identity")
            _ = try await target.restoreRecoveryDocument(oldDocument, for: restored, engine: engine)
            XCTAssertEqual(target.historyBodies(for: restored.id).count, 1, "Older files cannot discard verified history")
            let records = target.timeLockedSetupDrafts
            object["historyBodies"] = [["transactionID": String(repeating: "0", count: 64), "body": publicBody]]
            do { _ = try await target.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: object)), for: restored, engine: engine); XCTFail("Forged body ID must fail") } catch { }
            XCTAssertEqual(target.historyBodies(for: restored.id).count, 1)
            XCTAssertEqual(target.timeLockedSetupDrafts, records, "Failed import must be atomic")
            let reassociated = WalletProfile(name: "Re-added", kpub: profile.kpub, network: network.rawValue)
            XCTAssertTrue(target.reassociateVaults(to: reassociated))
            XCTAssertEqual(target.historyBodies(for: reassociated.id).count, 1)
        }
    }

    func testCachedBodiesAvoidPrunedBlockRequestsButStillRequireCurrentAcceptance() async throws {
        for network in KaspaNetwork.allCases {
            let funding = String(repeating: "a", count: 64), claim = String(repeating: "b", count: 64)
            let block = String(repeating: "c", count: 64), address = network.addressPrefix + "root"
            var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
            draft.fundingTransactionID = funding; draft.fundingOutputIndex = 0; draft.vaultAddress = address
            var bodyRequests: [String] = []
            let client = ExternalVaultDiscoveryClient(network: network, cachedBody: { id in
                bodyRequests.append(id)
                return try ExternalVaultDiscoveryClient.encodeBody(["inputs": [["previousOutpoint": ["transactionId": funding, "index": 0]]]])
            }, fetchBody: { _,_ in XCTFail("Pruned node body must not be requested when cached"); throw ExternalVaultDiscoveryError.incompleteHistory }, fetch: { request in
                XCTAssertTrue(request.url!.path.hasSuffix("full-transactions-page"), "Cached source must not require old transaction metadata")
                return try self.response(request, json: [["transaction_id": claim, "block_hash": [block], "inputs": [["previous_outpoint_address": address]]]])
            })
            let unverified = try await client.discoverTimeLockedClaim(draft: draft) { _,_,_,_ in nil }
            XCTAssertNil(unverified, "Saved bodies cannot manufacture current acceptance")
            XCTAssertEqual(bodyRequests, [funding,claim])
            do {
                _ = try await client.discoverTimeLockedClaim(draft: draft) { _,_,_,_ in throw ExternalVaultDiscoveryError.incompleteHistory }
                XCTFail("Unavailable acceptance must remain a failure")
            } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
        }
    }

    func testHistoryUsesNodeBodiesAndStillRequiresAcceptanceOnBothNetworks() async throws {
        for network in KaspaNetwork.allCases {
            let funding = String(repeating: "a", count: 64), terminal = String(repeating: "b", count: 64)
            let block = String(repeating: "c", count: 64), address = network.addressPrefix + "root"
            var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
            draft.fundingTransactionID = funding; draft.fundingOutputIndex = 0; draft.vaultAddress = address
            var nodeRequests: [String] = []
            let client = ExternalVaultDiscoveryClient(network: network, fetchBody: { id, hashes in
                XCTAssertEqual(hashes, [block]); nodeRequests.append(id)
                return try ExternalVaultDiscoveryClient.encodeBody([
                    "lockTime": "637453829", "inputs": [["sequence": "0", "previousOutpoint": ["transactionId": funding, "index": "0"]]]
                ])
            }, fetch: { request in
                if request.url!.path.hasSuffix("full-transactions-page") {
                    return try self.response(request, json: [["transaction_id": terminal, "block_hash": [block],
                        "inputs": [["previous_outpoint_address": address]]]])
                }
                XCTAssertEqual(request.url!.path, "/transactions/\(funding)", "REST block bodies must not be used")
                return try self.response(request, json: ["transaction_id": funding, "block_hash": [block]])
            })
            let missingProof = try await client.discoverTimeLockedClaim(draft: draft) { parent, spend, id, hash in
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(spend.utf8)) as? [String: Any])
                XCTAssertEqual(body["lockTime"] as? String, "637453829")
                XCTAssertFalse(parent.isEmpty); XCTAssertEqual(id, terminal); XCTAssertEqual(hash, block)
                return nil
            }
            XCTAssertNil(missingProof, "A complete node body is not itself acceptance evidence")
            XCTAssertEqual(nodeRequests, [funding, terminal])
        }
    }

    func testHistoryRequiresCompletePaginationAndResolvedInputs() async throws {
        var requests = 0
        let client = ExternalVaultDiscoveryClient(fetch: { request in
            requests += 1
            return try self.response(request, json: [["transaction_id": String(repeating: "a", count: 64), "inputs": []]],
                                     headers: ["X-Next-Page-Before": "7"])
        })
        do { _ = try await client.history(address: rootAddress); XCTFail("Repeated cursor must fail") }
        catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
        XCTAssertEqual(requests, 2)
        let unresolved = ExternalVaultDiscoveryClient(fetch: { request in
            try self.response(request, json: [["transaction_id": String(repeating: "a", count: 64),
                "inputs": [["previous_outpoint_hash": String(repeating: "f", count: 64), "previous_outpoint_index": "0"]]]])
        })
        do {
            _ = try await unresolved.discover(vault: vault()) { _,_,_,_ in XCTFail("Unresolved hint cannot verify"); return nil }
            XCTFail("Unresolved previous address must be an explicit incomplete-history failure")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
    }
    func testClientFetchesFullBodiesAndPreservesUInt64AcrossBridge() async throws {
        let first = candidate("a"), second = candidate("b")
        let block = String(repeating: "d", count: 64), parentBlock = String(repeating: "e", count: 64)
        let parent = String(repeating: "f", count: 64)
        var paths: [String] = []
        var page = 0
        func body(_ id: String) -> [String:Any] {
            ["verboseData": ["transactionId": id], "version": 1, "lockTime": 0, "gas": 0,
             "subnetworkId": String(repeating: "0", count: 40), "payload": "",
             "inputs": [["previousOutpoint": ["transactionId": parent, "index": 0],
                         "sequence": NSNumber(value: UInt64.max), "signatureScript": "00"]], "outputs": []]
        }
        let client = ExternalVaultDiscoveryClient(fetch: { request in
            paths.append(request.url!.path)
            if request.url!.path.hasSuffix("full-transactions-page") {
                page += 1
                let id = page == 1 ? first.transactionID : second.transactionID
                return try self.response(request, json: [["transaction_id": id, "block_hash": [block],
                    "inputs": [["previous_outpoint_address": self.rootAddress]]]],
                    headers: page == 1 ? ["X-Next-Page-Before": "7"] : [:])
            }
            if request.url!.path == "/transactions/\(parent)" {
                return try self.response(request, json: ["transaction_id": parent, "block_hash": [parentBlock]])
            }
            if request.url!.path == "/blocks/\(block)" {
                return try self.response(request, json: ["transactions": [body(first.transactionID), body(second.transactionID)]])
            }
            if request.url!.path == "/blocks/\(parentBlock)" {
                return try self.response(request, json: ["transactions": [body(parent)]])
            }
            XCTFail("Unexpected discovery request"); throw ExternalVaultDiscoveryError.incompleteHistory
        })
        var verifications = 0
        let found = try await client.discover(vault: vault()) { root, parentJSON, spendJSON, id in
            XCTAssertEqual(root, "00")
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(spendJSON.utf8)) as? [String:Any])
            let inputs = try XCTUnwrap(object["inputs"] as? [[String:Any]])
            XCTAssertEqual(inputs[0]["sequence"] as? String, String(UInt64.max))
            XCTAssertFalse(parentJSON.isEmpty)
            verifications += 1
            return id == first.transactionID ? first : second
        }
        XCTAssertEqual(found, [first, second])
        XCTAssertEqual(verifications, 2)
        XCTAssertEqual(paths.filter { $0 == "/blocks/\(block)" }.count, 1)
        XCTAssertEqual(paths.filter { $0 == "/blocks/\(parentBlock)" }.count, 1)
        page = 0
        var historicalIDs: [String] = []
        let noLive = try await client.discover(vault: vault(), inspectMissing: { root, parentJSON, spendJSON, id, _ in
            XCTAssertEqual(root, "00")
            XCTAssertFalse(parentJSON.isEmpty); XCTAssertFalse(spendJSON.isEmpty)
            historicalIDs.append(id)
        }) { _,_,_,_ in nil }
        XCTAssertTrue(noLive.isEmpty, "Historical bodies cannot be promoted to live pending outputs")
        XCTAssertEqual(historicalIDs.sorted(), [first.transactionID,second.transactionID])
    }
    func testVerifiedRefreshSeparatesSameAddressOutputsAndCompletionKeepsRemainingFunds() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let vault = vault(); XCTAssertTrue(store.add(vault))
        let first = candidate("a"), second = candidate("b")
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: vault, roots: [], pendingUTXOs: [],
            discovered: [first,second], info: info))
        let refreshed = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(refreshed.pendingWithdrawals.count, 2)
        XCTAssertEqual(Set(refreshed.pendingWithdrawals.compactMap(\.pendingOutpoint)).count, 2)
        XCTAssertEqual(refreshed.lockedSompi, 100_000_000)
        func live(_ candidate: VerifiedExternalPendingWithdrawal, daa: UInt64) -> WalletUTXO {
            WalletUTXO(txID: candidate.transactionID, index: 0, amount: candidate.amount,
                scriptPublicKey: candidate.scriptPublicKey, blockDAAScore: daa, covenantID: candidate.covenantID)
        }
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: refreshed, roots: [],
            pendingUTXOs: [live(second, daa: 2_000), live(first, daa: 1_001)], discovered: [], info: info))
        let exact = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(exact.pendingWithdrawals.first { $0.pendingOutpoint == first.outpoint }?.pendingBlockDAAScore, 1_001)
        XCTAssertEqual(exact.pendingWithdrawals.first { $0.pendingOutpoint == second.outpoint }?.pendingBlockDAAScore, 2_000)
        let firstPending = try XCTUnwrap(refreshed.pendingWithdrawals.first { $0.pendingOutpoint == first.outpoint })
        XCTAssertTrue(store.completePendingWithdrawal(id: vault.id, pendingID: firstPending.id,
            transactionID: String(repeating: "1", count: 64), outcome: .recovery))
        let remaining = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(remaining.status, .pendingWithdrawal)
        XCTAssertEqual(remaining.lockedSompi, 50_000_000)
        XCTAssertFalse(store.recordPendingWithdrawal(id: vault.id, destination: first.destinationAddress,
            pendingAddress: first.pendingAddress, transactionID: first.transactionID))
        XCTAssertEqual(remaining.pendingWithdrawals.filter { $0.completedAt == nil }.count, 1)
        let record = try XCTUnwrap(remaining.pendingWithdrawals.first { $0.completedAt == nil })
        let wrong = WalletUTXO(txID: first.transactionID, index: 0, amount: second.amount,
            scriptPublicKey: second.scriptPublicKey, blockDAAScore: 1000, covenantID: second.covenantID)
        XCTAssertFalse(record.matches(wrong), "Same-address output must not supply another withdrawal's DAA")
        let encoded = try JSONEncoder().encode(remaining)
        let decoded = try JSONDecoder().decode(ProtectedVault.self, from: encoded)
        XCTAssertEqual(decoded, remaining)
    }
    func testRootWithdrawalRetainsActivePendingBalanceAndLegacyPendingDefaults() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let vault = vault(); XCTAssertTrue(store.add(vault))
        let candidate = candidate()
        let root = WalletUTXO(txID: String(repeating: "f", count: 64), index: 1, amount: 100_000_000,
            scriptPublicKey: candidate.scriptPublicKey, blockDAAScore: 1, covenantID: candidate.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: vault, roots: [root], pendingUTXOs: [], discovered: [candidate], info: info))
        XCTAssertTrue(store.recordApprovedSpend(id: vault.id, transactionID: String(repeating: "1", count: 64), remainingFundingUTXOs: []))
        let remaining = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(remaining.status, .pendingWithdrawal)
        XCTAssertEqual(remaining.lockedSompi, candidate.amount)
        XCTAssertNil(remaining.approvedWithdrawalTransactionID)
        let pending = try XCTUnwrap(remaining.pendingWithdrawals.first)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String:Any])
        for key in ["outputIndex", "covenantID", "amountSompi"] { object.removeValue(forKey: key) }
        let legacy = try JSONDecoder().decode(ProtectedVault.PendingWithdrawal.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(legacy.pendingOutpoint, candidate.outpoint)
        let output = WalletUTXO(txID: candidate.transactionID, index: 0, amount: candidate.amount,
            scriptPublicKey: candidate.scriptPublicKey, blockDAAScore: candidate.pendingBlockDAAScore, covenantID: candidate.covenantID)
        XCTAssertTrue(legacy.matches(output))
    }

    func testVanishedRootRequiresVerifiedExplanation() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let vault = vault(fundingOutpoints: [candidate().sourceOutpoint]); XCTAssertTrue(store.add(vault))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: vault, roots: [], pendingUTXOs: [], discovered: [], info: info))
        XCTAssertEqual(store.vaults.first, vault)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: vault, roots: [], pendingUTXOs: [], discovered: [candidate()], info: info))
        XCTAssertEqual(store.vaults.first?.status, .pendingWithdrawal)
    }

    func testExternalRecoveryClosesOnlyTheVerifiedPendingOutput() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let original = vault(); XCTAssertTrue(store.add(original))
        let first = candidate("a"), second = candidate("b")
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [first,second], info: info))
        let snapshot = try XCTUnwrap(store.vaults.first)
        let completion = VerifiedExternalPendingCompletion(transactionID: String(repeating: "1", count: 64),
            sourceOutpoint: first.outpoint, outcome: .recovery)
        let sibling = WalletUTXO(txID: second.transactionID, index: 0, amount: second.amount,
            scriptPublicKey: second.scriptPublicKey, blockDAAScore: 2000, covenantID: second.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [], pendingUTXOs: [sibling],
            discovered: [], completions: [completion], info: info))
        let remaining = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(remaining.status, .pendingWithdrawal)
        XCTAssertEqual(remaining.lockedSompi, second.amount)
        XCTAssertEqual(remaining.pendingWithdrawals.first { $0.pendingOutpoint == first.outpoint }?.completionOutcome, .recovery)
        let last = VerifiedExternalPendingCompletion(transactionID: String(repeating: "2", count: 64),
            sourceOutpoint: second.outpoint, outcome: .delayCompleted)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: remaining, roots: [], pendingUTXOs: [],
            discovered: [], completions: [last], info: info))
        let spent = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(spent.status, .spent)
        XCTAssertEqual(spent.lockedSompi, 0)
        XCTAssertTrue(spent.pendingWithdrawals.allSatisfy { $0.completedAt != nil })
        XCTAssertEqual(spent.pendingWithdrawals.first { $0.pendingOutpoint == second.outpoint }?.completionTransactionID, last.transactionID)
    }

    func testCompletionConflictFailsAtomicallyAndRemainingRootStaysActive() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let original = vault(); XCTAssertTrue(store.add(original))
        let first = candidate()
        let root = WalletUTXO(txID: String(repeating: "f", count: 64), index: 1, amount: 10_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [root], pendingUTXOs: [], discovered: [first], info: info))
        let snapshot = try XCTUnwrap(store.vaults.first)
        let completion = VerifiedExternalPendingCompletion(transactionID: String(repeating: "1", count: 64),
            sourceOutpoint: first.outpoint, outcome: .recovery)
        let live = WalletUTXO(txID: first.transactionID, index: 0, amount: first.amount,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [root], pendingUTXOs: [live],
            discovered: [], completions: [completion], info: info))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [root], pendingUTXOs: [],
            discovered: [], completions: [completion,completion], info: info))
        XCTAssertEqual(store.vaults.first, snapshot)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [root], pendingUTXOs: [],
            discovered: [], completions: [completion], info: info))
        XCTAssertEqual(store.vaults.first?.status, .active)
        XCTAssertEqual(store.vaults.first?.lockedSompi, root.amount)
    }

    func testCompletionClientRequiresExactOutpointAndNodeVerifiedResult() async throws {
        let first = candidate()
        let pending = ProtectedVault.PendingWithdrawal(destinationAddress: first.destinationAddress,
            pendingAddress: first.pendingAddress, transactionID: first.transactionID)
        let terminalID = String(repeating: "1", count: 64), block = String(repeating: "d", count: 64)
        let completion = VerifiedExternalPendingCompletion(transactionID: terminalID, sourceOutpoint: first.outpoint, outcome: .recovery)
        let client = ExternalVaultDiscoveryClient(fetch: { request in
            if request.url!.path.hasSuffix("full-transactions-page") {
                return try self.response(request, json: [["transaction_id": terminalID, "block_hash": [block],
                    "inputs": [["previous_outpoint_address": first.pendingAddress]]]])
            }
            if request.url!.path == "/transactions/\(first.transactionID)" {
                return try self.response(request, json: ["transaction_id": first.transactionID, "block_hash": [block]])
            }
            return try self.response(request, json: ["transactions": [
                ["verboseData": ["transactionId": first.transactionID]],
                ["verboseData": ["transactionId": terminalID], "inputs": [["previousOutpoint": ["transactionId": first.transactionID, "index": 0]]]]]])
        })
        var calls = 0
        let found = try await client.discoverCompletions(vault: vault(), missing: [pending]) { item, parent, spend, id, hash in
            calls += 1
            XCTAssertEqual(item.pendingOutpoint, first.outpoint)
            XCTAssertEqual(id, terminalID); XCTAssertEqual(hash, block)
            XCTAssertFalse(parent.isEmpty); XCTAssertFalse(spend.isEmpty)
            return completion
        }
        XCTAssertEqual(found, [completion]); XCTAssertEqual(calls, 1)
        do {
            _ = try await client.discoverCompletions(vault: vault(), missing: [pending]) { _,_,_,_,_ in nil }
            XCTFail("Indexer inclusion without node acceptance must not complete a withdrawal")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
    }

    func testExternalRootCompletionMarksSpentOnlyAfterEveryKnownRootIsExplained() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let source = candidate().sourceOutpoint
        let original = vault(fundingOutpoints: [source]); XCTAssertTrue(store.add(original))
        let completion = VerifiedExternalRootCompletion(transactionID: String(repeating: "1", count: 64),
            sourceOutpoint: source, outcome: .approved)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [], info: info))
        XCTAssertEqual(store.vaults.first, original)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [],
            discovered: [], rootCompletions: [completion], info: info))
        XCTAssertEqual(store.vaults.first?.status, .spent)
        XCTAssertEqual(store.vaults.first?.lockedSompi, 0)
        XCTAssertEqual(store.vaults.first?.approvedWithdrawalTransactionID, completion.transactionID)
    }

    func testExternalRootRecoveryPreservesOtherRootAndPendingFunds() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate()
        let root = WalletUTXO(txID: String(repeating: "e", count: 64), index: 0, amount: 10_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        let other = WalletUTXO(txID: String(repeating: "e", count: 64), index: 1, amount: 20_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        let original = vault(); XCTAssertTrue(store.add(original))
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [root,other], pendingUTXOs: [], discovered: [first], info: info))
        let snapshot = try XCTUnwrap(store.vaults.first)
        let pending = WalletUTXO(txID: first.transactionID, index: 0, amount: first.amount,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        let completion = VerifiedExternalRootCompletion(transactionID: String(repeating: "1", count: 64),
            sourceOutpoint: root.id, outcome: .recovery)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [other], pendingUTXOs: [pending],
            discovered: [], rootCompletions: [completion], info: info))
        let refreshed = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(refreshed.status, .pendingWithdrawal)
        XCTAssertEqual(refreshed.lockedSompi, other.amount + first.amount)
        XCTAssertEqual(refreshed.fundingOutpoints, [other.id])
        XCTAssertNil(refreshed.approvedWithdrawalTransactionID, "Partial root completion must not mark the entire vault spent")
        XCTAssertEqual(refreshed.pendingWithdrawals.first?.completedAt, nil)
    }

    func testConflictingRootCompletionProofCannotOverwriteLiveOrUnknownSources() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate()
        let root = WalletUTXO(txID: String(repeating: "f", count: 64), index: 0, amount: 10_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        let original = vault(fundingOutpoints: [root.id]); XCTAssertTrue(store.add(original))
        let proof = VerifiedExternalRootCompletion(transactionID: String(repeating: "1", count: 64), sourceOutpoint: root.id, outcome: .recovery)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [root], pendingUTXOs: [], discovered: [], rootCompletions: [proof], info: info))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [], rootCompletions: [proof,proof], info: info))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [first], rootCompletions: [proof], info: info))
        let wrong = VerifiedExternalRootCompletion(transactionID: proof.transactionID, sourceOutpoint: first.outpoint, outcome: .approved)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [], rootCompletions: [wrong], info: info))
        XCTAssertEqual(store.vaults.first, original)
    }

    func testRootCompletionClientRequiresNodeAcceptanceForExactSource() async throws {
        let sourceID = String(repeating: "f", count: 64), terminalID = String(repeating: "1", count: 64)
        let source = "\(sourceID):0", block = String(repeating: "d", count: 64)
        let completion = VerifiedExternalRootCompletion(transactionID: terminalID, sourceOutpoint: source, outcome: .recovery)
        let client = ExternalVaultDiscoveryClient(fetch: { request in
            if request.url!.path.hasSuffix("full-transactions-page") {
                return try self.response(request, json: [["transaction_id": terminalID, "block_hash": [block],
                    "inputs": [["previous_outpoint_address": self.rootAddress]]]])
            }
            if request.url!.path == "/transactions/\(sourceID)" {
                return try self.response(request, json: ["transaction_id": sourceID, "block_hash": [block]])
            }
            return try self.response(request, json: ["transactions": [
                ["verboseData": ["transactionId": sourceID]],
                ["verboseData": ["transactionId": terminalID], "inputs": [["previousOutpoint": ["transactionId": sourceID, "index": 0]]],
                 "outputs": [["scriptPublicKey": ["scriptPublicKey": "20" + String(repeating: "0", count: 64) + "ac"]]]]]])
        })
        let result = try await client.discoverRootCompletions(vault: vault(fundingOutpoints: [source]), missing: [source]) { parent, spend, id, outpoint, hash in
            XCTAssertFalse(parent.isEmpty); XCTAssertFalse(spend.isEmpty)
            XCTAssertEqual(id, terminalID); XCTAssertEqual(outpoint, source); XCTAssertEqual(hash, block)
            return completion
        }
        XCTAssertEqual(result, [completion])
        do {
            _ = try await client.discoverRootCompletions(vault: vault(), missing: [source]) { _,_,_,_,_ in nil }
            XCTFail("A missing root and indexer inclusion do not prove acceptance")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
    }

    private func closedLifecycle(_ live: VerifiedExternalPendingWithdrawal,
        outcome: ProtectedVault.PendingWithdrawal.CompletionOutcome = .recovery) -> VerifiedExternalPendingLifecycle {
        .init(candidate: .init(transactionID: live.transactionID, sourceOutpoint: live.sourceOutpoint,
            destinationAddress: live.destinationAddress, pendingAddress: live.pendingAddress,
            amount: live.amount, covenantID: live.covenantID),
            completion: .init(transactionID: String(repeating: "1", count: 64), sourceOutpoint: live.outpoint, outcome: outcome))
    }

    func testEntireMissedPendingLifecycleClosesAndSurvivesBackupEncoding() throws {
        for outcome in [ProtectedVault.PendingWithdrawal.CompletionOutcome.recovery, .delayCompleted] {
            let (store, cleanup) = try store(); defer { cleanup() }
            let first = candidate(), lifecycle = closedLifecycle(candidate(), outcome: outcome)
            let original = vault(fundingOutpoints: [first.sourceOutpoint]); XCTAssertTrue(store.add(original))
            XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [], info: info),
                "A missing output without accepted completion cannot create a closed record")
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [],
                completedLifecycles: [lifecycle], info: info))
            let spent = try XCTUnwrap(store.vaults.first), pending = try XCTUnwrap(spent.pendingWithdrawals.first)
            XCTAssertEqual(spent.status, .spent); XCTAssertEqual(spent.lockedSompi, 0)
            XCTAssertEqual(pending.pendingOutpoint, first.outpoint)
            XCTAssertEqual(pending.destinationAddress, first.destinationAddress)
            XCTAssertEqual(pending.completionTransactionID, lifecycle.completion.transactionID)
            XCTAssertEqual(pending.completionOutcome, outcome)
            XCTAssertNotNil(pending.completedAt)
            XCTAssertNil(pending.pendingBlockDAAScore, "Historical completion must not invent a block DAA")
            XCTAssertEqual(try JSONDecoder().decode(ProtectedVault.self, from: JSONEncoder().encode(spent)), spent)
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: spent, roots: [], pendingUTXOs: [], discovered: [],
                completedLifecycles: [lifecycle], info: info))
            XCTAssertEqual(store.vaults.first?.pendingWithdrawals.count, 1)
            XCTAssertEqual(store.vaults.first?.pendingWithdrawals.first?.id, pending.id)
        }
    }

    func testMissedLifecyclePreservesOtherPendingAndRootFunds() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), sibling = candidate("b", sourceIndex: 2)
        let original = vault(); XCTAssertTrue(store.add(original))
        let consumed = WalletUTXO(txID: String(repeating: "f", count: 64), index: 0, amount: 100_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1, covenantID: first.covenantID)
        let remaining = WalletUTXO(txID: consumed.txID, index: 1, amount: 10_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1, covenantID: first.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [consumed,remaining], pendingUTXOs: [], discovered: [sibling], info: info))
        let snapshot = try XCTUnwrap(store.vaults.first)
        let liveSibling = WalletUTXO(txID: sibling.transactionID, index: 0, amount: sibling.amount,
            scriptPublicKey: sibling.scriptPublicKey, blockDAAScore: sibling.pendingBlockDAAScore, covenantID: sibling.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [remaining], pendingUTXOs: [liveSibling], discovered: [],
            completedLifecycles: [closedLifecycle(first)], info: info))
        let refreshed = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(refreshed.status, .pendingWithdrawal)
        XCTAssertEqual(refreshed.lockedSompi, remaining.amount + sibling.amount)
        XCTAssertEqual(refreshed.fundingOutpoints, [remaining.id])
        XCTAssertEqual(refreshed.pendingWithdrawals.filter { $0.completedAt == nil }.count, 1)
    }

    func testHistoricalCompletionPreservesKnownPendingIdentityAndDAA() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), original = vault(); XCTAssertTrue(store.add(original))
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [first], info: info))
        let snapshot = try XCTUnwrap(store.vaults.first), prior = try XCTUnwrap(snapshot.pendingWithdrawals.first)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [], pendingUTXOs: [], discovered: [],
            completedLifecycles: [closedLifecycle(first)], info: info))
        XCTAssertEqual(store.vaults.first?.pendingWithdrawals.first?.id, prior.id)
        XCTAssertEqual(store.vaults.first?.pendingWithdrawals.first?.pendingBlockDAAScore, prior.pendingBlockDAAScore)
        XCTAssertEqual(store.vaults.first?.status, .spent)
    }

    func testHistoricalCompletionRejectsConflictingOrLiveEvidenceAtomically() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), proof = closedLifecycle(candidate())
        let original = vault(fundingOutpoints: [first.sourceOutpoint]); XCTAssertTrue(store.add(original))
        let root = WalletUTXO(txID: String(repeating: "f", count: 64), index: 0, amount: 100_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1, covenantID: first.covenantID)
        let live = WalletUTXO(txID: first.transactionID, index: 0, amount: first.amount,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 1000, covenantID: first.covenantID)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [root], pendingUTXOs: [], discovered: [], completedLifecycles: [proof], info: info))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [live], discovered: [], completedLifecycles: [proof], info: info))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [], completedLifecycles: [proof,proof], info: info))
        let wrong = VerifiedExternalPendingLifecycle(candidate: proof.candidate,
            completion: .init(transactionID: proof.completion.transactionID, sourceOutpoint: candidate("b").outpoint, outcome: .recovery))
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [], completedLifecycles: [wrong], info: info))
        XCTAssertEqual(store.vaults.first, original)
    }

    func testSpentProtectedVaultReopensForTaggedDepositAndRetainsPriorReceipt() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), original = vault(fundingOutpoints: [first.sourceOutpoint])
        XCTAssertTrue(store.add(original))
        let receipt = VerifiedExternalRootCompletion(transactionID: String(repeating: "1", count: 64),
            sourceOutpoint: first.sourceOutpoint, outcome: .approved)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [],
            discovered: [], rootCompletions: [receipt], info: info))
        let spent = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(spent.status, .spent)
        let root = WalletUTXO(txID: String(repeating: "e", count: 64), index: 1, amount: 150_000_000,
            scriptPublicKey: first.scriptPublicKey, blockDAAScore: 2_000, covenantID: first.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: spent, roots: [root], pendingUTXOs: [], discovered: [], info: info))
        let reopened = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(reopened.status, .active)
        XCTAssertEqual(reopened.lockedSompi, root.amount)
        XCTAssertEqual(reopened.fundingOutpoints, [root.id])
        XCTAssertEqual(reopened.approvedWithdrawalTransactionID, receipt.transactionID)
        XCTAssertEqual(reopened.id, original.id)
        // Disappearance of the new deposit still needs verified spend evidence.
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: reopened, roots: [], pendingUTXOs: [], discovered: [], info: info))
        XCTAssertEqual(store.vaults.first, reopened)
    }

    func testSpentProtectedVaultShowsUnsupportedRefillAndReappearingOriginalRoot() throws {
        for tagged in [false, true] {
            let (store, cleanup) = try store(); defer { cleanup() }
            let first = candidate(), original = vault(fundingOutpoints: [first.sourceOutpoint])
            XCTAssertTrue(store.add(original))
            let receipt = VerifiedExternalRootCompletion(transactionID: String(repeating: "1", count: 64),
                sourceOutpoint: first.sourceOutpoint, outcome: .approved)
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [],
                discovered: [], rootCompletions: [receipt], info: info))
            let spent = try XCTUnwrap(store.vaults.first)
            let root = WalletUTXO(txID: String(repeating: "f", count: 64), index: 0, amount: 100_000_000,
                scriptPublicKey: first.scriptPublicKey, blockDAAScore: 2_000,
                covenantID: tagged ? first.covenantID : nil)
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: spent, roots: [root], pendingUTXOs: [], discovered: [], info: info))
            XCTAssertEqual(store.vaults.first?.status, tagged ? .active : .incompatibleFunding)
            XCTAssertEqual(store.vaults.first?.lockedSompi, root.amount)
            XCTAssertEqual(store.vaults.first?.fundingOutpoints, [root.id])
        }
    }

    func testSpentProtectedVaultCanDiscoverNewPendingLifecycle() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), original = vault(fundingOutpoints: [first.sourceOutpoint])
        XCTAssertTrue(store.add(original))
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original, roots: [], pendingUTXOs: [], discovered: [],
            completedLifecycles: [closedLifecycle(first)], info: info))
        let spent = try XCTUnwrap(store.vaults.first), closed = try XCTUnwrap(spent.pendingWithdrawals.first)
        let next = candidate("b", sourceIndex: 1)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: spent, roots: [], pendingUTXOs: [], discovered: [next], info: info))
        let reopened = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(reopened.status, .pendingWithdrawal)
        XCTAssertEqual(reopened.lockedSompi, next.amount)
        XCTAssertEqual(reopened.pendingWithdrawals.first { $0.id == closed.id }, closed)
        XCTAssertEqual(reopened.pendingWithdrawals.filter { $0.completedAt == nil }.first?.pendingOutpoint, next.outpoint)
    }

    func testLegacyRootReceiptInspectionRecoversExactSourceWithoutClaimingAcceptance() async throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let original = vault(); XCTAssertTrue(store.add(original))
        let id = String(repeating: "a",count: 64), parent = String(repeating: "f",count: 64), block = String(repeating: "d",count: 64)
        XCTAssertTrue(store.recordApprovedSpend(id: original.id,transactionID: id))
        let legacy = try XCTUnwrap(store.vaults.first)
        XCTAssertNil(legacy.spendReceipts)
        let proof = VerifiedExternalRootCompletion(transactionID: id,sourceOutpoint: "\(parent):1",outcome: .approved)
        let client = ExternalVaultDiscoveryClient(fetch: { request in
            if request.url!.path == "/transactions/\(id)" {
                return try self.response(request,json: ["transaction_id":id,"block_hash":[block]])
            }
            if request.url!.path == "/transactions/\(parent)" {
                return try self.response(request,json: ["transaction_id":parent,"block_hash":[block]])
            }
            return try self.response(request,json: ["transactions":[
                ["verboseData":["transactionId":parent]],
                ["verboseData":["transactionId":id],"inputs":[["previousOutpoint":["transactionId":parent,"index":1]]]]]])
        })
        let result = try await client.inspectRecordedRoots(vault: legacy) { parentBody,spendBody,tx,source in
            XCTAssertFalse(parentBody.isEmpty); XCTAssertFalse(spendBody.isEmpty)
            XCTAssertEqual(tx,id); XCTAssertEqual(source,proof.sourceOutpoint)
            return proof
        }
        XCTAssertEqual(result,[proof])
        XCTAssertEqual(store.vaults.first,legacy,"Body inspection alone cannot mark a receipt currently accepted")
        do {
            _ = try await client.inspectRecordedRoots(vault: legacy) { _,_,_,_ in
                .init(transactionID:id,sourceOutpoint:"\(parent):0",outcome:.approved)
            }
            XCTFail("Authenticated receipt must bind its exact source")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
    }

    func testSubmittedTimeLockDoesNotRevertDuringCatchupThenDetectsRealReorg() async throws {
        for network in KaspaNetwork.allCases {
            let (store, cleanup) = try store(); defer { cleanup() }
            var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
            draft.fundingTransactionID = String(repeating: "f", count: 64)
            draft.fundingOutputIndex = 0; draft.amountSompi = 100_000_000
            draft.covenantID = String(repeating: "c", count: 64); draft.step = .funded
            XCTAssertTrue(store.saveTimeLockedSetupDraft(draft))
            let txid = String(repeating: "1", count: 64)
            XCTAssertTrue(store.recordTimeLockedClaim(id: draft.id, transactionID: txid, fundingOutputIndex: 0))
            let submitted = try XCTUnwrap(store.timeLockedSetupDraft(id: draft.id))
            XCTAssertTrue(submitted.claimIsAwaitingAcceptance)
            let output = WalletUTXO(txID: draft.fundingTransactionID!, index: 0, amount: draft.amountSompi!,
                scriptPublicKey: [0], blockDAAScore: 1000, covenantID: draft.covenantID)
            let proof = VerifiedExternalTimeLockedClaim(transactionID: txid, sourceOutpoint: output.id)
            let info = ProtectedVaultRefreshInfo(checkedAt: .now, network: network.title, nodeLabel: "Controlled node")
            _ = store.beginPostBroadcastVerification(id: draft.id)
            var attempts = 0
            try await VaultPostBroadcastVerification.run(isCurrent: { true }, pause: { _ in }) {
                attempts += 1
                if attempts < 3 {
                    XCTAssertThrowsError(try store.applyTimeLockedObservation(snapshot: submitted,
                        matching: [output], claim: nil, info: info))
                    XCTAssertEqual(store.timeLockedSetupDraft(id: draft.id), submitted)
                    XCTAssertFalse(submitted.spendReceipts!.contains { $0.isReverted })
                    throw ExternalVaultDiscoveryError.claimVerificationPending
                }
                XCTAssertTrue(try store.applyTimeLockedObservation(snapshot: submitted, matching: [], claim: proof, info: info))
            }
            XCTAssertEqual(attempts, 3)
            let accepted = try XCTUnwrap(store.timeLockedSetupDraft(id: draft.id))
            XCTAssertFalse(accepted.claimIsAwaitingAcceptance)
            XCTAssertEqual(accepted.step, .spent)
            XCTAssertNil(accepted.spendReceipts?.first?.acceptancePending)
            // A now-proven claim must still reopen when its exact funding output returns.
            XCTAssertTrue(try store.applyTimeLockedObservation(snapshot: accepted, matching: [output], claim: nil, info: info))
            let reopened = try XCTUnwrap(store.timeLockedSetupDraft(id: draft.id))
            XCTAssertNil(reopened.claimTransactionID)
            XCTAssertEqual(reopened.step, .funded)
            XCTAssertTrue(try XCTUnwrap(reopened.spendReceipts?.first).isReverted)
            let merged = try VaultRecoveryMerge.timeLocked(reopened, accepted)
            XCTAssertNil(merged.claimTransactionID)
        }
    }

    func testUnverifiedTimeLockReceiptPersistsAndNeverClaimsAConfirmedReversion() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
        draft.fundingTransactionID = String(repeating: "f", count: 64)
        draft.amountSompi = 100_000_000; draft.covenantID = String(repeating: "c", count: 64)
        XCTAssertTrue(store.saveTimeLockedSetupDraft(draft))
        let txid = String(repeating: "1", count: 64)
        XCTAssertTrue(store.recordTimeLockedClaim(id: draft.id, transactionID: txid, fundingOutputIndex: 0))
        let submitted = try XCTUnwrap(store.timeLockedSetupDraft(id: draft.id))
        let restored = try JSONDecoder().decode(TimeLockedVaultSetupDraft.self, from: JSONEncoder().encode(submitted))
        XCTAssertTrue(restored.claimIsAwaitingAcceptance)
        XCTAssertTrue(restored.reidentified(to: restored.id).claimIsAwaitingAcceptance)
        let output = WalletUTXO(txID: draft.fundingTransactionID!, index: 0, amount: draft.amountSompi!,
            scriptPublicKey: [0], blockDAAScore: 1000, covenantID: draft.covenantID)
        // Outside automatic catch-up a live output may reopen, but a never-accepted receipt is unconfirmed, not reverted.
        XCTAssertTrue(try store.applyTimeLockedObservation(snapshot: submitted, matching: [output], claim: nil, info: info))
        let reopened = try XCTUnwrap(store.timeLockedSetupDraft(id: draft.id))
        XCTAssertNil(reopened.claimTransactionID)
        XCTAssertEqual(reopened.spendReceipts?.first?.acceptancePending, true)
        XCTAssertFalse(try XCTUnwrap(reopened.spendReceipts?.first).isReverted)
        XCTAssertNil(try VaultRecoveryMerge.timeLocked(reopened, restored).claimTransactionID)
    }

    func testLegacySpendReceiptDecodesWithoutAcceptanceFlag() throws {
        let json = "{\"sourceOutpoint\":\"\(String(repeating: "a", count: 64)):0\",\"transactionID\":\"\(String(repeating: "b", count: 64))\",\"kind\":\"timeClaim\"}"
        let receipt = try JSONDecoder().decode(VaultSpendReceipt.self, from: Data(json.utf8))
        XCTAssertNil(receipt.acceptancePending)
        XCTAssertFalse(receipt.isReverted)
        var reverted = receipt; reverted.invalidatedAt = .now
        XCTAssertTrue(reverted.isReverted)
    }

    func testClaimCannotRebindFundingIndexWhileRecordingSubmission() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
        draft.fundingTransactionID = String(repeating: "f", count: 64); draft.fundingOutputIndex = 2
        XCTAssertTrue(store.saveTimeLockedSetupDraft(draft))
        XCTAssertFalse(store.recordTimeLockedClaim(id: draft.id, transactionID: String(repeating: "1", count: 64), fundingOutputIndex: 0))
        XCTAssertEqual(store.timeLockedSetupDraft(id: draft.id), draft)
    }

    func testTimeLockReorgReopensLegacyClaimAndOldBackupCannotCloseItAgain() throws {
        for network in KaspaNetwork.allCases {
            let info = ProtectedVaultRefreshInfo(checkedAt: .now, network: network.title, nodeLabel: "Controlled node")
            let (store, cleanup) = try store(); defer { cleanup() }
            var old = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
            old.fundingTransactionID = String(repeating: "f", count: 64); old.fundingOutputIndex = nil
            old.amountSompi = 100_000_000; old.covenantID = String(repeating: "c", count: 64)
            old.claimTransactionID = String(repeating: "1", count: 64); old.step = .spent
            XCTAssertTrue(store.saveTimeLockedSetupDraft(old))
            let output = WalletUTXO(txID: old.fundingTransactionID!, index: 0, amount: old.amountSompi!,
                scriptPublicKey: [0], blockDAAScore: 1000, covenantID: old.covenantID)
            XCTAssertTrue(try store.applyTimeLockedObservation(snapshot: old, matching: [output], claim: nil, info: info))
            let reopened = try XCTUnwrap(store.timeLockedSetupDraft(id: old.id))
            XCTAssertNil(reopened.claimTransactionID); XCTAssertEqual(reopened.step,.funded)
            XCTAssertNotNil(reopened.spendReceipts?.first?.invalidatedAt)
            let merged = try VaultRecoveryMerge.timeLocked(reopened,old)
            XCTAssertNil(merged.claimTransactionID); XCTAssertEqual(merged.step,.funded)
            let alternative = VerifiedExternalTimeLockedClaim(transactionID: String(repeating: "2", count: 64),sourceOutpoint: output.id)
            XCTAssertTrue(try store.applyTimeLockedObservation(snapshot: reopened,matching: [],claim: alternative,info: info))
            let spent = try XCTUnwrap(store.timeLockedSetupDraft(id: old.id))
            XCTAssertEqual(spent.spendReceipts?.count,2)
            XCTAssertEqual(spent.spendReceipts?.filter { $0.invalidatedAt == nil }.map(\.transactionID),[alternative.transactionID])
            XCTAssertEqual(try VaultRecoveryMerge.timeLocked(spent,old).claimTransactionID,alternative.transactionID)
            XCTAssertThrowsError(try store.applyTimeLockedObservation(snapshot: spent,matching: [],claim: nil,info: info))
            XCTAssertEqual(store.timeLockedSetupDraft(id: old.id),spent)
        }
    }

    func testClosedPendingReopensWithFreshDAAAndOldBackupDoesNotRestoreCompletion() throws {
        for network in KaspaNetwork.allCases {
            let info = ProtectedVaultRefreshInfo(checkedAt: .now, network: network.title, nodeLabel: "Controlled node")
            let (store, cleanup) = try store(); defer { cleanup() }
            let original = vault(network: network), first = candidate(network: network)
            XCTAssertTrue(store.add(original))
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original,roots: [],pendingUTXOs: [],discovered: [],completedLifecycles: [closedLifecycle(first)],info: info))
            let spent = try XCTUnwrap(store.vaults.first), pending = try XCTUnwrap(spent.pendingWithdrawals.first)
            let live = WalletUTXO(txID: first.transactionID,index: 0,amount: first.amount,
                scriptPublicKey: first.scriptPublicKey,blockDAAScore: 4000,covenantID: first.covenantID)
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: spent,roots: [],pendingUTXOs: [live],discovered: [],info: info))
            let reopened = try XCTUnwrap(store.vaults.first), item = try XCTUnwrap(reopened.pendingWithdrawals.first)
            XCTAssertEqual(reopened.status,.pendingWithdrawal); XCTAssertEqual(reopened.lockedSompi,first.amount)
            XCTAssertEqual(item.id,pending.id); XCTAssertTrue(item.isActive)
            XCTAssertNil(item.completionTransactionID); XCTAssertEqual(item.pendingBlockDAAScore,4000)
            XCTAssertNotNil(reopened.spendReceipts?.first { $0.kind == .pendingRecovery }?.invalidatedAt)
            let merged = try VaultRecoveryMerge.protectedVault(reopened,spent)
            XCTAssertTrue(try XCTUnwrap(merged.pendingWithdrawals.first).isActive)
            XCTAssertEqual(merged.status,.pendingWithdrawal)
            let completion = VerifiedExternalPendingCompletion(transactionID: String(repeating: "2",count: 64),sourceOutpoint: first.outpoint,outcome: .delayCompleted)
            XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: reopened,roots: [],pendingUTXOs: [],discovered: [],completions: [completion],info: info))
            let closedAgain = try XCTUnwrap(store.vaults.first)
            XCTAssertEqual(closedAgain.status,.spent)
            XCTAssertEqual(closedAgain.spendReceipts?.filter { $0.sourceOutpoint == first.outpoint }.count,2)
            XCTAssertEqual(closedAgain.spendReceipts?.filter { $0.sourceOutpoint == first.outpoint && $0.invalidatedAt == nil }.first?.transactionID,completion.transactionID)
        }
    }

    func testDelayStartRollbackRestoresRootAndCanBeAcceptedAgain() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), original = vault(fundingOutpoints: [first.sourceOutpoint])
        XCTAssertTrue(store.add(original))
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original,roots: [],pendingUTXOs: [],discovered: [first],info: info))
        let pending = try XCTUnwrap(store.vaults.first)
        let root = WalletUTXO(txID: String(repeating: "f",count: 64),index: 0,amount: 100_000_000,
            scriptPublicKey: first.scriptPublicKey,blockDAAScore: 2000,covenantID: first.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: pending,roots: [root],pendingUTXOs: [],discovered: [],info: info))
        let reopened = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(reopened.status,.active); XCTAssertEqual(reopened.lockedSompi,root.amount)
        XCTAssertFalse(try XCTUnwrap(reopened.pendingWithdrawals.first).isActive)
        XCTAssertNotNil(reopened.pendingWithdrawals.first?.startInvalidatedAt)
        XCTAssertFalse(try XCTUnwrap(VaultRecoveryMerge.protectedVault(reopened,pending).pendingWithdrawals.first).isActive)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: reopened,roots: [],pendingUTXOs: [],discovered: [first],info: info))
        XCTAssertEqual(store.vaults.first?.status,.pendingWithdrawal)
        XCTAssertTrue(try XCTUnwrap(store.vaults.first?.pendingWithdrawals.first).isActive)
    }

    func testRootJournalRetainsPartialSpendsAndImportPreservesRefilledFunds() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), second = candidate("b",sourceIndex: 1)
        let original = vault(fundingOutpoints: [first.sourceOutpoint,second.sourceOutpoint]); XCTAssertTrue(store.add(original))
        let root = WalletUTXO(txID: String(repeating: "f",count: 64),index: 1,amount: 100_000_000,
            scriptPublicKey: second.scriptPublicKey,blockDAAScore: 2000,covenantID: second.covenantID)
        let a = VerifiedExternalRootCompletion(transactionID: String(repeating: "1",count: 64),sourceOutpoint: first.sourceOutpoint,outcome: .approved)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original,roots: [root],pendingUTXOs: [],discovered: [],rootCompletions: [a],info: info))
        let partial = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(partial.status,.active); XCTAssertEqual(partial.spendReceipts?.count,1)
        let b = VerifiedExternalRootCompletion(transactionID: String(repeating: "2",count: 64),sourceOutpoint: second.sourceOutpoint,outcome: .recovery)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: partial,roots: [],pendingUTXOs: [],discovered: [],rootCompletions: [b],info: info))
        let spent = try XCTUnwrap(store.vaults.first); XCTAssertEqual(spent.spendReceipts?.count,2)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: spent,roots: [root],pendingUTXOs: [],discovered: [],info: info))
        let reopened = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(reopened.status,.active)
        XCTAssertEqual(try VaultRecoveryMerge.protectedVault(reopened,spent).status,.active)
        XCTAssertEqual(try JSONDecoder().decode(ProtectedVault.self,from: JSONEncoder().encode(reopened)),reopened)
    }

    func testPositiveEvidenceKeepsUnresolvedSourcesWithoutClaimingSuccessfulRefresh() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let first = candidate(), original = vault(fundingOutpoints: [first.sourceOutpoint])
        XCTAssertTrue(store.add(original))
        let newRoot = WalletUTXO(txID: String(repeating: "e",count: 64),index: 0,amount: 100_000_000,
            scriptPublicKey: first.scriptPublicKey,blockDAAScore: 2000,covenantID: first.covenantID)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: original,roots: [newRoot],pendingUTXOs: [],discovered: [],completeHistory: false,info: info))
        let partial = try XCTUnwrap(store.vaults.first)
        XCTAssertEqual(Set(partial.fundingOutpoints),Set([newRoot.id,first.sourceOutpoint]))
        XCTAssertNil(store.refreshState(for: partial.id).lastSuccessfulInfo)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: partial,roots: [newRoot],pendingUTXOs: [],discovered: [],info: info))
        XCTAssertEqual(store.vaults.first,partial)
    }

    func testTimeLockRefillsHaveSeparateStableIdentitiesAndPreserveSpentHistory() throws {
        let (a, cleanupA) = try store(); defer { cleanupA() }
        let (b, cleanupB) = try store(); defer { cleanupB() }
        var old = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: Date(timeIntervalSince1970: 1000), selectedUTXOIDs: [])
        old.name = "Original lock"; old.vaultAddress = rootAddress; old.redeemScriptHex = "00"
        old.destination = "kaspatest:destination"; old.nonceHex = "0303030303030303"
        old.locktimeDAA = 1000; old.fundingTransactionID = String(repeating: "f", count: 64)
        old.fundingOutputIndex = 0; old.amountSompi = 100_000_000; old.covenantID = String(repeating: "c", count: 64)
        old.claimTransactionID = String(repeating: "1", count: 64); old.step = .spent; old.archivedAt = .now
        XCTAssertTrue(a.saveTimeLockedSetupDraft(old))
        var other = old.reidentified(to: UUID()); other.profileID = UUID()
        XCTAssertTrue(b.saveTimeLockedSetupDraft(other))
        let outputs = [UInt32(0),1].map { index in
            WalletUTXO(txID: String(repeating: "e", count: 64), index: index, amount: 50_000_000 + UInt64(index),
                scriptPublicKey: [0xaa,0x20] + Array(repeating: 7, count: 32) + [0x87],
                blockDAAScore: 2000, covenantID: String(repeating: "d", count: 64))
        }
        XCTAssertEqual(try a.recordDiscoveredTimeLockedDeposits(snapshot: old, outputs: outputs),2)
        XCTAssertEqual(try a.recordDiscoveredTimeLockedDeposits(snapshot: old, outputs: outputs),0)
        XCTAssertEqual(try b.recordDiscoveredTimeLockedDeposits(snapshot: other, outputs: outputs),2)
        let added = a.timeLockedSetupDrafts(for: old.profileID).filter { $0.id != old.id }
        let independent = b.timeLockedSetupDrafts(for: other.profileID).filter { $0.id != other.id }
        XCTAssertEqual(Set(added.map(\.id)),Set(independent.map(\.id)))
        XCTAssertEqual(Set(added.compactMap(\.fundingOutpoint)),Set(outputs.map(\.id)))
        for item in added {
            XCTAssertEqual(item.destination,old.destination); XCTAssertEqual(item.locktimeDAA,old.locktimeDAA)
            XCTAssertEqual(item.redeemScriptHex,old.redeemScriptHex); XCTAssertEqual(item.nonceHex,old.nonceHex)
            XCTAssertNil(item.claimTransactionID); XCTAssertNil(item.archivedAt); XCTAssertEqual(item.step,.funded)
        }
        XCTAssertEqual(a.timeLockedSetupDraft(id: old.id),old)
        let child = try XCTUnwrap(added.first)
        XCTAssertEqual(try a.recordDiscoveredTimeLockedDeposits(snapshot: child, outputs: outputs),0)
        XCTAssertEqual(try JSONDecoder().decode(TimeLockedVaultSetupDraft.self,from: JSONEncoder().encode(child)),child)
    }

    func testTimeLockRefillDiscoveryRejectsDuplicateOrConflictingSourcesAtomically() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        var original = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
        original.vaultAddress = rootAddress; original.redeemScriptHex = "00"
        original.fundingTransactionID = String(repeating: "f", count: 64); original.fundingOutputIndex = 0
        original.amountSompi = 100_000_000; original.covenantID = String(repeating: "c", count: 64)
        XCTAssertTrue(store.saveTimeLockedSetupDraft(original))
        let output = WalletUTXO(txID: original.fundingTransactionID!, index: 0, amount: 100_000_001,
            scriptPublicKey: [0], blockDAAScore: 1, covenantID: original.covenantID)
        XCTAssertThrowsError(try store.recordDiscoveredTimeLockedDeposits(snapshot: original, outputs: [output]))
        XCTAssertThrowsError(try store.recordDiscoveredTimeLockedDeposits(snapshot: original, outputs: [output,output]))
        let malformed = WalletUTXO(txID: String(repeating: "e", count: 64), index: 0, amount: 100,
            scriptPublicKey: [0], blockDAAScore: 1, covenantID: "invalid")
        XCTAssertThrowsError(try store.recordDiscoveredTimeLockedDeposits(snapshot: original, outputs: [malformed]))
        var stale = original; stale.name = "stale"
        XCTAssertThrowsError(try store.recordDiscoveredTimeLockedDeposits(snapshot: stale, outputs: []))
        XCTAssertEqual(store.timeLockedSetupDrafts(for: original.profileID),[original])
    }

    func testTimeLockedClaimDiscoveryRequiresExactNodeVerifiedResult() async throws {
        let funding = String(repeating: "f", count: 64), terminal = String(repeating: "1", count: 64)
        let block = String(repeating: "d", count: 64)
        var draft = TimeLockedVaultSetupDraft(profileID: UUID(), unlockDate: .now, selectedUTXOIDs: [])
        draft.fundingTransactionID = funding; draft.vaultAddress = rootAddress
        draft.amountSompi = 100_000_000; draft.fundingOutputIndex = 0
        let proof = VerifiedExternalTimeLockedClaim(transactionID: terminal, sourceOutpoint: "\(funding):0")
        let client = ExternalVaultDiscoveryClient(fetch: { request in
            if request.url!.path.hasSuffix("full-transactions-page") {
                // There is deliberately no indexer acceptance flag.
                return try self.response(request, json: [["transaction_id": terminal, "block_hash": [block],
                    "inputs": [["previous_outpoint_address": self.rootAddress]]]])
            }
            if request.url!.path == "/transactions/\(funding)" {
                return try self.response(request, json: ["transaction_id": funding, "block_hash": [block]])
            }
            return try self.response(request, json: ["transactions": [
                ["verboseData": ["transactionId": funding]],
                ["verboseData": ["transactionId": terminal], "inputs": [["previousOutpoint": ["transactionId": funding, "index": 0]]]]]])
        })
        for index in [UInt32?.some(0),nil] {
            draft.fundingOutputIndex = index
            let result = try await client.discoverTimeLockedClaim(draft: draft) { parent, spend, id, hash in
                XCTAssertFalse(parent.isEmpty); XCTAssertFalse(spend.isEmpty)
                XCTAssertEqual(id, terminal); XCTAssertEqual(hash, block)
                return proof
            }
            XCTAssertEqual(result, proof)
        }
        let unverified = try await client.discoverTimeLockedClaim(draft: draft) { _,_,_,_ in nil }
        XCTAssertNil(unverified, "Indexer inclusion without configured-node acceptance cannot mark Spent")
        do {
            _ = try await client.discoverTimeLockedClaim(draft: draft) { _,_,_,_ in
                .init(transactionID: terminal, sourceOutpoint: "\(funding):1")
            }
            XCTFail("Wrong accepted source must be rejected")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
        draft.fundingOutputIndex = 1
        let wrongIndex = try await client.discoverTimeLockedClaim(draft: draft) { _,_,_,_ in
            XCTFail("Different funding output cannot be treated as this vault claim"); return proof
        }
        XCTAssertNil(wrongIndex)
    }

    func testStaleAndIncompleteRefreshCannotOverwriteRecords() throws {
        let (store, cleanup) = try store(); defer { cleanup() }
        let vault = vault(); XCTAssertTrue(store.add(vault))
        store.rename(id: vault.id, to: "New local name")
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: vault, roots: [], pendingUTXOs: [],
            discovered: [candidate()], info: info))
        XCTAssertEqual(store.vaults.first?.name, "New local name")
        XCTAssertTrue(store.vaults.first?.pendingWithdrawals.isEmpty == true)
        let snapshot = try XCTUnwrap(store.vaults.first)
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: snapshot, roots: [], pendingUTXOs: [], discovered: [candidate()], info: info))
        let pending = try XCTUnwrap(store.vaults.first)
        XCTAssertThrowsError(try store.applyVerifiedRefresh(snapshot: pending, roots: [], pendingUTXOs: [], discovered: [], info: info))
        XCTAssertEqual(store.vaults.first, pending, "Missing completion proof must not erase pending data")
    }
}

@MainActor
final class TestnetPublicAccountImportTests: XCTestCase {
    private func accountKey(chainByte: String = "01", parentFingerprint: String = "00000000") throws -> String {
        // Public generator point and synthetic chain code; no user account/seed.
        let raw = "038f332e" + "03" + parentFingerprint + "80000000"
            + String(repeating: chainByte, count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        return try KpubQRPayload.canonicalKpub(from: "01" + raw)
    }

    private func imported(_ engine: KasSignerEngine? = nil, chainByte: String = "01") async throws -> WalletImportResult {
        let runtime = engine ?? KasSignerEngine()
        return try await runtime.importKpub(accountKey(chainByte: chainByte), network: .testnet10)
    }

    func testM5PublicAccountImportsToTestnetWithoutChangingDerivedKeys() async throws {
        let engine = KasSignerEngine()
        let kpub = try accountKey()
        let main = try await engine.importKpub(kpub)
        let test = try await engine.importKpub(kpub, network: .testnet10)
        XCTAssertEqual(main.kpub, kpub)
        XCTAssertTrue(test.kpub.hasPrefix("ktub"))
        XCTAssertEqual(try KpubQRPayload.canonicalTestnetKpub(test.kpub), test.kpub)
        let repeated = try await engine.importKpub(test.kpub, network: .testnet10)
        XCTAssertEqual(repeated, test)
        let alternative = try accountKey(parentFingerprint: "01020304")
        XCTAssertTrue(KpubQRPayload.sameTestnetAccount(alternative, test.kpub))
        XCTAssertFalse(KpubQRPayload.sameTestnetAccount(try accountKey(chainByte: "02"), test.kpub))
        XCTAssertTrue(main.receiveAddresses.allSatisfy { $0.hasPrefix("kaspa:") })
        XCTAssertTrue((test.receiveAddresses + test.changeAddresses).allSatisfy { $0.hasPrefix("kaspatest:") })
        let a = try await engine.deriveVaultSigningPublicKey(kpub: main.kpub, chain: 0, index: 0)
        let b = try await engine.deriveVaultSigningPublicKey(kpub: test.kpub, chain: 0, index: 0)
        XCTAssertEqual(a, b, "Network encoding must not change the signing account/path")
    }

    func testPublicKeyNormalizationRejectsCorruptionPrivateAndUnsupportedInputs() throws {
        let key = try accountKey()
        let replacement = key.last == "1" ? "2" : "1"
        XCTAssertThrowsError(try KpubQRPayload.canonicalTestnetKpub(String(key.dropLast()) + replacement))
        for value in ["", "xprv-not-a-public-key", "kprv-private", "kpub" + String(repeating: "1", count: 200), "ktub0OIl"] {
            XCTAssertThrowsError(try KpubQRPayload.canonicalTestnetKpub(value))
        }
        var raw = [UInt8](repeating: 1, count: 78)
        raw.replaceSubrange(0..<4, with: [0x03, 0x8f, 0x33, 0x2e])
        raw[4] = 3; raw.replaceSubrange(9..<13, with: [0x80,0,0,1]); raw[45] = 2
        XCTAssertThrowsError(try KpubQRPayload.canonicalKpub(from: "01" + raw.map { String(format: "%02x", $0) }.joined()))
    }

    func testPersistedClassificationPreservesLegacyBehaviorAndFingerprints() async throws {
        let result = try await imported()
        let publicProfile = try result.publicProfile(name: " M5 ", network: .testnet10)
        XCTAssertEqual(publicProfile.name, "M5")
        XCTAssertEqual(publicProfile.signingMode, .external)
        XCTAssertFalse(publicProfile.isLocalTestnetWallet)
        let local = WalletProfile(name: "Local", kpub: result.kpub, network: KaspaNetwork.testnet10.rawValue)
        XCTAssertTrue(local.isLocalTestnetWallet)
        XCTAssertEqual(publicProfile.stableIdentity, local.stableIdentity)
        let data = try JSONEncoder().encode(publicProfile)
        XCTAssertEqual(try JSONDecoder().decode(WalletProfile.self, from: data), publicProfile)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "signingMode")
        let oldTestnet = try JSONDecoder().decode(WalletProfile.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(oldTestnet.isLocalTestnetWallet)
        XCTAssertEqual(oldTestnet.stableIdentity, publicProfile.stableIdentity)
        legacy["network"] = "mainnet"
        XCTAssertEqual(try JSONDecoder().decode(WalletProfile.self, from: JSONSerialization.data(withJSONObject: legacy)).signingMode, .external)
        legacy["signingMode"] = "unsupported"
        XCTAssertThrowsError(try JSONDecoder().decode(WalletProfile.self, from: JSONSerialization.data(withJSONObject: legacy)))
    }

    func testPublicImportPersistsAndCompletesRecoveryWithoutSeedOperations() async throws {
        let fixture = try IsolatedWalletStoreFixture(); defer { fixture.cleanUp() }
        fixture.store.activateNetwork(.testnet10)
        let result = try await imported()
        let coordinator = TestnetAccountImportCoordinator()
        var restored = 0, legacyChecked = 0
        let complete = await coordinator.finishPublic(result: result, name: "M5", walletStore: fixture.store,
            reassociateVaults: { profile in
                restored += 1; XCTAssertEqual(profile.signingMode, .external); return true
            }, recoverLegacyVaults: { profile in
                legacyChecked += 1; XCTAssertEqual(profile.network, "testnet-10")
            })
        XCTAssertTrue(complete)
        XCTAssertEqual(restored, 1); XCTAssertEqual(legacyChecked, 1)
        XCTAssertFalse(coordinator.needsSeedCleanup)
        let profile = try XCTUnwrap(fixture.store.selectedProfile)
        XCTAssertEqual(profile.signingMode, .external)
        XCTAssertTrue(profile.requiresInitialDiscovery)
        XCTAssertTrue(profile.requiresInitialHistorySync)
        XCTAssertFalse(profile.requiresTestnetVaultRecovery)
        let reloaded = WalletStore(protectedStorage: fixture.storage, defaults: fixture.defaults,
            transactionCacheDirectoryURL: fixture.rootURL.appending(path: "history"), removeTestnetSeed: { _ in XCTFail("No seed removal expected") })
        XCTAssertEqual(reloaded.profiles.first?.signingMode, .external)
        XCTAssertEqual(reloaded.profiles.first?.id, profile.id)
    }

    func testInterruptedPublicRecoveryRetriesSavedAccountWithoutDuplicates() async throws {
        let fixture = try IsolatedWalletStoreFixture(); defer { fixture.cleanUp() }
        fixture.store.activateNetwork(.testnet10)
        let result = try await imported()
        let coordinator = TestnetAccountImportCoordinator()
        let failed = await coordinator.finishPublic(result: result, name: "M5", walletStore: fixture.store,
            reassociateVaults: { _ in false }, recoverLegacyVaults: { _ in XCTFail("Must stop at failed restoration") })
        XCTAssertFalse(failed)
        let saved = try XCTUnwrap(fixture.store.profiles.first)
        XCTAssertTrue(saved.requiresTestnetVaultRecovery)
        XCTAssertEqual(saved.signingMode, .external)
        var seedCleanupCalls = 0
        XCTAssertTrue(coordinator.close(removeSeed: { _ in seedCleanupCalls += 1 }))
        XCTAssertEqual(seedCleanupCalls, 0)
        coordinator.reset()
        let retried = await coordinator.finishPublic(result: result, name: "Different name", walletStore: fixture.store,
            reassociateVaults: { _ in true }, recoverLegacyVaults: { _ in })
        XCTAssertTrue(retried)
        XCTAssertEqual(fixture.store.profiles.count, 1)
        XCTAssertEqual(fixture.store.profiles.first?.id, saved.id)
        XCTAssertEqual(fixture.store.profiles.first?.name, "M5")
        XCTAssertFalse(try XCTUnwrap(fixture.store.profiles.first).requiresTestnetVaultRecovery)
    }

    func testPublicImportPreservesExistingLocalAccountAndMainnetSeparation() async throws {
        let fixture = try IsolatedWalletStoreFixture(); defer { fixture.cleanUp() }
        fixture.store.activateNetwork(.testnet10)
        let result = try await imported()
        let local = WalletProfile(name: "Existing phone wallet", kpub: result.kpub, network: "testnet-10")
        XCTAssertTrue(fixture.store.add(local))
        let main = WalletProfile(name: "Mainnet", kpub: try accountKey())
        XCTAssertTrue(fixture.store.add(main))
        let complete = await TestnetAccountImportCoordinator().finishPublic(result: result, name: "M5",
            walletStore: fixture.store, reassociateVaults: { _ in XCTFail("Completed account must not be rewritten"); return false },
            recoverLegacyVaults: { _ in XCTFail("Completed account must not be reimported") })
        XCTAssertTrue(complete)
        XCTAssertEqual(fixture.store.profiles.count, 2)
        XCTAssertEqual(fixture.store.profiles.first, local)
        XCTAssertEqual(fixture.store.selectedProfileID, local.id)
        XCTAssertTrue(try XCTUnwrap(fixture.store.profiles.first).isLocalTestnetWallet)
    }

    func testPublicImportMatchesEquivalentExistingKpubWithoutChangingBackupIdentity() async throws {
        let fixture = try IsolatedWalletStoreFixture(); defer { fixture.cleanUp() }
        fixture.store.activateNetwork(.testnet10)
        let result = try await imported()
        let original = WalletProfile(name: "Existing public account", kpub: try accountKey(parentFingerprint: "01020304"), network: "testnet-10", signingMode: .external)
        XCTAssertTrue(fixture.store.add(original))
        let complete = await TestnetAccountImportCoordinator().finishPublic(result: result, name: "M5", walletStore: fixture.store,
            reassociateVaults: { _ in true }, recoverLegacyVaults: { _ in })
        XCTAssertTrue(complete)
        XCTAssertEqual(fixture.store.profiles.count, 1)
        XCTAssertEqual(fixture.store.profiles.first, original)
        XCTAssertEqual(fixture.store.selectedProfile?.stableIdentity, original.stableIdentity)
    }

    func testPublicProfileRejectsCrossNetworkAddressesAndEmptyNames() async throws {
        let result = try await imported()
        XCTAssertThrowsError(try result.publicProfile(name: " ", network: .testnet10))
        XCTAssertThrowsError(try result.publicProfile(name: "Wrong network", network: .mainnet))
        let mixed = WalletImportResult(kpub: result.kpub, receiveAddresses: result.receiveAddresses,
            changeAddresses: ["kaspa:wrong-network"])
        XCTAssertThrowsError(try mixed.publicProfile(name: "Mixed", network: .testnet10))
        let fixture = try IsolatedWalletStoreFixture(); defer { fixture.cleanUp() }
        fixture.store.activateNetwork(.testnet10)
        let failed = await TestnetAccountImportCoordinator().finishPublic(result: mixed, name: "M5", walletStore: fixture.store,
            reassociateVaults: { _ in XCTFail("Invalid account must not restore vaults"); return true }, recoverLegacyVaults: { _ in })
        XCTAssertFalse(failed)
        XCTAssertTrue(fixture.store.profiles.isEmpty)
    }
    func testCompactM5FramesImportIntoTestnetAfterOutOfOrderReassembly() async throws {
        let engine = KasSignerEngine()
        let rawHex = "01" + "038f332e" + "03" + "00000000" + "80000000"
            + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let payload = stride(from: 0, to: rawHex.count, by: 2).map {
            UInt8(rawHex.dropFirst($0).prefix(2), radix: 16)!
        }
        let digest = Array(SHA256.hash(data: Data(payload)))
        func frame(_ index: UInt8, _ fragment: ArraySlice<UInt8>) -> String {
            var bytes: [UInt8] = [0x4b, 0x51, 0x02, 0x02]
            bytes += digest[16..<24]
            bytes += [UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
            bytes += digest[0..<16]
            bytes += [index, 0x02, UInt8(fragment.count)]
            bytes += fragment
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        try await engine.resetQRDecoder()
        let second = frame(1, payload[40..<79])
        let incomplete = try await engine.decodeQRFrame(second)
        XCTAssertNil(incomplete)
        let repeated = try await engine.decodeQRFrame(second)
        XCTAssertNil(repeated)
        let completed = try await engine.decodeQRFrame(frame(0, payload[0..<40]))
        let key = try KpubQRPayload.canonicalKpub(from: XCTUnwrap(completed))
        let result = try await engine.importKpub(key, network: .testnet10)
        XCTAssertTrue(result.kpub.hasPrefix("ktub"))
        XCTAssertTrue(result.receiveAddresses.allSatisfy { $0.hasPrefix("kaspatest:") })
    }

    func testLegacyRecoveryFailureRetainsPublicCheckpointAndCanResume() async throws {
        let fixture = try IsolatedWalletStoreFixture(); defer { fixture.cleanUp() }
        fixture.store.activateNetwork(.testnet10)
        let result = try await imported()
        let coordinator = TestnetAccountImportCoordinator()
        let failed = await coordinator.finishPublic(result: result, name: "M5", walletStore: fixture.store,
            reassociateVaults: { _ in true }, recoverLegacyVaults: { _ in throw CocoaError(.fileReadUnknown) })
        XCTAssertFalse(failed)
        let id = try XCTUnwrap(coordinator.savedProfileID)
        XCTAssertTrue(try XCTUnwrap(fixture.store.profiles.first).requiresTestnetVaultRecovery)
        XCTAssertFalse(coordinator.needsSeedCleanup)
        let resumed = await coordinator.finishPublic(result: result, name: "M5", walletStore: fixture.store,
            reassociateVaults: { _ in true }, recoverLegacyVaults: { _ in })
        XCTAssertTrue(resumed)
        XCTAssertEqual(fixture.store.profiles.count, 1)
        XCTAssertEqual(fixture.store.profiles.first?.id, id)
        XCTAssertFalse(try XCTUnwrap(fixture.store.profiles.first).requiresTestnetVaultRecovery)
    }

    func testRuntimeRejectsInvalidPublicPointAndRetainsMainnetWhitespaceCompatibility() async throws {
        let engine = KasSignerEngine()
        let raw = "038f332e" + "03" + "00000000" + "80000000"
            + String(repeating: "01", count: 32) + "02" + String(repeating: "ff", count: 32)
        let invalid = try KpubQRPayload.canonicalKpub(from: "01" + raw)
        do {
            _ = try await engine.importKpub(invalid, network: .testnet10)
            XCTFail("A checksum-valid but invalid curve point must not become an account")
        } catch let error as KasSignerEngine.EngineError {
            if case .notReady = error { XCTFail("Invalid public input must not disable the runtime") }
        }
        XCTAssertTrue(engine.isReady)
        let key = try accountKey()
        let main = try await engine.importKpub(" \n" + key + " \n")
        XCTAssertEqual(main.kpub, key)
        XCTAssertTrue(main.receiveAddresses.allSatisfy { $0.hasPrefix("kaspa:") })
    }

}


final class KasAmountFormattingTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private let german = Locale(identifier: "de_DE")

    func testExactTransactionDisplayAndGrouping() {
        XCTAssertEqual(KasAmountFormat.transaction(100_000_000_000, locale: us), "1,000.00")
        XCTAssertEqual(KasAmountFormat.transaction(1, locale: us), "0.00000001")
        XCTAssertEqual(KasAmountFormat.transaction(17_490, locale: us), "0.0001749")
        XCTAssertEqual(KasAmountFormat.transaction(230_000, locale: us), "0.0023")
        XCTAssertEqual(KasAmountFormat.transaction(150_000_000, locale: us), "1.50")
    }

    func testStrictGroupedInputAndOverflow() {
        XCTAssertEqual(KasAmountFormat.parse("1,000.00", locale: us), 100_000_000_000)
        XCTAssertEqual(KasAmountFormat.parse("1,000", locale: us), 100_000_000_000)
        XCTAssertNil(KasAmountFormat.parse("1,00", locale: us))
        XCTAssertNil(KasAmountFormat.parse("1,000,00", locale: us))
        XCTAssertNil(KasAmountFormat.parse("-1", locale: us))
        XCTAssertNil(KasAmountFormat.parse("1e3", locale: us))
        XCTAssertNil(KasAmountFormat.parse("0.000000001", locale: us))
        XCTAssertNil(KasAmountFormat.parse("184467440738", locale: us))
    }

    func testLocaleAndMaximumValueRoundTrips() {
        for locale in [us, german, Locale(identifier: "fr_FR")] {
            for amount: UInt64 in [0, 1, 17_490, 150_000_000, 100_000_000_000, UInt64.max] {
                XCTAssertEqual(KasAmountFormat.parse(KasAmountFormat.transaction(amount, locale: locale), locale: locale), amount)
                XCTAssertEqual(KasAmountFormat.parse(KasAmountFormat.input(amount, locale: locale), locale: locale), amount)
            }
        }
        XCTAssertEqual(KasAmountFormat.parse("1,5", locale: german), 150_000_000)
        XCTAssertEqual(KasAmountFormat.parse("1.000,50", locale: german), 100_050_000_000)
    }
}


@MainActor
final class WalletStateReadSafetyTests: XCTestCase {
    func testCorruptWalletStatePreservesFileLegacyDataAndPendingDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wallet-read-safety-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = Data("{broken wallet state".utf8)
        let file = root.appendingPathComponent("wallet-state.json")
        try original.write(to: file)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "wallet-read-safety-\(UUID())"))
        let profile = WalletProfile(name: "Legacy", kpub: "synthetic", network: "testnet-10")
        let legacy = try JSONEncoder().encode([profile])
        defaults.set(legacy, forKey: "kassigner.walletProfiles.v1")
        let journal = try JSONSerialization.data(withJSONObject: [["profileID": profile.id.uuidString, "network": "testnet-10"]])
        try journal.write(to: root.appendingPathComponent("wallet-deletion-intents.json"))
        var removedSeed = false
        let store = WalletStore(protectedStorage: ProtectedWalletStorage(directoryURL: root), defaults: defaults,
            transactionCacheDirectoryURL: root.appendingPathComponent("history"), removeTestnetSeed: { _ in removedSeed = true })
        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertNotNil(store.walletStorageAlert)
        // Dismissing the alert must not re-enable writes or destructive cleanup.
        store.walletStorageAlert = nil
        XCTAssertFalse(store.add(profile))
        store.beginPendingImport(profile)
        XCTAssertNil(store.pendingImportedProfile)
        XCTAssertFalse(store.prepareTestnetHistoryUpgrade())
        XCTAssertFalse(store.resumePendingAccountDeletions())
        XCTAssertFalse(removedSeed)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(defaults.data(forKey: "kassigner.walletProfiles.v1"), legacy)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("wallet-deletion-intents.json")), journal)
    }

    func testUnreadableStatePathIsNotTreatedAsMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wallet-unreadable-\(UUID())")
        let file = root.appendingPathComponent("wallet-state.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let storage = ProtectedWalletStorage(directoryURL: root)
        XCTAssertThrowsError(try storage.loadIfPresent([String].self, fileName: "wallet-state.json"))
        let store = WalletStore(protectedStorage: storage,
            defaults: try XCTUnwrap(UserDefaults(suiteName: "wallet-unreadable-\(UUID())")),
            transactionCacheDirectoryURL: root.appendingPathComponent("history"))
        XCTAssertNotNil(store.walletStorageAlert)
        XCTAssertFalse(store.add(WalletProfile(name: "Blocked", kpub: "synthetic")))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testValidWalletStateStillLoadsAfterRelaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wallet-valid-\(UUID())")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "wallet-valid-\(UUID())"))
        let storage = ProtectedWalletStorage(directoryURL: root)
        let first = WalletStore(protectedStorage: storage, defaults: defaults,
            transactionCacheDirectoryURL: root.appendingPathComponent("history"))
        let profile = WalletProfile(name: "Valid", kpub: "synthetic")
        XCTAssertTrue(first.add(profile))
        let second = WalletStore(protectedStorage: storage, defaults: defaults,
            transactionCacheDirectoryURL: root.appendingPathComponent("history"))
        XCTAssertEqual(second.profiles, [profile])
        XCTAssertNil(second.walletStorageAlert)
    }
}

final class SetupDraftAddressRevalidationTests: XCTestCase {
    func testCanceledValidationCanRestartWithSameRestoredAddress() {
        var state = SetupDraftAddressValidationState()
        let abandoned = state.begin()
        state.cancel(token: abandoned)
        XCTAssertFalse(state.isValidating)
        XCTAssertNil(state.result)
        let resumed = state.begin()
        let result = AddressValidationResult(valid: true, network: "mainnet", normalized: "kaspa:destination", reason: nil)
        XCTAssertTrue(state.complete(result, token: resumed))
        XCTAssertFalse(state.isValidating)
        XCTAssertEqual(state.result?.valid, true)
    }

    func testOldValidationAndCancellationCannotOverwriteReplacement() {
        var state = SetupDraftAddressValidationState()
        let old = state.begin()
        let current = state.begin()
        state.cancel(token: old)
        XCTAssertTrue(state.isValidating)
        XCTAssertFalse(state.complete(AddressValidationResult(valid: false, network: nil, normalized: nil, reason: "Old address"), token: old))
        XCTAssertTrue(state.complete(AddressValidationResult(valid: true, network: "testnet-10", normalized: "kaspatest:destination", reason: nil), token: current))
        state.cancel(token: old)
        XCTAssertEqual(state.result?.network, "testnet-10")
        XCTAssertEqual(state.result?.valid, true)
        XCTAssertFalse(state.isValidating)
    }

    func testReopeningClearsPreviousResultUntilRevalidated() {
        var state = SetupDraftAddressValidationState()
        let first = state.begin()
        XCTAssertTrue(state.complete(AddressValidationResult(valid: true, network: "mainnet", normalized: nil, reason: nil), token: first))
        _ = state.begin()
        XCTAssertNil(state.result)
        XCTAssertTrue(state.isValidating)
    }

    func testValidationRequestNormalizesSavedTextAndDistinguishesNetworks() {
        let restored = SetupDraftAddressValidationRequest(address: "  KASPA://destination\n", network: "mainnet")
        XCTAssertEqual(restored, SetupDraftAddressValidationRequest(address: "kaspa:destination", network: "mainnet"))
        XCTAssertNotEqual(restored, SetupDraftAddressValidationRequest(address: "kaspa:destination", network: "testnet-10"))
        XCTAssertEqual(SetupDraftAddressValidationRequest(address: " \n ", network: "mainnet").address, "")
    }
}

@MainActor
final class ProtectedVaultAmountFundingTests: XCTestCase {
    func testChosenDepositAndChangeSurviveActualFundingAndHardwarePreparationOnBothNetworks() async throws {
        let engine = KasSignerEngine()
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let kpub = try KpubQRPayload.canonicalKpub(from: "01" + raw)
        for network in KaspaNetwork.allCases {
            let imported = try await engine.importKpub(kpub, network: network)
            let profile = WalletProfile(name: "Amount funding", kpub: imported.kpub, network: network.rawValue,
                receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
            let descriptor = try await engine.deriveProtectedVault(profile: profile, receiveIndex: 0,
                approvedAddresses: [profile.receiveAddresses[1]], recoveryAddress: profile.receiveAddresses[2],
                emergencyAnytime: true, delayDAA: 600, scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
            let key = descriptor.ownerPublicKey
            let bytes = stride(from: 0, to: key.count, by: 2).map { UInt8(key.dropFirst($0).prefix(2), radix: 16)! }
            let inputs = [500_000_000, 250_000_000].enumerated().map { index, amount in
                WalletUTXO(txID: String(repeating: index == 0 ? "3" : "4", count: 64), index: 0,
                    amount: UInt64(amount), scriptPublicKey: [0x20] + bytes + [0xac], blockDAAScore: 1,
                    covenantID: nil, derivationChain: "receive", derivationIndex: 0)
            }
            for sendMax in [false, true] {
                let vault = ProtectedVault(profileID: profile.id, amount: 1, usesSendMaxFunding: sendMax,
                    approvedAddresses: [profile.receiveAddresses[1]], recoveryAddress: profile.receiveAddresses[2],
                    recoveryPath: .emergencyAnytime, delayDays: 0, delayHours: 0, delayMinutes: 1,
                    ownerDerivationIndex: 0, ownerPublicKey: descriptor.ownerPublicKey,
                    redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress,
                    scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
                for exact in [false, true] {
                    let prepared = try await engine.prepareVaultFundingTransaction(
                        initialFee: exact ? 500_000 : 1, rate: exact ? nil : 150.123
                    ) { fee in
                        let plan = try ProtectedVaultFundingPlan(vault: vault, inputs: inputs, feeSompi: fee)
                        return try await engine.buildProtectedVaultFundingPSKB(profile: profile, selectedInputs: inputs,
                            vault: vault, amountSompi: plan.depositSompi, feeSompi: fee,
                            changeIndex: 3, requireRelayFee: false)
                    }
                    let summary = try await engine.summarizePSKB(prepared.pskb, network: network)
                    let plan = try ProtectedVaultFundingPlan(vault: vault, inputs: inputs, feeSompi: prepared.feeSompi)
                    let verified = try ProtectedVaultFundingVerifier.verify(summary: summary, plan: plan,
                        vaultAddress: descriptor.vaultAddress,
                        expectedChangeAddress: sendMax ? nil : profile.changeAddresses[3], requiresExactFee: true)
                    XCTAssertEqual(verified.depositSompi, sendMax ? 750_000_000 - prepared.feeSompi : 100_000_000)
                    XCTAssertEqual(verified.changeSompi, sendMax ? 0 : 650_000_000 - prepared.feeSompi)
                    XCTAssertEqual(summary.outputCount, sendMax ? 1 : 2)
                    if exact { XCTAssertEqual(prepared.feeSompi, 500_000) }
                    if !sendMax {
                        XCTAssertThrowsError(try ProtectedVaultFundingVerifier.verify(summary: summary, plan: plan,
                            vaultAddress: descriptor.vaultAddress, expectedChangeAddress: profile.changeAddresses[4], requiresExactFee: true))
                    }
                    let hardware = try await engine.prepareNetworkSigningPSKB(prepared.pskb, profile: profile, network: network)
                    let hardwareSummary = try await engine.summarizePSKB(hardware, network: network)
                    try SignedProtectedVaultFundingVerifier.verifyTransactionContents(unsigned: summary, signed: hardwareSummary)
                    let relay = try await engine.relayPSKBToKSPT(hardware)
                    XCTAssertEqual(String(relay.dropFirst(8).prefix(6)), network == .mainnet ? "070000" : "070001")
                }
            }
        }
    }

    func testAmountPreferencesPersistAndFundedVaultsCannotBeEditedAsDrafts() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ProtectedAmount-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storage = ProtectedWalletStorage(directoryURL: root)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ProtectedAmount.\(UUID().uuidString)"))
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let profileID = UUID()
        let preferences = ProtectedVaultFundingPreferences(amountText: "2.50", sendMax: false,
            changeAddressIndex: 3, feeChoiceRawValue: "custom", customFeeText: "0.005")
        var draft = ProtectedVault(profileID: profileID, amount: 1, approvedAddresses: ["kaspa:approved"],
            recoveryAddress: "kaspa:recovery", recoveryPath: .emergencyAnytime,
            delayDays: 1, delayHours: 0, delayMinutes: 0, ownerDerivationIndex: 0,
            ownerPublicKey: "owner", redeemScriptHex: "script", vaultAddress: "vault")
        XCTAssertTrue(store.add(draft))
        draft.amount = Decimal(string: "2.50")!
        draft.usesSendMaxFunding = false
        draft.fundingPreferences = preferences
        XCTAssertTrue(store.updateLocalFundingDraft(draft))
        let restored = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertEqual(restored.vaults.first?.amount, Decimal(string: "2.50"))
        XCTAssertEqual(restored.vaults.first?.fundingPreferences, preferences)
        XCTAssertEqual(draft.reassociated(to: UUID()).fundingPreferences, preferences)
        let changedRules = ProtectedVault(id: draft.id, profileID: profileID, amount: 2,
            approvedAddresses: ["kaspa:changed"], recoveryAddress: "kaspa:recovery",
            recoveryPath: .emergencyAnytime, delayDays: 1, delayHours: 0, delayMinutes: 0,
            ownerDerivationIndex: 0, ownerPublicKey: "owner", redeemScriptHex: "script", vaultAddress: "vault")
        XCTAssertFalse(store.updateLocalFundingDraft(changedRules))
        XCTAssertTrue(store.recordFundingBroadcast(id: draft.id, transactionID: String(repeating: "a", count: 64)))
        draft.amount = 9
        XCTAssertFalse(store.updateLocalFundingDraft(draft))
        XCTAssertEqual(store.vaults.first?.amount, Decimal(string: "2.50"))
    }

    func testSetupDraftPreferencesRoundTripAndLegacyDraftsRemainReadable() throws {
        let preferences = ProtectedVaultFundingPreferences(amountText: "12.50", sendMax: true,
            changeAddressIndex: 4, feeChoiceRawValue: "normal", customFeeText: "")
        let draft = ProtectedVaultSetupDraft(profileID: UUID(), approvedAddressCount: 1,
            approvedAddresses: ["kaspa:approved"], recoveryAddress: "kaspa:recovery", recoveryPath: .emergencyAnytime,
            delayDays: 1, delayHours: 0, delayMinutes: 0, selectedUTXOIDs: ["source:0"],
            step: .reviewDetails, fundingPreferences: preferences)
        let data = try JSONEncoder().encode(draft)
        XCTAssertEqual(try JSONDecoder().decode(ProtectedVaultSetupDraft.self, from: data).fundingPreferences, preferences)
        XCTAssertEqual(draft.reassociated(to: UUID()).fundingPreferences, preferences)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "fundingPreferences")
        XCTAssertNil(try JSONDecoder().decode(ProtectedVaultSetupDraft.self,
            from: JSONSerialization.data(withJSONObject: legacy)).fundingPreferences)
    }
}

private final class VaultRecoveryFileManager: FileManager, @unchecked Sendable {
    var failDirectory = false
    var failRegistryProtection = false
    override func createDirectory(at url: URL, withIntermediateDirectories createIntermediates: Bool,
                                  attributes: [FileAttributeKey: Any]? = nil) throws {
        if failDirectory { throw CocoaError(.fileWriteNoPermission) }
        try super.createDirectory(at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }
    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if failRegistryProtection && path.hasSuffix("protected-vault-state.json") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}

@MainActor
final class VaultRegistryRecoveryTests: XCTestCase {
    private func fixture() -> (URL, UserDefaults, VaultRecoveryFileManager, ProtectedWalletStorage, ProtectedVaultStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VaultRecovery-" + UUID().uuidString)
        let defaults = UserDefaults(suiteName: "VaultRecovery." + UUID().uuidString)!
        let manager = VaultRecoveryFileManager()
        let storage = ProtectedWalletStorage(fileManager: manager, directoryURL: root)
        return (root, defaults, manager, storage, ProtectedVaultStore(defaults: defaults, protectedStorage: storage))
    }
    private func draft(network: KaspaNetwork) -> ProtectedVault {
        ProtectedVault(profileID: UUID(), amount: 1, approvedAddresses: [network.addressPrefix + "approved"],
            recoveryAddress: network.addressPrefix + "recovery", recoveryPath: .emergencyAnytime,
            delayDays: 1, delayHours: 0, delayMinutes: 0, vaultAddress: network.addressPrefix + "vault")
    }
    private func setup(_ vault: ProtectedVault) -> ProtectedVaultSetupDraft {
        ProtectedVaultSetupDraft(id: vault.id, profileID: vault.profileID, approvedAddressCount: 1,
            approvedAddresses: vault.approvedAddresses, recoveryAddress: vault.recoveryAddress!,
            recoveryPath: .emergencyAnytime, delayDays: 1, delayHours: 0, delayMinutes: 0,
            selectedUTXOIDs: [], step: .reviewDetails)
    }

    func testFailedWriteCanRecoverAndCancelBothDraftRecordsOnBothNetworks() throws {
        for network in KaspaNetwork.allCases {
            let (root, defaults, manager, storage, store) = fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let vault = draft(network: network)
            XCTAssertTrue(store.add(vault))
            XCTAssertTrue(store.saveSetupDraft(setup(vault)))
            manager.failDirectory = true
            XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
            XCTAssertNotNil(store.setupDraft(id: vault.id))
            XCTAssertEqual(store.vaults.count, 1)
            XCTAssertTrue(store.storageError?.contains("preparing the protected directory") == true)
            XCTAssertTrue(store.canRetryStorage)
            XCTAssertFalse(store.retryStorage())
            manager.failDirectory = false
            XCTAssertTrue(store.retryStorage())
            XCTAssertNil(store.storageError)
            XCTAssertTrue(store.cancelProtectedDraft(id: vault.id))
            let reloaded = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
            XCTAssertTrue(reloaded.vaults.isEmpty)
            XCTAssertTrue(reloaded.setupDrafts.isEmpty)
        }
    }

    func testFailureAfterAtomicWriteReloadsCandidateBeforeFurtherEdits() throws {
        let (root, defaults, manager, storage, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var vault = draft(network: .mainnet)
        XCTAssertTrue(store.add(vault))
        manager.failRegistryProtection = true
        vault.amount = 2
        XCTAssertFalse(store.updateLocalFundingDraft(vault))
        XCTAssertEqual(store.vaults.first?.amount, 1)
        XCTAssertTrue(store.storageError?.contains("file protection and backup settings") == true)
        manager.failRegistryProtection = false
        XCTAssertTrue(store.retryStorage())
        XCTAssertEqual(store.vaults.first?.amount, 2, "The successful atomic write must not be discarded")
        XCTAssertEqual(ProtectedVaultStore(defaults: defaults, protectedStorage: storage).vaults.first?.amount, 2)
    }

    func testUnknownOrCorruptRegistryIsNeverOverwrittenByRecovery() throws {
        let (root, _, manager, _, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = draft(network: .mainnet)
        XCTAssertTrue(store.add(vault))
        manager.failDirectory = true
        XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
        manager.failDirectory = false
        let url = root.appendingPathComponent("protected-vault-state.json")
        let corrupted = Data("not a registry".utf8)
        try corrupted.write(to: url)
        XCTAssertFalse(store.retryStorage())
        XCTAssertEqual(try Data(contentsOf: url), corrupted)
        XCTAssertEqual(store.vaults.count, 1)
    }

    func testSetupCleanupAfterBuildKeepsVaultButCancelRemovesIt() throws {
        let (root, _, _, _, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = draft(network: .mainnet)
        XCTAssertTrue(store.saveSetupDraft(setup(vault)))
        XCTAssertTrue(store.add(vault))
        XCTAssertTrue(store.removeSetupDraft(id: vault.id))
        XCTAssertEqual(store.vaults.count, 1)
        XCTAssertTrue(store.cancelProtectedDraft(id: vault.id))
        XCTAssertTrue(store.vaults.isEmpty)
    }

    func testCancellationCannotDeleteFundedRecords() throws {
        for network in KaspaNetwork.allCases {
            let (root, _, _, _, store) = fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let vault = draft(network: network)
            XCTAssertTrue(store.add(vault))
            XCTAssertTrue(store.saveSetupDraft(setup(vault)))
            XCTAssertTrue(store.recordFundingBroadcast(id: vault.id, transactionID: String(repeating: "a", count: 64)))
            XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
            XCTAssertFalse(store.remove(id: vault.id))
            XCTAssertNotNil(store.setupDraft(id: vault.id))
            XCTAssertEqual(store.vaults.count, 1)
        }
    }

    func testPostWriteDeletionRecoveryDoesNotResurrectDraft() throws {
        let (root, defaults, manager, storage, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = draft(network: .mainnet)
        XCTAssertTrue(store.add(vault))
        XCTAssertTrue(store.saveSetupDraft(setup(vault)))
        manager.failRegistryProtection = true
        XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
        XCTAssertEqual(store.vaults.count, 1)
        manager.failRegistryProtection = false
        XCTAssertTrue(store.retryStorage())
        XCTAssertTrue(store.vaults.isEmpty)
        XCTAssertTrue(store.setupDrafts.isEmpty)
        XCTAssertTrue(ProtectedVaultStore(defaults: defaults, protectedStorage: storage).vaults.isEmpty)
    }

    func testRecoveryBeforeCancelPreservesFundingRecordedOnDisk() throws {
        let (root, _, manager, _, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = draft(network: .testnet10)
        XCTAssertTrue(store.add(vault))
        manager.failRegistryProtection = true
        XCTAssertFalse(store.recordFundingBroadcast(id: vault.id, transactionID: String(repeating: "a", count: 64)))
        XCTAssertEqual(store.vaults.first?.status, .localDraft)
        manager.failRegistryProtection = false
        XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
        XCTAssertEqual(store.vaults.first?.status, .fundingBroadcast)
        XCTAssertEqual(store.vaults.count, 1)
    }

    func testRecoveryRejectsUnknownValidRegistryWithoutOverwritingIt() throws {
        let (root, defaults, manager, storage, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = draft(network: .mainnet)
        XCTAssertTrue(store.add(vault))
        manager.failDirectory = true
        XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
        manager.failDirectory = false
        let other = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        XCTAssertTrue(other.add(draft(network: .mainnet)))
        let url = root.appendingPathComponent("protected-vault-state.json")
        let changed = try Data(contentsOf: url)
        XCTAssertFalse(store.retryStorage())
        XCTAssertFalse(store.canRetryStorage)
        XCTAssertEqual(try Data(contentsOf: url), changed)
    }

    func testOnChainDraftRefreshKeepsFundingPreferences() throws {
        let (root, _, _, _, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var vault = draft(network: .mainnet)
        let choices = ProtectedVaultFundingPreferences(amountText: "1.25", sendMax: false,
            changeAddressIndex: 3, feeChoiceRawValue: "custom", customFeeText: "0.005")
        vault.fundingPreferences = choices
        XCTAssertTrue(store.add(vault))
        XCTAssertTrue(try store.applyVerifiedRefresh(snapshot: vault, roots: [], pendingUTXOs: [], discovered: [],
            completeHistory: true, info: .init(checkedAt: .now, network: "mainnet", nodeLabel: "Node")))
        XCTAssertEqual(store.vaults.first?.fundingPreferences, choices)
    }

    func testRecoveryDoesNotRecreateAnUnexpectedlyMissingRegistry() throws {
        let (root, _, manager, _, store) = fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = draft(network: .mainnet)
        XCTAssertTrue(store.add(vault))
        manager.failDirectory = true
        XCTAssertFalse(store.cancelProtectedDraft(id: vault.id))
        manager.failDirectory = false
        let url = root.appendingPathComponent("protected-vault-state.json")
        try FileManager.default.removeItem(at: url)
        XCTAssertFalse(store.retryStorage())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(store.vaults.count, 1)
    }

    func testRefreshMessagesDistinguishFailuresWithoutExposingNodeURLs() {
        let unsafe = KasSignerEngine.EngineError.javascript("https://private-token@example.invalid")
        XCTAssertTrue(VaultRefreshFailure.message(unsafe, phase: .fee).contains("safe claim fee"))
        XCTAssertTrue(VaultRefreshFailure.message(unsafe, phase: .output).contains("vault output"))
        XCTAssertFalse(VaultRefreshFailure.message(unsafe).contains("private-token"))
        XCTAssertEqual(VaultRefreshFailure.message(unsafe, phase: .fee, storageError: "Storage retry needed"), "Storage retry needed")
        XCTAssertTrue(VaultRefreshFailure.message(URLError(.timedOut)).contains("connection"))
        var state = ProtectedVaultRefreshState()
        state.succeed(with: .init(checkedAt: .now, network: "mainnet", nodeLabel: "Node"))
        state.fail(message: "Storage retry needed")
        XCTAssertEqual(state.statusTitle(lastKnown: "Active"), "Active")
        XCTAssertTrue(state.isStale)
    }
}


@MainActor
final class DurableVaultFundingTests: XCTestCase {
    private let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let manager: VaultRecoveryFileManager
        let storage: ProtectedWalletStorage
        let store: ProtectedVaultStore
        let engine: KasSignerEngine
        let profile: WalletProfile
        let type: VaultArchiveRecordType
        let network: KaspaNetwork
        let id: UUID
        let signed: String
        let input: WalletUTXO
    }

    private func fixture(_ type: VaultArchiveRecordType, _ network: KaspaNetwork) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DurableFunding-" + UUID().uuidString)
        let defaults = UserDefaults(suiteName: "DurableFunding." + UUID().uuidString)!
        let manager = VaultRecoveryFileManager()
        let storage = ProtectedWalletStorage(fileManager: manager, directoryURL: root)
        let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
        let engine = KasSignerEngine()
        let hot = try await engine.testnetHotWallet(mnemonic: phrase) // Published fixture, never Keychain.
        // Same public account, re-encoded with Mainnet version bytes/checksum.
        let mainnetKey = "kpub2JXpdok4yzBUdLiywgMbE36ixpEnffDhG31kJpRextvhpBQgBJVPcQJ7A99JryUvi8JNBcnzGoiu4qbGcvCfpY1T2RWndCaUjJqhwDSUNw8"
        let imported = try await engine.importKpub(network == .mainnet ? mainnetKey : hot.wallet.kpub, network: network)
        let profile = WalletProfile(name: "Durable fixture", kpub: imported.kpub, network: network.rawValue,
            receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses)
        let id = UUID()
        let descriptor = try await engine.deriveProtectedVault(profile: profile, receiveIndex: 0,
            approvedAddresses: [profile.receiveAddresses[1]], recoveryAddress: profile.receiveAddresses[2],
            emergencyAnytime: true, delayDAA: 600, scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
        let key = descriptor.ownerPublicKey
        let keyBytes = stride(from: 0, to: key.count, by: 2).map { UInt8(key.dropFirst($0).prefix(2), radix: 16)! }
        let input = WalletUTXO(txID: String(repeating: "1", count: 64), index: 0, amount: 500_000_000,
            scriptPublicKey: [0x20] + keyBytes + [0xac], blockDAAScore: 1000, covenantID: nil,
            derivationChain: "receive", derivationIndex: 0)
        let unsigned: String
        switch type {
        case .protected:
            let vault = ProtectedVault(id: id, profileID: profile.id, amount: 1,
                approvedAddresses: [profile.receiveAddresses[1]], recoveryAddress: profile.receiveAddresses[2],
                recoveryPath: .emergencyAnytime, delayDays: 0, delayHours: 0, delayMinutes: 1,
                ownerDerivationIndex: 0, ownerPublicKey: key, redeemScriptHex: descriptor.redeemScriptHex,
                vaultAddress: descriptor.vaultAddress, scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
            XCTAssertTrue(store.add(vault))
            unsigned = try await engine.buildProtectedVaultFundingPSKB(profile: profile, selectedInputs: [input],
                vault: vault, amountSompi: 100_000_000, feeSompi: 500_000, changeIndex: 0)
        case .timeLocked:
            let time = try await engine.deriveTimeLockedDestination(profile: profile, receiveIndex: 0,
                destination: profile.receiveAddresses[1], locktimeDAA: 10000,
                nonceHex: "0303030303030303", scriptVersion: CovenantCreationPolicy.timeLockedScriptVersion)
            var draft = TimeLockedVaultSetupDraft(id: id, profileID: profile.id, unlockDate: .now.addingTimeInterval(300),
                selectedUTXOIDs: [input.id], destination: time.destinationAddress, amountText: "1",
                nonceHex: time.nonceHex, locktimeDAA: time.locktimeDAA, ownerDerivationIndex: time.ownerDerivationIndex,
                ownerPublicKey: time.ownerPublicKey, redeemScriptHex: time.redeemScriptHex, vaultAddress: time.vaultAddress)
            draft.scriptVersion = time.scriptVersion
            XCTAssertTrue(store.saveTimeLockedSetupDraft(draft))
            unsigned = try await engine.buildProtectedVaultFundingPSKB(profile: profile, selectedInputs: [input],
                vaultAddress: time.vaultAddress, amountSompi: 100_000_000, feeSompi: 500_000,
                changeIndex: 0, descriptorJSON: try XCTUnwrap(time.fundingDescriptorJSON))
        }
        // The fixture signer uses public test keys; native signatures bind the
        // transaction scripts/amounts identically for both network encodings.
        let signed = try await engine.signTestnet10FundingPSKB(unsigned, mnemonic: phrase)
        return Fixture(root: root, defaults: defaults, manager: manager, storage: storage, store: store,
            engine: engine, profile: profile, type: type, network: network, id: id, signed: signed, input: input)
    }

    private func stage(_ f: Fixture, store: ProtectedVaultStore? = nil) async throws -> VaultFundingAttempt {
        try await (store ?? f.store).stageFundingBroadcast(id: f.id, type: f.type, signed: f.signed,
            network: f.network, amount: 100_000_000, fee: 500_000, engine: f.engine)
    }
    private func cancel(_ f: Fixture, _ store: ProtectedVaultStore) -> Bool {
        f.type == .protected ? store.cancelProtectedDraft(id: f.id) : store.removeTimeLockedSetupDraft(id: f.id)
    }
    private func submit(_ f: Fixture, _ store: ProtectedVaultStore, _ io: VaultFundingBroadcastServices,
                        context: () throws -> Void = {}) async throws -> String {
        try await store.submitFundingBroadcast(id: f.id, type: f.type, profile: f.profile,
            network: f.network, engine: f.engine, node: [:], verifyContext: context, services: io)
    }

    func testBothVaultTypesJournalBeforeSubmissionAndSurviveLostResponseOnBothNetworks() async throws {
        for network in KaspaNetwork.allCases { for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, network)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let attempt = try await stage(f)
            let disk = ProtectedVaultStore(defaults: f.defaults, protectedStorage: f.storage)
            XCTAssertEqual(disk.fundingAttempt(id: f.id, type: type), attempt)
            XCTAssertFalse(cancel(f, disk))
            var sent = 0
            do {
                _ = try await submit(f, disk, .init(outputs: { _ in [] }, inputs: { [f.input] }, submit: { wire in
                    XCTAssertEqual(wire, attempt.signedPSKB); sent += 1; throw URLError(.timedOut)
                }))
                XCTFail("A lost response must remain unresolved")
            } catch { XCTAssertTrue(error.localizedDescription.contains(attempt.transactionID)) }
            XCTAssertEqual(sent, 1)
            let restarted = ProtectedVaultStore(defaults: f.defaults, protectedStorage: f.storage)
            XCTAssertEqual(restarted.fundingAttempt(id: f.id, type: type), attempt)
            XCTAssertFalse(cancel(f, restarted))
            let txid = try await submit(f, restarted, .init(outputs: { _ in [] }, inputs: { [f.input] }, submit: { wire in
                XCTAssertEqual(wire, attempt.signedPSKB); sent += 1; return attempt.transactionID
            }))
            XCTAssertEqual(txid, attempt.transactionID)
            XCTAssertEqual(sent, 2)
            XCTAssertEqual(restarted.fundingAttempt(id: f.id, type: type)?.acknowledged, true)
        } }
    }

    func testStorageFailureBeforeJournalPreventsSubmissionAndPostWriteFailureIsRecoverable() async throws {
        for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, .testnet10)
            defer { try? FileManager.default.removeItem(at: f.root) }
            f.manager.failDirectory = true
            do { _ = try await stage(f); XCTFail("Journal failure must stop submission") } catch { }
            XCTAssertNil(f.store.fundingAttempt(id: f.id, type: type))
            f.manager.failDirectory = false
            XCTAssertTrue(f.store.retryStorage())
            f.manager.failRegistryProtection = true
            do { _ = try await stage(f); XCTFail("Read-back/metadata failure must stop submission") } catch { }
            f.manager.failRegistryProtection = false
            XCTAssertTrue(f.store.retryStorage())
            XCTAssertNotNil(f.store.fundingAttempt(id: f.id, type: type))
            XCTAssertFalse(cancel(f, f.store))
        }
    }

    func testSuccessfulSubmissionWithFailedAcknowledgementCannotBecomeDeletable() async throws {
        for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, .testnet10)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let attempt = try await stage(f)
            let txid = try await submit(f, f.store, .init(outputs: { _ in [] }, inputs: { [f.input] }, submit: { _ in
                f.manager.failDirectory = true; return attempt.transactionID
            }))
            XCTAssertEqual(txid, attempt.transactionID)
            XCTAssertNotNil(f.store.storageError)
            f.manager.failDirectory = false
            let restarted = ProtectedVaultStore(defaults: f.defaults, protectedStorage: f.storage)
            XCTAssertFalse(cancel(f, restarted))
            XCTAssertEqual(restarted.fundingAttempt(id: f.id, type: type)?.transactionID, txid)
        }
    }

    func testPositiveLiveFundingSkipsResubmissionAndChangedInputsOrContextStopIt() async throws {
        let f = try await fixture(.protected, .testnet10)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let attempt = try await stage(f)
        let summary = try await f.engine.summarizePSKB(f.signed, network: f.network)
        let hex = try XCTUnwrap(summary.outputs?.first?.scriptHex)
        let script = stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }
        let observed = WalletUTXO(txID: attempt.transactionID, index: attempt.outputIndex, amount: attempt.amountSompi,
            scriptPublicKey: script, blockDAAScore: 2000, covenantID: attempt.covenantID)
        var sent = 0
        let result = try await submit(f, f.store, .init(outputs: { _ in [observed] }, inputs: {
            XCTFail("Live funding already proves this attempt"); return []
        }, submit: { _ in sent += 1; return attempt.transactionID }))
        XCTAssertEqual(result, attempt.transactionID)
        XCTAssertEqual(sent, 0)
        do {
            _ = try await submit(f, f.store, .init(outputs: { _ in [] }, inputs: { [] }, submit: { _ in sent += 1; return attempt.transactionID }))
            XCTFail("Changed inputs must prevent retry")
        } catch { }
        var contextChanged = false
        do {
            _ = try await submit(f, f.store, .init(outputs: { _ in contextChanged = true; return [] }, inputs: { [f.input] }, submit: { _ in sent += 1; return attempt.transactionID }),
                context: { if contextChanged { throw ExternalVaultDiscoveryError.changedDuringRefresh } })
            XCTFail("Changed context must prevent retry")
        } catch { }
        XCTAssertEqual(sent, 0)
        let current = try XCTUnwrap(f.store.vaults.first)
        XCTAssertTrue(try f.store.applyVerifiedRefresh(snapshot: current, roots: [observed], pendingUTXOs: [], discovered: [],
            completeHistory: true, info: .init(checkedAt: .now, network: f.network.rawValue, nodeLabel: "Fixture")))
        XCTAssertNil(f.store.fundingAttempt(id: f.id, type: f.type))
        XCTAssertFalse(cancel(f, f.store))
    }

    func testJournalSurvivesBackupRoundTripAndRejectsAlteredSignedPayload() async throws {
        for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, .testnet10)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let attempt = try await stage(f)
            let document = try f.store.recoveryDocument(for: f.profile)
            let targetRoot = f.root.appendingPathComponent("restored")
            let target = ProtectedVaultStore(defaults: f.defaults, protectedStorage: ProtectedWalletStorage(directoryURL: targetRoot))
            _ = try await target.restoreRecoveryDocument(document, for: f.profile, engine: f.engine)
            XCTAssertEqual(target.fundingAttempt(id: f.id, type: type), attempt)
            XCTAssertFalse(cancel(f, target))
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
            let key = type == .protected ? "vaults" : "timeLockedSetupDrafts"
            var entries = try XCTUnwrap(json[key] as? [[String: Any]])
            var altered = try XCTUnwrap(entries[0]["fundingAttempt"] as? [String: Any])
            altered["signedPSKB"] = "00"
            entries[0]["fundingAttempt"] = altered; json[key] = entries
            do {
                _ = try await target.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: json)), for: f.profile, engine: f.engine)
                XCTFail("Corrupt journal must not overwrite existing records")
            } catch { }
            XCTAssertEqual(target.fundingAttempt(id: f.id, type: type), attempt)
        }
    }

    func testStatusRetryAuthenticatesAndResumesExactSavedFundingAfterRelaunch() async throws {
        for network in KaspaNetwork.allCases { for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, network)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let attempt = try await stage(f)
            let reopened = ProtectedVaultStore(defaults: f.defaults, protectedStorage: f.storage)
            let retry = VaultFundingRetryCoordinator()
            var authorized = 0, submitted = 0, recorded = 0
            await retry.retry(id: f.id, type: type, profile: f.profile, network: network,
                store: reopened, engine: f.engine, node: [:], verifyContext: {},
                authorize: { authorized += 1; return true },
                services: .init(outputs: { _ in [] }, inputs: { [f.input] }, submit: { wire in
                    XCTAssertEqual(wire, attempt.signedPSKB); submitted += 1; throw URLError(.timedOut)
                }))
            XCTAssertEqual(retry.notice, .failed)
            XCTAssertEqual(reopened.fundingAttempt(id: f.id, type: type), attempt)
            let restarted = ProtectedVaultStore(defaults: f.defaults, protectedStorage: f.storage)
            let next = VaultFundingRetryCoordinator()
            await next.retry(id: f.id, type: type, profile: f.profile, network: network,
                store: restarted, engine: f.engine, node: [:], verifyContext: {},
                authorize: { authorized += 1; return true },
                services: .init(outputs: { _ in [] }, inputs: { [f.input] }, submit: { wire in
                    XCTAssertEqual(wire, attempt.signedPSKB); submitted += 1; return attempt.transactionID
                }), onSubmitted: { saved, id in
                    XCTAssertEqual(saved, attempt); XCTAssertEqual(id, attempt.transactionID); recorded += 1
                })
            XCTAssertEqual(authorized, 2); XCTAssertEqual(submitted, 2); XCTAssertEqual(recorded, 1)
            XCTAssertNil(next.notice); XCTAssertFalse(next.isWorking)
            XCTAssertEqual(restarted.fundingAttempt(id: f.id, type: type)?.acknowledged, true)
            XCTAssertFalse(cancel(f, restarted))
        } }
    }

    func testStatusRetryDenialContextChangeAndLeavingNeverSubmitOnEitherNetwork() async throws {
        for network in KaspaNetwork.allCases { for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, network)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let attempt = try await stage(f)
            for mode in 0..<3 {
                let retry = VaultFundingRetryCoordinator()
                var changed = false, authorizations = 0, reads = 0, sent = 0
                await retry.retry(id: f.id, type: type, profile: f.profile, network: network,
                    store: f.store, engine: f.engine, node: [:], verifyContext: {
                        if changed { throw ExternalVaultDiscoveryError.changedDuringRefresh }
                    }, authorize: {
                        authorizations += 1
                        if mode == 1 { changed = true }
                        if mode == 2 { retry.cancel() }
                        return mode != 0
                    }, services: .init(outputs: { _ in reads += 1; return [] }, inputs: { [f.input] }, submit: { _ in
                        sent += 1; return attempt.transactionID
                    }))
                XCTAssertEqual(authorizations, 1); XCTAssertEqual(reads, 0); XCTAssertEqual(sent, 0)
                XCTAssertEqual(retry.notice, mode == 1 ? .failed : nil)
                XCTAssertFalse(retry.isWorking)
                XCTAssertEqual(f.store.fundingAttempt(id: f.id, type: type), attempt)
            }
        } }
    }

    func testStatusRetryRecognizesExistingOutputAndRejectsChangedInputs() async throws {
        for network in KaspaNetwork.allCases { for type in [VaultArchiveRecordType.protected, .timeLocked] {
            let f = try await fixture(type, network)
            defer { try? FileManager.default.removeItem(at: f.root) }
            let attempt = try await stage(f)
            let summary = try await f.engine.summarizePSKB(attempt.signedPSKB, network: network)
            let output = try XCTUnwrap(summary.outputs?[Int(attempt.outputIndex)])
            let hex = try XCTUnwrap(output.scriptHex)
            var script = stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! }
            if script.count == 37 { script.removeFirst(2) }
            let live = WalletUTXO(txID: attempt.transactionID, index: attempt.outputIndex, amount: attempt.amountSompi,
                scriptPublicKey: script, blockDAAScore: 2000, covenantID: attempt.covenantID)
            let retry = VaultFundingRetryCoordinator()
            var sent = 0, recorded = 0
            await retry.retry(id: f.id, type: type, profile: f.profile, network: network,
                store: f.store, engine: f.engine, node: [:], verifyContext: {}, authorize: { true },
                services: .init(outputs: { _ in [live] }, inputs: { XCTFail("No input read needed"); return [] },
                    submit: { _ in sent += 1; return attempt.transactionID }),
                onSubmitted: { _, _ in recorded += 1 })
            XCTAssertEqual(sent, 0); XCTAssertEqual(recorded, 1); XCTAssertNil(retry.notice)
            await retry.retry(id: f.id, type: type, profile: f.profile, network: network,
                store: f.store, engine: f.engine, node: [:], verifyContext: {}, authorize: { true },
                services: .init(outputs: { _ in [] }, inputs: { [] }, submit: { _ in sent += 1; return attempt.transactionID }))
            XCTAssertEqual(sent, 0); XCTAssertEqual(retry.notice, .failed)
            XCTAssertEqual(retry.notice?.rawValue, "Funding retry failed")
        } }
    }

    func testStatusRetryIgnoresDoubleTapAndCancellationAllowsFreshRetry() async throws {
        let f = try await fixture(.protected, .testnet10)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let attempt = try await stage(f)
        let retry = VaultFundingRetryCoordinator()
        let started = expectation(description: "Authentication started")
        var release: CheckedContinuation<Bool, Never>?
        var authorizations = 0, sent = 0
        let io = VaultFundingBroadcastServices(outputs: { _ in [] }, inputs: { [f.input] }, submit: { _ in
            sent += 1; return attempt.transactionID
        })
        let first = Task { @MainActor in
            await retry.retry(id: f.id, type: f.type, profile: f.profile, network: f.network,
                store: f.store, engine: f.engine, node: [:], verifyContext: {}, authorize: {
                    authorizations += 1
                    return await withCheckedContinuation { release = $0; started.fulfill() }
                }, services: io)
        }
        await fulfillment(of: [started], timeout: 2)
        await retry.retry(id: f.id, type: f.type, profile: f.profile, network: f.network,
            store: f.store, engine: f.engine, node: [:], verifyContext: {},
            authorize: { authorizations += 1; return true }, services: io)
        XCTAssertEqual(authorizations, 1)
        retry.cancel(); release?.resume(returning: true); await first.value
        XCTAssertEqual(sent, 0); XCTAssertNil(retry.notice); XCTAssertFalse(retry.isWorking)
        await retry.retry(id: f.id, type: f.type, profile: f.profile, network: f.network,
            store: f.store, engine: f.engine, node: [:], verifyContext: {}, authorize: { true }, services: io)
        XCTAssertEqual(sent, 1); XCTAssertNil(retry.notice)
    }

}

@MainActor
final class VaultStartupReadRecoveryTests: XCTestCase {
    func testLockedStartupCanRetryReadWithoutRewritingOrUsingLegacyFallback() throws {
        for code in [CocoaError.Code.fileReadNoPermission, .fileReadNoSuchFile] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("StartupRead-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let defaults = UserDefaults(suiteName: "StartupRead." + UUID().uuidString)!
            let normal = ProtectedWalletStorage(directoryURL: root)
            let first = ProtectedVaultStore(defaults: defaults, protectedStorage: normal)
            let vault = ProtectedVault(profileID: UUID(), amount: 1, approvedAddresses: ["kaspa:a"],
                delayDays: 1, delayHours: 0, delayMinutes: 0)
            XCTAssertTrue(first.add(vault))
            let url = root.appendingPathComponent("protected-vault-state.json")
            let before = try Data(contentsOf: url)
            defaults.set(Data("invalid legacy fallback".utf8), forKey: "kassigner.protectedVaults.v1")
            var locked = true
            let storage = ProtectedWalletStorage(directoryURL: root, readData: { url in
                if locked { throw CocoaError(code) }
                return try Data(contentsOf: url)
            })
            let restarted = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
            XCTAssertTrue(restarted.canRetryStorage)
            XCTAssertTrue(restarted.vaults.isEmpty)
            XCTAssertFalse(restarted.retryStorage())
            XCTAssertFalse(restarted.saveSetupDraft(.init(profileID: UUID(), approvedAddressCount: 1,
                approvedAddresses: ["kaspa:a"], recoveryAddress: "kaspa:b", recoveryPath: .emergencyAnytime,
                delayDays: 1, delayHours: 0, delayMinutes: 0, selectedUTXOIDs: [])))
            locked = false
            XCTAssertTrue(restarted.retryStorage())
            XCTAssertEqual(restarted.vaults, [vault])
            XCTAssertNil(restarted.storageError)
            XCTAssertEqual(try Data(contentsOf: url), before)

        }
    }

    func testRetryDoesNotReplaceMissingCorruptOrUnsupportedStartupRegistry() throws {
        for invalid in [Data("broken json".utf8), Data(#"{"version":99,"vaults":[],"setupDrafts":[],"lastOpenedAtByItemKey":{},"walletFingerprintsByProfileID":{}}"#.utf8), nil] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("InvalidStartup-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let defaults = UserDefaults(suiteName: "InvalidStartup." + UUID().uuidString)!
            _ = ProtectedVaultStore(defaults: defaults, protectedStorage: ProtectedWalletStorage(directoryURL: root))
            var locked = true
            let storage = ProtectedWalletStorage(directoryURL: root, readData: { url in
                if locked { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: url)
            })
            let store = ProtectedVaultStore(defaults: defaults, protectedStorage: storage)
            let url = root.appendingPathComponent("protected-vault-state.json")
            if let invalid { try invalid.write(to: url) } else { try FileManager.default.removeItem(at: url) }
            locked = false
            XCTAssertFalse(store.retryStorage())
            if let invalid { XCTAssertEqual(try Data(contentsOf: url), invalid) }
            else { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        }
    }
}


@MainActor
final class BatchTwoRecoveryTests: XCTestCase {
    private func store(at root: URL) -> ProtectedVaultStore {
        ProtectedVaultStore(defaults: UserDefaults(suiteName: "BatchTwo." + UUID().uuidString)!,
            protectedStorage: ProtectedWalletStorage(directoryURL: root))
    }
    private func fixture(_ network: KaspaNetwork, engine: KasSignerEngine) async throws -> (WalletProfile, WalletProfile, ProtectedVault) {
        let raw = "038f332e" + "03" + "00000000" + "80000000" + String(repeating: "01", count: 32)
            + "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let imported = try await engine.importKpub(KpubQRPayload.canonicalKpub(from: "01" + raw), network: network)
        let source = WalletProfile(name: "Source", kpub: imported.kpub, network: network.rawValue,
            receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
        let target = WalletProfile(name: "Restored", kpub: imported.kpub, network: network.rawValue,
            receiveAddresses: imported.receiveAddresses, changeAddresses: imported.changeAddresses, signingMode: .external)
        let descriptor = try await engine.deriveProtectedVault(profile: source, receiveIndex: 0,
            approvedAddresses: [source.receiveAddresses[1]], recoveryAddress: source.receiveAddresses[2],
            emergencyAnytime: true, delayDAA: 600, scriptVersion: CovenantCreationPolicy.protectedScriptVersion)
        let vault = ProtectedVault(profileID: source.id, amount: 1, approvedAddresses: [source.receiveAddresses[1]],
            recoveryAddress: source.receiveAddresses[2], recoveryPath: .emergencyAnytime,
            delayDays: 0, delayHours: 0, delayMinutes: 1,
            ownerDerivationIndex: descriptor.ownerDerivationIndex, ownerPublicKey: descriptor.ownerPublicKey,
            redeemScriptHex: descriptor.redeemScriptHex, vaultAddress: descriptor.vaultAddress, scriptVersion: descriptor.scriptVersion)
        return (source, target, vault)
    }

    func testPendingThresholdKeepsConsensusBoundaryAndRejectsUnknownOrOverflow() {
        XCTAssertEqual(CovenantDAAMaturity.pendingThreshold(blockDAA: 1000, delayDAA: 600), 1600)
        XCTAssertFalse(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1599, blockDAA: 1000, delayDAA: 600))
        XCTAssertTrue(CovenantDAAMaturity.pendingIsSpendable(currentDAA: 1600, blockDAA: 1000, delayDAA: 600))
        XCTAssertNil(CovenantDAAMaturity.pendingThreshold(blockDAA: 0, delayDAA: 600))
        XCTAssertNil(CovenantDAAMaturity.pendingThreshold(blockDAA: UInt64.max, delayDAA: 600))
        XCTAssertNil(CovenantDAAMaturity.pendingThreshold(blockDAA: UInt64.max - 599, delayDAA: 600))
        XCTAssertEqual(CovenantDAAMaturity.pendingThreshold(blockDAA: UInt64.max - 600, delayDAA: 600), UInt64.max)
        XCTAssertFalse(CovenantDAAMaturity.pendingIsSpendable(currentDAA: UInt64.max, blockDAA: UInt64.max, delayDAA: 600))
    }

    func testBackupImportRejectsBadDAABeforeAnyWriteOnBothNetworks() async throws {
        let engine = KasSignerEngine()
        for network in KaspaNetwork.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchTwoDAA-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let (profile, restored, vault) = try await fixture(network, engine: engine)
            let source = store(at: root.appendingPathComponent("source"))
            XCTAssertTrue(source.add(vault))
            let destination = profile.receiveAddresses[3]
            let pending = try await engine.deriveProtectedVaultPendingWithRecovery(vault: vault, destination: destination)
            XCTAssertTrue(source.recordPendingWithdrawal(id: vault.id, destination: destination,
                pendingAddress: pending.pendingAddress, transactionID: String(repeating: "d", count: 64),
                pendingBalanceSompi: 95_000_000, pendingBlockDAAScore: 1000,
                covenantID: String(repeating: "e", count: 64)))
            let document = try source.recoveryDocument(for: profile)
            let targetRoot = root.appendingPathComponent("target")
            let target = store(at: targetRoot)
            _ = try await target.restoreRecoveryDocument(document, for: restored, engine: engine)
            let before = target.vaults
            let file = targetRoot.appendingPathComponent("protected-vault-state.json")
            let bytes = try Data(contentsOf: file)
            let original = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
            for score in [UInt64(0), UInt64.max - 599, UInt64.max] {
                var bad = original
                var records = try XCTUnwrap(bad["vaults"] as? [[String: Any]])
                var withdrawals = try XCTUnwrap(records[0]["pendingWithdrawals"] as? [[String: Any]])
                withdrawals[0]["pendingBlockDAAScore"] = NSNumber(value: score)
                records[0]["pendingWithdrawals"] = withdrawals
                bad["vaults"] = records
                // Prove that rejection is validation, rather than a JSON number/parser failure.
                let decoded = try JSONDecoder().decode(ProtectedVault.self, from: JSONSerialization.data(withJSONObject: records[0]))
                XCTAssertEqual(decoded.pendingWithdrawals.first?.pendingBlockDAAScore, score)
                do {
                    _ = try await target.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: bad)), for: restored, engine: engine)
                    XCTFail("Invalid pending DAA must reject the entire import")
                } catch { XCTAssertTrue(error.localizedDescription.contains("invalid pending-output")) }
                XCTAssertEqual(target.vaults, before)
                XCTAssertEqual(try Data(contentsOf: file), bytes)
            }
            // Absent confirmation data remains a supported legacy/unconfirmed state.
            for score in [UInt64.max - 600, nil] {
                var valid = original
                var records = try XCTUnwrap(valid["vaults"] as? [[String: Any]])
                var withdrawals = try XCTUnwrap(records[0]["pendingWithdrawals"] as? [[String: Any]])
                if let score { withdrawals[0]["pendingBlockDAAScore"] = NSNumber(value: score) }
                else { withdrawals[0].removeValue(forKey: "pendingBlockDAAScore") }
                records[0]["pendingWithdrawals"] = withdrawals; valid["vaults"] = records
                let clean = store(at: root.appendingPathComponent(UUID().uuidString))
                _ = try await clean.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: valid)), for: restored, engine: engine)
                XCTAssertEqual(clean.vaults.first?.pendingWithdrawals.first?.pendingBlockDAAScore, score)
            }
        }
    }

    func testFundingPreferencesSurviveNewDuplicateAndLegacyBackupImportsOnBothNetworks() async throws {
        let engine = KasSignerEngine()
        for network in KaspaNetwork.allCases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("BatchTwoPreferences-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let (profile, restored, base) = try await fixture(network, engine: engine)
            let importedChoices = ProtectedVaultFundingPreferences(amountText: "1", sendMax: false,
                changeAddressIndex: 3, feeChoiceRawValue: "custom", customFeeText: "0.005")
            let localChoices = ProtectedVaultFundingPreferences(amountText: "2", sendMax: true,
                changeAddressIndex: 4, feeChoiceRawValue: "normal", customFeeText: "0.007")
            let source = store(at: root.appendingPathComponent("source"))
            var backedUp = base; backedUp.fundingPreferences = importedChoices
            XCTAssertTrue(source.add(backedUp))
            let sourceSetup = ProtectedVaultSetupDraft(profileID: profile.id, approvedAddressCount: 1,
                approvedAddresses: base.approvedAddresses, recoveryAddress: base.recoveryAddress!,
                recoveryPath: .emergencyAnytime, delayDays: 0, delayHours: 0, delayMinutes: 1,
                selectedUTXOIDs: [], step: .reviewDetails, scriptVersion: base.scriptVersion,
                fundingPreferences: importedChoices)
            XCTAssertTrue(source.saveSetupDraft(sourceSetup))
            let document = try source.recoveryDocument(for: profile)
            let targetRoot = root.appendingPathComponent("target")
            let target = store(at: targetRoot)
            var local = base.reassociated(to: restored.id)
            local.amount = 2; local.usesSendMaxFunding = true; local.fundingPreferences = localChoices
            XCTAssertTrue(target.add(local))
            var localSetup = sourceSetup.reassociated(to: restored.id)
            localSetup.fundingPreferences = localChoices
            XCTAssertTrue(target.saveSetupDraft(localSetup))
            _ = try await target.restoreRecoveryDocument(document, for: restored, engine: engine)
            XCTAssertEqual(target.setupDraft(id: sourceSetup.id)?.fundingPreferences, localChoices)
            XCTAssertEqual(target.vaults.first?.fundingPreferences, localChoices)
            XCTAssertEqual(target.vaults.first?.amount, 2)
            XCTAssertEqual(target.vaults.first?.usesSendMaxFunding, true)
            XCTAssertEqual(store(at: targetRoot).vaults.first?.fundingPreferences, localChoices)
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: document.data) as? [String: Any])
            var records = try XCTUnwrap(legacy["vaults"] as? [[String: Any]])
            records[0].removeValue(forKey: "fundingPreferences"); legacy["vaults"] = records
            var setups = try XCTUnwrap(legacy["setupDrafts"] as? [[String: Any]])
            setups[0].removeValue(forKey: "fundingPreferences"); legacy["setupDrafts"] = setups
            _ = try await target.restoreRecoveryDocument(.init(data: JSONSerialization.data(withJSONObject: legacy)), for: restored, engine: engine)
            XCTAssertEqual(target.setupDraft(id: sourceSetup.id)?.fundingPreferences, localChoices)
            XCTAssertEqual(target.vaults.first?.fundingPreferences, localChoices)
            let oldTarget = store(at: root.appendingPathComponent("old-target"))
            XCTAssertTrue(oldTarget.add(base.reassociated(to: restored.id)))
            var oldSetup = sourceSetup.reassociated(to: restored.id)
            oldSetup.fundingPreferences = nil
            XCTAssertTrue(oldTarget.saveSetupDraft(oldSetup))
            _ = try await oldTarget.restoreRecoveryDocument(document, for: restored, engine: engine)
            XCTAssertEqual(oldTarget.vaults.first?.fundingPreferences, importedChoices)
            XCTAssertEqual(oldTarget.setupDraft(id: sourceSetup.id)?.fundingPreferences, importedChoices)
            let emptyTarget = store(at: root.appendingPathComponent("new-target"))
            _ = try await emptyTarget.restoreRecoveryDocument(document, for: restored, engine: engine)
            XCTAssertEqual(emptyTarget.vaults.first?.fundingPreferences, importedChoices)
            XCTAssertEqual(emptyTarget.setupDraft(id: sourceSetup.id)?.fundingPreferences, importedChoices)
        }
    }
}

@MainActor
final class LocalSigningContextTests: XCTestCase {
    func testAccountNetworkNodeAndReviewChangesDuringAuthenticationNeverSubmit() async throws {
        let account = UUID()
        let initial = VaultRefreshCoordinator.Context(network: "testnet-10", node: ["url": "wss://original.invalid"])
        for change in 0..<4 {
            var reviewSession = UUID()
            let originalSession = reviewSession
            var current = initial
            var selected: UUID? = account
            var submissions = 0
            do {
                _ = try await TransactionBroadcastAuthorization.run(verifyContext: {
                    guard reviewSession == originalSession else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
                    try CovenantNetworkPolicy.requireCurrentReview(initial, current: current, accountID: account, selectedAccountID: selected)
                }, authorize: {
                    await Task.yield()
                    switch change {
                    case 0: selected = UUID()
                    case 1: current = .init(network: "mainnet", node: ["url": "wss://original.invalid"])
                    case 2: current = .init(network: "testnet-10", node: ["url": "wss://changed.invalid"])
                    default: reviewSession = UUID()
                    }
                    return true
                }, broadcast: { submissions += 1; return String(repeating: "a", count: 64) })
                XCTFail("A changed signing context must invalidate authorization")
            } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
            XCTAssertEqual(submissions, 0)
        }
    }

    func testStableAuthorizedContextBroadcastsAndDeniedOrStaleContextNeverDoes() async throws {
        let account = UUID()
        let initial = VaultRefreshCoordinator.Context(network: "testnet-10", node: ["url": "wss://original.invalid"])
        var selected: UUID? = account
        var submissions = 0
        var authorizations = 0
        let check = { try CovenantNetworkPolicy.requireCurrentReview(initial, current: initial, accountID: account, selectedAccountID: selected) }
        let expected = String(repeating: "b", count: 64)
        let result = try await TransactionBroadcastAuthorization.run(verifyContext: check,
            authorize: { authorizations += 1; await Task.yield(); return true },
            broadcast: { submissions += 1; return expected })
        XCTAssertEqual(result, expected)
        let denied = try await TransactionBroadcastAuthorization.run(verifyContext: check,
            authorize: { authorizations += 1; return false }, broadcast: { submissions += 1; return expected })
        XCTAssertNil(denied)
        selected = nil
        do {
            _ = try await TransactionBroadcastAuthorization.run(verifyContext: check,
                authorize: { authorizations += 1; return true }, broadcast: { submissions += 1; return expected })
            XCTFail("A stale account must be rejected before authentication")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
        XCTAssertEqual(submissions, 1)
        XCTAssertEqual(authorizations, 2)
    }

    func testCancelledAuthenticationCannotSubmit() async throws {
        var submissions = 0
        let pending = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TransactionBroadcastAuthorization.run(verifyContext: {}, authorize: { true },
                broadcast: { submissions += 1; return String(repeating: "c", count: 64) })
        }
        do { _ = try await pending.value; XCTFail("Cancellation must invalidate broadcast authorization") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(submissions, 0)
    }
}


@MainActor
final class VaultPostBroadcastVerificationTests: XCTestCase {
    func testTemporaryHistoryLagRetriesAndSucceeds() async throws {
        var calls = 0
        var pauses: [UInt64] = []
        try await VaultPostBroadcastVerification.run(isCurrent: { true }, pause: { pauses.append($0) }) {
            calls += 1
            if calls < 3 { throw ExternalVaultDiscoveryError.incompleteHistory }
        }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(pauses, [1, 2])
    }

    func testPersistentHistoryFailureStopsAtBoundAndRemainsFailure() async {
        var calls = 0
        var pauses: [UInt64] = []
        do {
            try await VaultPostBroadcastVerification.run(isCurrent: { true }, pause: { pauses.append($0) }) {
                calls += 1
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            XCTFail("Incomplete history must never count as verified")
        } catch { XCTAssertTrue(error is ExternalVaultDiscoveryError) }
        XCTAssertEqual(calls, 5)
        XCTAssertEqual(pauses, [1, 2, 4, 8])
    }

    func testNonVisibilityFailureIsNotRetried() async {
        var calls = 0
        do {
            try await VaultPostBroadcastVerification.run(isCurrent: { true }, pause: { _ in XCTFail("Unexpected retry") }) {
                calls += 1
                throw NSError(domain: "storage-or-verification", code: 1)
            }
            XCTFail("Failure was swallowed")
        } catch { XCTAssertFalse(error is ExternalVaultDiscoveryError) }
        XCTAssertEqual(calls, 1)
    }

    func testContextChangeDuringBackoffStopsFurtherNodeCalls() async {
        var current = true
        var calls = 0
        do {
            try await VaultPostBroadcastVerification.run(isCurrent: { current }, pause: { _ in current = false }) {
                calls += 1
                throw ExternalVaultDiscoveryError.missingPendingOutput
            }
            XCTFail("Stale account/node context accepted")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls, 1)
    }

    func testContextChangeDuringVerificationCannotSucceed() async {
        var current = true
        do {
            try await VaultPostBroadcastVerification.run(isCurrent: { current }) { current = false }
            XCTFail("Stale success accepted")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testCancellationDoesNotStartVerification() async {
        var calls = 0
        let task = Task {
            try await VaultPostBroadcastVerification.run(isCurrent: { true }) { calls += 1 }
        }
        task.cancel()
        do { try await task.value; XCTFail("Cancelled verification succeeded") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(calls, 0)
    }

    func testPostBroadcastProofWaitsForOlderJobThenRunsFresh() async throws {
        let coordinator = VaultRefreshCoordinator()
        let key = VaultRefreshCoordinator.Key.vault(UUID())
        let context = VaultRefreshCoordinator.Context(network: "mainnet", node: ["node": "fixture"])
        let started = expectation(description: "Old proof started")
        var release: CheckedContinuation<[WalletUTXO], Error>?
        var freshCalls = 0
        let old = Task { try await coordinator.run(key: key, context: context) {
            try await withCheckedThrowingContinuation { release = $0; started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 2)
        let fresh = Task { try await coordinator.runFresh(key: key, context: context) {
            freshCalls += 1
            return []
        } }
        await Task.yield()
        XCTAssertEqual(freshCalls, 0)
        release?.resume(throwing: ExternalVaultDiscoveryError.incompleteHistory)
        _ = try? await old.value
        _ = try await fresh.value
        XCTAssertEqual(freshCalls, 1)
    }

    func testOldVerificationCannotClearNewSubmissionProgress() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VaultVerificationTokens-\(UUID())"))
        let store = ProtectedVaultStore(defaults: defaults,
            protectedStorage: ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory.appending(path: "VaultVerificationTokens-\(UUID())")))
        let id = UUID()
        let old = store.beginPostBroadcastVerification(id: id)
        let current = store.beginPostBroadcastVerification(id: id)
        let preferences = AppPreferences(defaults: defaults)
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        await store.verifyAfterBroadcast(id: id, token: old, context: context,
            engine: KasSignerEngine(), preferences: preferences, isCurrentAccount: { false })
        XCTAssertEqual(store.postBroadcastVerificationTokens[id], current)
        await store.verifyAfterBroadcast(id: id, token: current, context: context,
            engine: KasSignerEngine(), preferences: preferences, isCurrentAccount: { false })
        XCTAssertNil(store.postBroadcastVerificationTokens[id])
    }

    func testFreshTimeLockCheckWaitsForPreBroadcastProof() async throws {
        let coordinator = VaultRefreshCoordinator()
        let key = VaultRefreshCoordinator.Key.timeLocked(UUID())
        let context = VaultRefreshCoordinator.Context(network: "mainnet", node: ["node": "fixture"])
        let started = expectation(description: "Pre-broadcast time-lock check")
        var release: CheckedContinuation<[WalletUTXO], Error>?
        var freshCalls = 0
        let old = Task { try await coordinator.run(key: key, context: context) {
            try await withCheckedThrowingContinuation { release = $0; started.fulfill() }
        } }
        await fulfillment(of: [started], timeout: 2)
        let fresh = Task { try await coordinator.run(key: key, context: context, fresh: true) {
            freshCalls += 1
            return []
        } }
        await Task.yield()
        XCTAssertEqual(freshCalls, 0)
        release?.resume(returning: [])
        _ = try await old.value
        _ = try await fresh.value
        XCTAssertEqual(freshCalls, 1, "A pre-submit success is not a post-submit proof")
    }

    func testFundingRouteRetainsCompleteSnapshotAcrossBackAndReentry() {
        let vault = ProtectedVault(profileID: UUID(), amount: 1, approvedAddresses: ["kaspa:fixture"],
            delayDays: 1, delayHours: 0, delayMinutes: 0, covenantIDs: [])
        let input = WalletUTXO(txID: String(repeating: "a", count: 64), index: 0,
            amount: 150_000_000, scriptPublicKey: [0], blockDAAScore: 42, covenantID: nil)
        var inputs = [input]
        var preferences = ProtectedVaultFundingPreferences(amountText: "1", sendMax: false,
            changeAddressIndex: 7, feeChoiceRawValue: "custom", customFeeText: "0.001")
        let session = ProtectedVaultFundingSession(vault: vault, selectedUTXOs: inputs, preferences: preferences)
        let path = [session]
        inputs.removeAll()
        preferences.customFeeText = "0.002"
        XCTAssertEqual(path[0].vault, vault)
        XCTAssertEqual(path[0].selectedUTXOs, [input])
        XCTAssertEqual(path[0].preferences.customFeeText, "0.001")
        XCTAssertEqual(path[0].preferences.changeAddressIndex, 7)
        let reopened = ProtectedVaultFundingSession(vault: vault, selectedUTXOs: [input], preferences: preferences)
        XCTAssertNotEqual(session, reopened)
        XCTAssertEqual(Set([session, reopened]).count, 2)
    }
}


@MainActor
final class CovenantChangeAddressWarningTests: XCTestCase {
    private func fixture(_ network: KaspaNetwork) throws -> (WalletStore, WalletProfile) {
        let root = FileManager.default.temporaryDirectory.appending(path: "CovenantChangeWarning-\(UUID())")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CovenantChangeWarning-\(UUID())"))
        let wallet = WalletStore(protectedStorage: ProtectedWalletStorage(directoryURL: root),
            defaults: defaults, transactionCacheDirectoryURL: root.appending(path: "transactions"))
        let profile = WalletProfile(name: "Public fixture", kpub: "fixture", network: network.rawValue,
            changeAddresses: [network.addressPrefix + "change0", network.addressPrefix + "change1"])
        XCTAssertTrue(wallet.add(profile))
        return (wallet, profile)
    }

    func testFreshChangeDoesNotWarnOrCommitSelectionOnEitherNetwork() async throws {
        for network in KaspaNetwork.allCases {
            let (wallet, profile) = try fixture(network)
            let output = PlannedChangeOutput(addressIndex: 0, address: profile.changeAddresses[0], amountSompi: 0)
            let warning = await changeAddressFreshnessWarning(for: [output], profileID: profile.id,
                walletStore: wallet, checkStatus: { _ in .fresh })
            XCTAssertNil(warning)
            XCTAssertEqual(wallet.profiles.first?.nextChangeIndex, profile.nextChangeIndex)
            XCTAssertFalse(wallet.isChangeAddressLocallyUsed(output.address, profileID: profile.id))
        }
    }

    func testRemoteUsedAddressUsesNormalSendingWarningOnEitherNetwork() async throws {
        for network in KaspaNetwork.allCases {
            let (wallet, profile) = try fixture(network)
            let output = PlannedChangeOutput(addressIndex: 1, address: profile.changeAddresses[1], amountSompi: 0)
            let warning = await changeAddressFreshnessWarning(for: [output], profileID: profile.id,
                walletStore: wallet, checkStatus: { _ in .used })
            XCTAssertEqual(warning, "Change address #2 has been used before. Using this address may reduce transaction privacy. You can choose a different address or continue anyway.")
            XCTAssertEqual(wallet.profiles.first?.nextChangeIndex, profile.nextChangeIndex)
        }
    }

    func testLocallyBroadcastChangeWarnsEvenWhenRemoteWouldSayFresh() async throws {
        let (wallet, profile) = try fixture(.mainnet)
        XCTAssertTrue(wallet.recordBroadcastedTransaction(profileID: profile.id,
            transactionID: String(repeating: "a", count: 64), destination: "kaspa:recipient",
            amountSompi: 1, feeSompi: 1, committedChangeIndices: [0]))
        let output = PlannedChangeOutput(addressIndex: 0, address: profile.changeAddresses[0], amountSompi: 0)
        let warning = await changeAddressFreshnessWarning(for: [output], profileID: profile.id,
            walletStore: wallet, checkStatus: { _ in XCTFail("Local use must not depend on a remote lookup"); return .fresh })
        XCTAssertTrue(try XCTUnwrap(warning).contains("#1 has been used before"))
    }

    func testUnavailableFreshnessRequiresExplicitWarning() async throws {
        let (wallet, profile) = try fixture(.testnet10)
        let output = PlannedChangeOutput(addressIndex: 0, address: profile.changeAddresses[0], amountSompi: 0)
        let warning = await changeAddressFreshnessWarning(for: [output], profileID: profile.id,
            walletStore: wallet, checkStatus: { _ in throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(warning, "Freshness could not be verified for change address #1. Using this address may reduce transaction privacy. You can choose a different address or continue anyway.")
        XCTAssertFalse(wallet.isChangeAddressLocallyUsed(output.address, profileID: profile.id))
    }
}


@MainActor
final class ProtectedVaultWithdrawalReviewCoordinatorTests: XCTestCase {
    private let vaultID = UUID()
    private let ownerID = UUID()

    private func source(index: UInt32 = 0, amount: UInt64 = 100_000_000,
                        block: UInt64 = 1000, script: [UInt8] = [0], covenant: String = "c") -> WalletUTXO {
        WalletUTXO(txID: String(repeating: "a", count: 64), index: index, amount: amount,
            scriptPublicKey: script, blockDAAScore: block, covenantID: String(repeating: covenant, count: 64))
    }

    private func selection(destination: String = "kaspa:destination", path: String = "approved",
                           input: WalletUTXO? = nil, account: UUID? = nil, network: String = "mainnet",
                           node: String = "node-a", pending: UUID? = nil, block: UInt64? = nil,
                           rule: String = "contract", signer: String = "owner") -> ProtectedVaultWithdrawalReviewSelection {
        .init(vaultID: vaultID, selectedAccountID: account ?? ownerID,
            context: .init(network: network, node: ["node": node]), path: path,
            destination: destination, source: input ?? source(), pendingID: pending,
            pendingBlockDAA: block, ruleIdentity: [rule], signingIdentity: [signer])
    }

    func testRepeatedEntryAndSigningReturnReuseOnePreparedReview() async throws {
        let coordinator = ProtectedVaultWithdrawalReviewCoordinator()
        let request = selection()
        let started = expectation(description: "One preparation")
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        let first = try XCTUnwrap(coordinator.submit(request) { _ in
            calls += 1
            await withCheckedContinuation { release = $0; started.fulfill() }
            return true
        })
        await fulfillment(of: [started], timeout: 2)
        // A delayed SwiftUI selection notification must reuse work already started for this key.
        XCTAssertTrue(coordinator.matchesSelection(request))
        let duplicate = coordinator.submit(request) { _ in calls += 1; return true }
        release?.resume()
        await first.value; await duplicate?.value
        XCTAssertEqual(calls, 1)
        let token = coordinator.generation
        let returnedFromSigning = coordinator.submit(request) { _ in calls += 1; return true }
        await returnedFromSigning?.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(coordinator.generation, token)
        XCTAssertTrue(coordinator.matchesSelection(request))
        XCTAssertFalse(coordinator.matchesSelection(selection(destination: "kaspa:changed")))
        XCTAssertFalse(coordinator.isPreparing)
    }

    func testRapidChangesSerializeAndOnlyLatestReviewCanPublish() async throws {
        let coordinator = ProtectedVaultWithdrawalReviewCoordinator()
        let started = expectation(description: "Uncancellable node request")
        var release: CheckedContinuation<Void, Never>?
        var active = 0, maximumActive = 0
        var published: [String] = []
        var skippedCalls = 0
        let first = try XCTUnwrap(coordinator.submit(selection()) { token in
            active += 1; maximumActive = max(maximumActive, active)
            await withCheckedContinuation { release = $0; started.fulfill() }
            active -= 1
            if coordinator.isCurrent(token) { published.append("stale") }
            return true
        })
        await fulfillment(of: [started], timeout: 2)
        coordinator.submit(selection(destination: "kaspa:intermediate")) { _ in skippedCalls += 1; return true }
        let latest = try XCTUnwrap(coordinator.submit(selection(destination: "kaspa:latest")) { token in
            active += 1; maximumActive = max(maximumActive, active)
            if coordinator.isCurrent(token) { published.append("latest") }
            active -= 1
            return true
        })
        await Task.yield()
        XCTAssertEqual(active, 1)
        release?.resume()
        await first.value; await latest.value
        XCTAssertEqual(maximumActive, 1)
        XCTAssertEqual(skippedCalls, 0)
        XCTAssertEqual(published, ["latest"])
    }

    func testEverySigningRelevantSelectionChangeInvalidatesOldReview() async throws {
        let changes = [
            selection(destination: "kaspa:other"), selection(path: "beginDelay"),
            selection(input: source(index: 1)), selection(input: source(amount: 99_000_000)),
            selection(input: source(block: 1001)), selection(input: source(script: [1])),
            selection(input: source(covenant: "d")), selection(account: UUID()),
            selection(network: "testnet-10"), selection(node: "node-b"),
            selection(pending: UUID()), selection(block: 1234),
            selection(rule: "different-fee-cap-or-rule"), selection(signer: "different-signing-key")
        ]
        for changed in changes {
            let coordinator = ProtectedVaultWithdrawalReviewCoordinator()
            let original = try XCTUnwrap(coordinator.submit(selection()) { _ in true })
            await original.value
            let token = coordinator.generation
            let replacement = try XCTUnwrap(coordinator.submit(changed) { _ in true })
            XCTAssertFalse(coordinator.isCurrent(token))
            await replacement.value
            XCTAssertFalse(coordinator.isPreparing)
        }
    }

    func testFailureCanRetryAndLowerFeeApprovalReplacesExactlyOneGeneration() async throws {
        let coordinator = ProtectedVaultWithdrawalReviewCoordinator()
        let request = selection()
        var calls = 0
        let failed = coordinator.submit(request) { _ in calls += 1; return false }
        await failed?.value
        let retry = coordinator.submit(request) { _ in calls += 1; return true }
        await retry?.value
        XCTAssertEqual(calls, 2)
        let oldToken = coordinator.generation
        let explicitLowerFeeApproval = coordinator.submit(request, force: true) { _ in calls += 1; return true }
        await explicitLowerFeeApproval?.value
        XCTAssertEqual(calls, 3)
        XCTAssertFalse(coordinator.isCurrent(oldToken))
        let duplicate = coordinator.submit(request) { _ in calls += 1; return true }
        await duplicate?.value
        XCTAssertEqual(calls, 3)
    }

    func testAutomaticReadinessFailuresAreBoundedAndExplicitRetryCanContinue() async {
        let coordinator = ProtectedVaultWithdrawalReviewCoordinator()
        let request = selection(path: "mature", pending: UUID(), block: 1000)
        var calls = 0
        for _ in 0..<10 {
            let task = coordinator.submit(request) { _ in calls += 1; return false }
            await task?.value
        }
        XCTAssertEqual(calls, 5)
        XCTAssertFalse(coordinator.isPreparing)
        let retry = coordinator.submit(request, force: true) { _ in calls += 1; return true }
        await retry?.value
        XCTAssertEqual(calls, 6)
    }

    func testLeavingReviewCancelsPublicationAndReentryUsesFreshGeneration() async throws {
        let coordinator = ProtectedVaultWithdrawalReviewCoordinator()
        let started = expectation(description: "Preparation started")
        var release: CheckedContinuation<Void, Never>?
        var publications = 0
        let first = coordinator.submit(selection()) { token in
            await withCheckedContinuation { release = $0; started.fulfill() }
            if coordinator.isCurrent(token) { publications += 1 }
            return true
        }
        await fulfillment(of: [started], timeout: 2)
        let oldToken = coordinator.generation
        coordinator.cancel()
        XCTAssertFalse(coordinator.isCurrent(oldToken))
        XCTAssertFalse(coordinator.isPreparing)
        let reentry = coordinator.submit(selection()) { token in
            if coordinator.isCurrent(token) { publications += 1 }
            return true
        }
        release?.resume()
        await first?.value; await reentry?.value
        XCTAssertEqual(publications, 1)
    }
}

final class ProtectedVaultWithdrawalVerifierTests: XCTestCase {
    private let source = WalletUTXO(txID: String(repeating: "a", count: 64), index: 2,
        amount: 100_000_000, scriptPublicKey: [0], blockDAAScore: 1_000,
        covenantID: String(repeating: "c", count: 64))

    private func summary(address: String = "kaspa:destination", fee: UInt64 = 1_000,
                         amount: UInt64 = 99_999_000, inputIndex: UInt32 = 2,
                         covenant: String? = String(repeating: "c", count: 64),
                         extraOutput: Bool = false) -> PSKTSummary {
        var outputs = [PSKTSummaryOutput(address: address, amountSompi: amount, covenantID: covenant)]
        if extraOutput { outputs.append(.init(address: "kaspa:unexpected", amountSompi: 1)) }
        return PSKTSummary(totalInputSompi: source.amount, totalOutputSompi: amount, feeSompi: fee,
            inputCount: 1, outputCount: outputs.count,
            inputs: [.init(txID: source.txID, index: inputIndex, amountSompi: source.amount, scriptHex: "00", signaturesPresent: 0)],
            outputs: outputs, transactionVersion: 1, lockTime: 0)
    }

    func testExactWithdrawalSupportsBothNetworkDestinations() throws {
        for address in ["kaspa:destination", "kaspatest:destination"] {
            try ProtectedVaultWithdrawalVerifier.verify(summary: summary(address: address), source: source,
                destination: address, feeSompi: 1_000)
        }
    }

    func testChangedDestinationInputAmountFeeOrCovenantCannotPassReview() {
        let altered = [summary(address: "kaspa:attacker"), summary(inputIndex: 3),
            summary(fee: 2_000), summary(amount: 99_998_000), summary(covenant: nil),
            summary(extraOutput: true)]
        for candidate in altered {
            XCTAssertThrowsError(try ProtectedVaultWithdrawalVerifier.verify(summary: candidate,
                source: source, destination: "kaspa:destination", feeSompi: 1_000))
        }
        XCTAssertThrowsError(try ProtectedVaultWithdrawalVerifier.verify(summary: summary(),
            source: source, destination: "kaspa:destination", feeSompi: source.amount))
    }

    func testSecurityDelayRequiresActualNodeMaturityIncludingBoundary() throws {
        for score: UInt64? in [nil, 1_099] {
            XCTAssertThrowsError(try ProtectedVaultWithdrawalVerifier.verify(summary: summary(),
                source: source, destination: "kaspa:destination", feeSompi: 1_000,
                currentDAA: score, delayDAA: 100))
        }
        try ProtectedVaultWithdrawalVerifier.verify(summary: summary(), source: source,
            destination: "kaspa:destination", feeSompi: 1_000, currentDAA: 1_100, delayDAA: 100)
    }

    func testUnsignedReviewCannotBeUsedAsSignatureProof() throws {
        let unsigned = summary()
        try ProtectedVaultWithdrawalVerifier.verify(summary: unsigned, source: source,
            destination: "kaspa:destination", feeSompi: 1_000)
        XCTAssertThrowsError(try SignedProtectedVaultFundingVerifier.verify(unsigned: unsigned, signed: unsigned))
    }
}

final class VaultBroadcastReturnContextTests: XCTestCase {
    private let vaultID = UUID()
    private let ownerID = UUID()

    private func vault(id: UUID? = nil, owner: UUID? = nil,
                       status: ProtectedVault.Status = .pendingWithdrawal,
                       completed: Bool = false, reverted: Bool = false) -> ProtectedVault {
        let txid = String(repeating: "b", count: 64)
        let pending = ProtectedVault.PendingWithdrawal(destinationAddress: "kaspa:destination",
            pendingAddress: "kaspa:pending", transactionID: String(repeating: "a", count: 64),
            completionTransactionID: completed ? txid : nil,
            completionOutcome: completed ? .recovery : nil)
        let receipt = VaultSpendReceipt(sourceOutpoint: String(repeating: "a", count: 64) + ":0",
            transactionID: txid, kind: .pendingRecovery, invalidatedAt: reverted ? .now : nil)
        return .init(id: id ?? vaultID, profileID: owner ?? ownerID, amount: 1,
            approvedAddresses: ["kaspa:approved"], delayDays: 0, delayHours: 0, delayMinutes: 5,
            status: status, pendingWithdrawals: [pending], spendReceipts: [receipt])
    }

    func testRecoveryReturnDoesNotDependOnMutableCompletionHistory() {
        let context = VaultBroadcastReturnContext(vaultID: vaultID, profileID: ownerID, network: "mainnet")
        for completed in [true, false] {
            XCTAssertTrue(context.canReturn(to: vault(completed: completed), selectedProfileID: ownerID, network: "mainnet"))
        }
        // Incomplete local records cannot strand a successfully submitted transaction's review.
        let noHistory = ProtectedVault(id: vaultID, profileID: ownerID, amount: 1,
            approvedAddresses: ["kaspa:approved"], delayDays: 0, delayHours: 0, delayMinutes: 5)
        XCTAssertTrue(context.canReturn(to: noHistory, selectedProfileID: ownerID, network: "mainnet"))
    }

    func testReturnShowsActualStatusWithoutTreatingNavigationAsChainVerification() {
        let context = VaultBroadcastReturnContext(vaultID: vaultID, profileID: ownerID, network: "mainnet")
        for status: ProtectedVault.Status in [.pendingWithdrawal, .active, .spent, .fundingBroadcast] {
            let current = vault(status: status, reverted: true)
            XCTAssertTrue(context.canReturn(to: current, selectedProfileID: ownerID, network: "mainnet"))
            XCTAssertEqual(current.status, status)
            XCTAssertNotNil(current.spendReceipts?.first?.invalidatedAt)
        }
    }

    func testAccountAndNetworkChangesPreventStaleReturnOnBothNetworks() {
        for network in ["mainnet", "testnet-10"] {
            let context = VaultBroadcastReturnContext(vaultID: vaultID, profileID: ownerID, network: network)
            XCTAssertTrue(context.canReturn(to: vault(), selectedProfileID: ownerID, network: network))
            XCTAssertFalse(context.canReturn(to: vault(), selectedProfileID: UUID(), network: network))
            XCTAssertFalse(context.canReturn(to: vault(), selectedProfileID: nil, network: network))
            XCTAssertFalse(context.canReturn(to: vault(), selectedProfileID: ownerID,
                network: network == "mainnet" ? "testnet-10" : "mainnet"))
        }
    }

    func testMissingDifferentOrReassignedVaultCannotBeOpenedFromReceipt() {
        let context = VaultBroadcastReturnContext(vaultID: vaultID, profileID: ownerID, network: "mainnet")
        XCTAssertFalse(context.canReturn(to: nil, selectedProfileID: ownerID, network: "mainnet"))
        XCTAssertFalse(context.canReturn(to: vault(id: UUID()), selectedProfileID: ownerID, network: "mainnet"))
        XCTAssertFalse(context.canReturn(to: vault(owner: UUID()), selectedProfileID: ownerID, network: "mainnet"))
    }
}
