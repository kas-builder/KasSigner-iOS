import Foundation

@MainActor private final class Gate {
    var calls = 0
    var pending: [CheckedContinuation<Int, Error>?] = []
    func fetch() async throws -> Int {
        calls += 1
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func reply(_ index: Int, _ value: Int) {
        let continuation = pending[index]; pending[index] = nil; continuation?.resume(returning: value)
    }
    func cleanup() { for index in pending.indices { reply(index, -1) } }
}

@main struct WalletSnapshotQueryChecks {
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 { if condition() { return }; try await Task.sleep(for: .milliseconds(5)) }
        preconditionFailure("Snapshot test timed out")
    }
    @MainActor static func main() async throws {
        let lane = WalletSnapshotQueryCoordinator<String, Int>(), gate = Gate()
        let automatic = Task { try await lane.query(key: "main-account") { try await gate.fetch() } }
        try await wait { gate.calls == 1 }
        let pull = Task { try await lane.query(key: "main-account", manual: true) { try await gate.fetch() } }
        try await wait { gate.calls == 2 }
        let activation = Task { try await lane.query(key: "main-account") { try await gate.fetch() } }
        await Task.yield()
        gate.reply(1, 20)
        let fresh = try await pull.value, joined = try await activation.value
        precondition(fresh.value == 20 && joined.sequence == fresh.sequence && gate.calls == 2)
        gate.reply(0, 10)
        let old = try await automatic.value
        precondition(old.sequence < fresh.sequence) // The service rejects this late snapshot.

        let manual = Task { try await lane.query(key: "main-account", manual: true) { try await gate.fetch() } }
        try await wait { gate.calls == 3 }
        let liveEvent = Task { try await lane.query(key: "main-account", requiresFreshStart: true) { try await gate.fetch() } }
        try await wait { gate.calls == 4 }
        gate.reply(3, 40); let live = try await liveEvent.value
        gate.reply(2, 30); let prior = try await manual.value
        precondition(prior.sequence < live.sequence && live.value == 40)

        let first = Task { try await lane.query(key: "testnet-account", manual: true) { try await gate.fetch() } }
        try await wait { gate.calls == 5 }
        let second = Task { try await lane.query(key: "testnet-account", manual: true) { try await gate.fetch() } }
        await Task.yield(); first.cancel()
        do { _ = try await first.value; preconditionFailure("Canceled waiter succeeded") } catch is CancellationError {}
        gate.reply(4, 50); let shared = try await second.value
        precondition(shared.value == 50 && gate.calls == 5)

        let timeout = Task { try await lane.query(key: "slow", manual: true, timeout: .milliseconds(25)) { try await gate.fetch() } }
        try await wait { gate.calls == 6 }
        do { _ = try await timeout.value; preconditionFailure("Slow query did not time out") }
        catch let error as WalletSnapshotQueryCoordinator<String, Int>.Failure {
            precondition((error.underlying as? URLError)?.code == .timedOut)
        }
        let replacement = Task { try await lane.query(key: "slow", manual: true) { try await gate.fetch() } }
        try await wait { gate.calls == 7 }
        gate.reply(5, 60) // Cancellation-insensitive old transport must not clear the new request.
        gate.reply(6, 70); let current = try await replacement.value
        precondition(current.value == 70)

        let switched = Task { try await lane.query(key: "switched-wallet") { try await gate.fetch() } }
        try await wait { gate.calls == 8 }; lane.cancelAll()
        do { _ = try await switched.value; preconditionFailure("Old context was retained") } catch is CancellationError {}
        gate.cleanup()
        print("PASS: manual fast reads, shared queries, fresh live/post-send reads, late-response ordering, cancellation, timeout and wallet-switch cleanup")
    }
}
