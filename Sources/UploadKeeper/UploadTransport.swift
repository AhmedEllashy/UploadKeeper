import Foundation

/// Names one attempt of one upload. Stored on the system task so it can be matched after a relaunch.
struct AttemptToken: Hashable, Sendable, CustomStringConvertible {
    let uploadID: UUID
    let attempt: Int

    init(uploadID: UUID, attempt: Int) {
        self.uploadID = uploadID
        self.attempt = attempt
    }

    init?(_ description: String?) {
        guard let parts = description?.split(separator: "#"), parts.count == 2,
              let id = UUID(uuidString: String(parts[0])), let attempt = Int(parts[1]) else { return nil }
        self.init(uploadID: id, attempt: attempt)
    }

    var description: String { "\(uploadID.uuidString)#\(attempt)" }
}

enum TransportOutcome: Sendable {
    case response(UploadResponse)
    /// `isForceQuit` is true when iOS cancelled the task because the user swiped the app away.
    /// `resumeData` is present when the server can continue from where it stopped.
    case error(code: URLError.Code?, message: String, isForceQuit: Bool, resumeData: Data? = nil)
}

enum UploadWork: Sendable {
    case send(URLRequest, file: URL)
    case resume(Data)
}

enum TransportEvent: Sendable {
    case progress(AttemptToken, bytesSent: Int64)
    case finished(AttemptToken, TransportOutcome)
    /// Everything that happened while the app was suspended has now been reported.
    case backgroundEventsDelivered
}

/// The part of the queue that talks to the system. Tests replace it with a fake.
protocol UploadTransport: Sendable {
    var events: AsyncStream<TransportEvent> { get }
    /// Connects to the system's session. Events can arrive as soon as this is called.
    func activate()
    func activeTasks() async -> Set<AttemptToken>
    func start(_ work: UploadWork, size: Int64, token: AttemptToken, in session: Upload.Session, notBefore: Date?)
    /// Stops an attempt and returns what is needed to continue it, if the server allows that.
    func suspend(_ token: AttemptToken) async -> Data?
    func cancel(_ token: AttemptToken) async
}
