import Testing

/// Serializes tests that mutate the shared ScrollInterceptor singleton.
actor ScrollTestGate {
    static let shared = ScrollTestGate()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

struct ScrollSerializedTrait: SuiteTrait, TestTrait, TestScoping {
    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        await ScrollTestGate.shared.acquire()
        do {
            try await function()
            await ScrollTestGate.shared.release()
        } catch {
            await ScrollTestGate.shared.release()
            throw error
        }
    }
}

extension Trait where Self == ScrollSerializedTrait {
    static var scrollSerialized: Self {
        ScrollSerializedTrait()
    }
}
