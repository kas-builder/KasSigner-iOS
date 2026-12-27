import Foundation

@MainActor private final class LifecycleGate {
    var calls = 0
    var pending: [CheckedContinuation<Bool, Never>?] = []
    func fetch() async -> Bool {
        calls += 1
        return await withCheckedContinuation { pending.append($0) }
    }
    func reply(_ index: Int, _ value: Bool) {
        let continuation = pending[index]; pending[index] = nil
        continuation?.resume(returning: value)
    }
}

@main struct WalletLifecycleRefreshChecks {
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("Lifecycle check timed out")
    }
    @MainActor static func main() async throws {
        for network in ["mainnet", "testnet-10"] {
            let lane = WalletLifecycleRefreshCoordinator<String>(), gate = LifecycleGate()
            let key = network + "-account-node-addresses-recovery0"
            let launch = Task { await lane.run(key: key, allowRecentReuse: false) { await gate.fetch() } }
            try await wait { gate.calls == 1 }
            let foreground = Task { await lane.run(key: key, allowRecentReuse: false) { await gate.fetch() } }
            await Task.yield()
            gate.reply(0, true)
            let first = await launch.value, joined = await foreground.value
            precondition(first && joined && gate.calls == 1)
            let recent = await lane.run(key: key, allowRecentReuse: true) { preconditionFailure("Repeated brief foreground pass") }
            precondition(recent)
            let stale = await lane.run(key: key, allowRecentReuse: true, now: Date().addingTimeInterval(60)) { false }
            precondition(!stale)
            var retried = false
            let retry = await lane.run(key: key, allowRecentReuse: true) { retried = true; return true }
            precondition(retry && retried) // Failure must never seed the reuse window.

            let recoveryKey = key + "-recovery1"
            let reconnect = Task { await lane.run(key: recoveryKey, allowRecentReuse: false) { await gate.fetch() } }
            try await wait { gate.calls == 2 }
            let resume = Task { await lane.run(key: recoveryKey, allowRecentReuse: false) { await gate.fetch() } }
            await Task.yield()
            gate.reply(1, true)
            let recovered = await reconnect.value, resumed = await resume.value
            precondition(recovered && resumed && gate.calls == 2)
            let lateResume = await lane.run(key: recoveryKey, allowRecentReuse: true) {
                preconditionFailure("A completed recovery was repeated by a late foreground trigger")
            }
            precondition(lateResume)

            let old = Task { await lane.run(key: key + "-old-wallet", allowRecentReuse: false) { await gate.fetch() } }
            try await wait { gate.calls == 3 }
            let replacement = Task { await lane.run(key: key + "-new-wallet", allowRecentReuse: false) { await gate.fetch() } }
            try await wait { gate.calls == 4 }
            gate.reply(2, true)
            let obsolete = await old.value
            precondition(!obsolete)
            let follower = Task { await lane.run(key: key + "-new-wallet", allowRecentReuse: false) { await gate.fetch() } }
            await Task.yield()
            gate.reply(3, true)
            let replaced = await replacement.value, followed = await follower.value
            precondition(replaced && followed && gate.calls == 4)

            let background = Task { await lane.run(key: key, allowRecentReuse: false) { await gate.fetch() } }
            try await wait { gate.calls == 5 }
            lane.cancel()
            gate.reply(4, true)
            let canceled = await background.value
            precondition(!canceled)
        }
        print("PASS: launch/foreground/reconnect sharing, brief-return reuse, stale/failure retries, context replacement and background cancellation on both networks")
    }
}
