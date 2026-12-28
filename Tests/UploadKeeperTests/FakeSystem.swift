import Foundation
import os
@testable import UploadKeeper

/// Stands in for iOS. It outlives each queue, the way background uploads outlive the app.
final class FakeSystem: Sendable {
    struct Started: Sendable {
        let token: AttemptToken
        /// Empty for resumed attempts.
        let request: URLRequest
        let resumeData: Data?
        let session: Upload.Session
        let notBefore: Date?
    }
    struct State {
        var running: Set<AttemptToken> = []
        var started: [Started] = []
        var cancelled: [AttemptToken] = []
        var app: FakeTransport?
        var undelivered: [TransportEvent] = []
        /// What `suspend` returns: set it to act like a server that can continue uploads.
        var resumeData: Data?
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    var started: [Started] { state.withLock { $0.started } }
    var running: Set<AttemptToken> { state.withLock { $0.running } }
    var cancelled: [AttemptToken] { state.withLock { $0.cancelled } }

    /// Ends the current app process: it gets no more events and can start nothing.
    func killApp() { state.withLock { $0.app = nil } }
    func loseTasks() { state.withLock { $0.running = [] } }

    func send(_ event: TransportEvent) {
        state.withLock { state in
            if case .finished(let token, _) = event { state.running.remove(token) }
            if let app = state.app { app.continuation.yield(event) } else { state.undelivered.append(event) }
        }
    }

    func respond(_ token: AttemptToken, _ status: Int, headers: [String: String] = [:], body: String = "") {
        send(.finished(token, .response(UploadResponse(statusCode: status, headers: headers, body: Data(body.utf8)))))
    }
}

final class FakeTransport: UploadTransport {
    let events: AsyncStream<TransportEvent>
    let continuation: AsyncStream<TransportEvent>.Continuation
    let system: FakeSystem

    init(_ system: FakeSystem) {
        self.system = system
        (events, continuation) = AsyncStream.makeStream()
    }

    /// Connects, but leaves stored results waiting until `deliverStored()`.
    func activate() { system.state.withLock { $0.app = self } }

    func deliverStored() {
        system.state.withLock { state in
            state.undelivered.forEach { continuation.yield($0) }
            state.undelivered = []
        }
        continuation.yield(.backgroundEventsDelivered)
    }

    func activeTasks() async -> Set<AttemptToken> { system.running }

    func suspend(_ token: AttemptToken) async -> Data? {
        // The real session reports the cancellation too.
        system.send(.finished(token, .error(code: .cancelled, message: "cancelled", isForceQuit: false)))
        try? await Task.sleep(nanoseconds: 20_000_000)
        return system.state.withLock { $0.resumeData }
    }

    func start(_ work: UploadWork, size: Int64, token: AttemptToken, in session: Upload.Session, notBefore: Date?) {
        var request = URLRequest(url: URL(string: "about:blank")!), resumeData: Data?
        switch work {
        case .send(let value, _): request = value
        case .resume(let data): resumeData = data
        }
        let attempt = FakeSystem.Started(
            token: token, request: request, resumeData: resumeData, session: session, notBefore: notBefore)
        system.state.withLock { state in
            guard state.app === self else { return }
            state.running.insert(token)
            state.started.append(attempt)
        }
    }

    func cancel(_ token: AttemptToken) async {
        system.state.withLock { state in
            state.running.remove(token)
            state.cancelled.append(token)
        }
    }
}

/// One app install: a folder and a system that survive relaunches.
final class Harness: Sendable {
    let system = FakeSystem()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("uk-\(UUID().uuidString)")
    let target = UploadRequest(url: URL(string: "https://example.com/files/1")!, headers: ["X-Test": "yes"])

    deinit { try? FileManager.default.removeItem(at: root) }

    func launchApp(
        grace: TimeInterval = 0.05, maxAttempts: Int = 3, fast: Bool = false, prepare: UploadQueue.Prepare? = nil
    ) -> (UploadQueue, FakeTransport) {
        var configuration = UploadQueue.Configuration(identifier: "test")
        configuration.directory = root.appendingPathComponent("queue")
        configuration.recoveryGracePeriod = grace
        configuration.uploadsFasterWhileOpen = fast
        configuration.retryPolicy = RetryPolicy(maxAttempts: maxAttempts, baseDelay: 0.02, jitter: 0)
        let transport = FakeTransport(system)
        return (UploadQueue(configuration: configuration, prepare: prepare, transport: transport), transport)
    }

    func makeFile(_ text: String = "hello") throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: file)
        return file
    }

    func payloads() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("queue/payloads").path)) ?? []
    }
}

struct TimedOut: Error {}

/// Polls until the condition holds, or throws after three seconds.
func eventually(_ condition: () async throws -> Bool) async throws {
    for _ in 0..<300 {
        if try await condition() { return }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    throw TimedOut()
}

func settle() async throws { try await Task.sleep(nanoseconds: 150_000_000) }

extension UploadQueue {
    func upload(_ id: UUID) -> Upload? { uploads.first { $0.id == id } }
}
