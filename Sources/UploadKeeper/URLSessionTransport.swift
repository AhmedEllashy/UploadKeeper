import Foundation
import os

/// Runs uploads in a background `URLSession`, which keeps going outside the app's process, and
/// optionally in a normal one while the app is open.
final class URLSessionTransport: NSObject, UploadTransport {
    let events: AsyncStream<TransportEvent>
    private let continuation: AsyncStream<TransportEvent>.Continuation
    private let configuration: UploadQueue.Configuration

    private struct State {
        var sessions: [Upload.Session: URLSession] = [:]
        var bodies: [AttemptToken: Data] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let maxBodySize = 1_000_000

    init(configuration: UploadQueue.Configuration) {
        self.configuration = configuration
        (events, continuation) = AsyncStream.makeStream()
    }

    func activate() { _ = session(.background) }

    private func session(_ kind: Upload.Session) -> URLSession {
        state.withLock { state in
            if let session = state.sessions[kind] { return session }
            let settings: URLSessionConfiguration
            switch kind {
            case .background:
                settings = .background(withIdentifier: configuration.identifier)
                settings.isDiscretionary = configuration.isDiscretionary
                settings.sharedContainerIdentifier = configuration.sharedContainerIdentifier
                settings.sessionSendsLaunchEvents = true
            case .foreground:
                settings = .default
                settings.waitsForConnectivity = true
            }
            settings.allowsCellularAccess = configuration.allowsCellularAccess
            settings.urlCache = nil
            let delegateQueue = OperationQueue()
            delegateQueue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: settings, delegate: self, delegateQueue: delegateQueue)
            state.sessions[kind] = session
            return session
        }
    }

    func activeTasks() async -> Set<AttemptToken> {
        Set(await allTasks().compactMap { AttemptToken($0.taskDescription) })
    }

    private func allTasks() async -> [URLSessionTask] {
        var tasks: [URLSessionTask] = []
        for session in state.withLock({ Array($0.sessions.values) }) { tasks += await session.allTasks }
        return tasks
    }

    func start(_ work: UploadWork, size: Int64, token: AttemptToken, in kind: Upload.Session, notBefore: Date?) {
        let task: URLSessionUploadTask
        switch work {
        case .send(let request, let file):
            task = session(kind).uploadTask(with: request, fromFile: file)
        case .resume(let data):
            guard #available(iOS 17, macOS 14, *) else {
                // Only reachable if the data was saved by a newer system. The retry starts from zero.
                continuation.yield(.finished(token, .error(
                    code: nil, message: "This system cannot resume uploads.", isForceQuit: false)))
                return
            }
            task = session(kind).uploadTask(withResumeData: data)
        }
        task.taskDescription = token.description
        task.earliestBeginDate = notBefore
        task.countOfBytesClientExpectsToSend = size
        task.resume()
    }

    func cancel(_ token: AttemptToken) async {
        for task in await allTasks() where task.taskDescription == token.description { task.cancel() }
    }

    func suspend(_ token: AttemptToken) async -> Data? {
        for task in await allTasks() where task.taskDescription == token.description {
            if #available(iOS 17, macOS 14, *), let upload = task as? URLSessionUploadTask {
                return await upload.cancelByProducingResumeData()
            }
            task.cancel()
        }
        return nil
    }
}

extension URLSessionTransport: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64, totalBytesExpectedToSend: Int64
    ) {
        guard let token = AttemptToken(task.taskDescription) else { return }
        continuation.yield(.progress(token, bytesSent: totalBytesSent))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let token = AttemptToken(dataTask.taskDescription) else { return }
        state.withLock { state in
            let room = Self.maxBodySize - (state.bodies[token]?.count ?? 0)
            if room > 0 { state.bodies[token, default: Data()].append(data.prefix(room)) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let token = AttemptToken(task.taskDescription) else { return }
        let body = state.withLock { $0.bodies.removeValue(forKey: token) } ?? Data()
        continuation.yield(.finished(token, Self.outcome(of: task, error: error, body: body)))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        continuation.yield(.backgroundEventsDelivered)
    }

    private static func outcome(of task: URLSessionTask, error: (any Error)?, body: Data) -> TransportOutcome {
        if let error {
            let urlError = error as? URLError
            var resumeData: Data?
            if #available(iOS 17, macOS 14, *) { resumeData = urlError?.uploadTaskResumeData }
            return .error(
                code: urlError?.code,
                message: error.localizedDescription,
                isForceQuit: urlError?.backgroundTaskCancelledReason == .userForceQuitApplication,
                resumeData: resumeData)
        }
        guard let http = task.response as? HTTPURLResponse else {
            return .error(code: .badServerResponse, message: "The server sent no HTTP response.", isForceQuit: false)
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields { headers["\(name)"] = "\(value)" }
        return .response(UploadResponse(statusCode: http.statusCode, headers: headers, body: body))
    }
}
