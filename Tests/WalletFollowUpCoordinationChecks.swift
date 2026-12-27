import Foundation

@MainActor private final class FollowUpGate {
    var batches: [Set<Int>] = []
    var pending: [CheckedContinuation<Void, Never>?] = []
    func run(_ work: Set<Int>) async {
        batches.append(work)
        await withCheckedContinuation { pending.append($0) }
    }
    func release(_ index: Int) {
        let continuation = pending[index]; pending[index] = nil
        continuation?.resume()
    }
}

@main struct WalletFollowUpCoordinationChecks {
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<400 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        preconditionFailure("Follow-up coordination timed out")
    }
    @MainActor static func main() async throws {
        for network in ["mainnet", "testnet-10"] {
            let coordinator = WalletFollowUpCoordinator<String, Set<Int>>()
            let gate = FollowUpGate()
            func enqueue(_ key: String, _ work: Set<Int>) {
                coordinator.enqueue(key: key, work: work, merge: { $0.formUnion($1) }) { await gate.run($0) }
            }
            enqueue(network + "-account", [1])
            try await wait { gate.batches.count == 1 }
            for event in 2...100 { enqueue(network + "-account", [event]) }
            await Task.yield()
            precondition(gate.batches.count == 1, "Slow follow-up spawned parallel work for every event")
            gate.release(0)
            try await wait { gate.batches.count == 2 }
            precondition(gate.batches[1] == Set(2...100), "Merged events dropped work")
            enqueue(network + "-replacement", [200])
            try await wait { gate.batches.count == 3 }
            gate.release(1) // Canceled old work must not clear the replacement.
            enqueue(network + "-replacement", [201])
            enqueue(network + "-replacement", [202])
            gate.release(2)
            try await wait { gate.batches.count == 4 }
            precondition(gate.batches[3] == [201, 202])
            enqueue(network + "-replacement", [203])
            coordinator.cancel()
            gate.release(3)
            try await Task.sleep(for: .milliseconds(30))
            precondition(gate.batches.count == 4, "Background cancellation retained a pending job")
            enqueue(network + "-replacement", [204])
            try await wait { gate.batches.count == 5 }
            precondition(gate.batches[4] == [204], "Canceled work replayed on resume")
            gate.release(4)
        }
        print("PASS: bounded follow-up merging, no dropped events, context replacement, late cancellation safety and clean background/resume on both networks")
    }
}
