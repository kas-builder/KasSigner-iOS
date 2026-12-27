import Foundation

@MainActor private final class VaultGate {
    var calls = 0
    var pending: [CheckedContinuation<[WalletUTXO], Error>?] = []
    func fetch() async throws -> [WalletUTXO] {
        calls += 1
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func reply(_ index: Int, _ value: Int) {
        let continuation = pending[index]; pending[index] = nil
        continuation?.resume(returning: [WalletUTXO(value: value)])
    }
}

@main struct VaultRefreshCoordinationChecks {
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        preconditionFailure("Vault refresh coordination timed out")
    }
    @MainActor static func main() async throws {
        for network in ["mainnet", "testnet-10"] {
            let coordinator = VaultRefreshCoordinator(), gate = VaultGate()
            let context = VaultRefreshCoordinator.Context(network: network, node: ["nodeURL": "ws://fixture-a"])
            let key = VaultRefreshCoordinator.Key.vault(UUID())
            let first = Task { try await coordinator.run(key: key, context: context) { try await gate.fetch() } }
            try await wait { gate.calls == 1 }
            let joined = Task { try await coordinator.run(key: key, context: context) { try await gate.fetch() } }
            await Task.yield()
            first.cancel() // Closing one caller must not cancel shared vault proof.
            gate.reply(0, 1)
            let a = try await first.value, b = try await joined.value
            precondition(a == b && gate.calls == 1)

            let prior = Task { try await coordinator.run(key: key, context: context) { try await gate.fetch() } }
            try await wait { gate.calls == 2 }
            let fresh = Task { try await coordinator.runFresh(key: key, context: context) { try await gate.fetch() } }
            await Task.yield()
            precondition(gate.calls == 2, "Post-broadcast proof raced an older check")
            gate.reply(1, 2)
            _ = try await prior.value
            try await wait { gate.calls == 3 }
            gate.reply(2, 3)
            let proof = try await fresh.value
            precondition(proof == [WalletUTXO(value: 3)])

            let old = Task { try await coordinator.run(key: key, context: context) { try await gate.fetch() } }
            try await wait { gate.calls == 4 }
            let replacementContext = VaultRefreshCoordinator.Context(network: network, node: ["nodeURL": "ws://fixture-b"])
            let replacement = Task { try await coordinator.run(key: key, context: replacementContext) { try await gate.fetch() } }
            try await wait { gate.calls == 5 }
            gate.reply(3, 4)
            do { _ = try await old.value; preconditionFailure("Old node proof was accepted") } catch is CancellationError {}
            let follower = Task { try await coordinator.run(key: key, context: replacementContext) { try await gate.fetch() } }
            await Task.yield()
            gate.reply(4, 5)
            let replaced = try await replacement.value, followed = try await follower.value
            precondition(replaced == followed && gate.calls == 5)
            // A failed account job leaves the coordinator ready to retry.
            let account = VaultRefreshCoordinator.Key.account(UUID())
            do {
                _ = try await coordinator.run(key: account, context: context) { throw URLError(.timedOut) }
                preconditionFailure("Failed vault refresh was reported as success")
            } catch {}
            let retry = try await coordinator.run(key: account, context: context) { [WalletUTXO(value: 6)] }
            precondition(retry == [WalletUTXO(value: 6)])
        }
        print("PASS: vault/account refresh sharing, independent caller cancellation, fresh post-broadcast verification, stale-node replacement and retry on both networks")
    }
}
