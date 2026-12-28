import Foundation
import os

/// Uploads files in the background and finishes them even if the app is suspended or killed.
///
/// Create one queue per identifier, early in every launch, and call `start()`.
///
/// Delivery is *at least once*. If the connection drops after the server got the file but before
/// the app heard back, the file is sent again. Every attempt carries the same `Idempotency-Key`
/// header so the server can spot the repeat.
public actor UploadQueue {
    public struct Configuration: Sendable {
        /// Must stay the same between launches. Used to reconnect to uploads already in progress.
        public var identifier: String
        /// Where the queue is saved. Defaults to Application Support.
        public var directory: URL?
        public var retryPolicy = RetryPolicy()
        public var allowsCellularAccess = true
        /// Lets iOS wait for good conditions, such as Wi-Fi and power. Slower, but kinder to battery.
        public var isDiscretionary = false
        /// Uses a normal session while the app is open, then moves unfinished uploads to the
        /// background when the user leaves. iOS only.
        ///
        /// The catch: if the app *crashes* while open, those uploads stop until its next launch.
        /// Create the queue at launch, or this starts working only after the app is next reopened.
        public var uploadsFasterWhileOpen = false
        /// The App Group to use when uploading from an app extension.
        public var sharedContainerIdentifier: String?
        /// The header carrying the upload's ID, or `nil` to leave it out.
        public var idempotencyHeader: String? = "Idempotency-Key"
        /// After a relaunch, how long to wait for iOS to report a result before sending a file again.
        public var recoveryGracePeriod: TimeInterval = 5

        public init(identifier: String) { self.identifier = identifier }
    }

    /// Changes a request just before each attempt, for example to add a fresh token or swap in a
    /// new presigned URL. Errors are retried later, except `PermanentUploadError`.
    public typealias Prepare = @Sendable (URLRequest, Upload) async throws -> URLRequest

    private let configuration: Configuration
    private let policy: RetryPolicy
    private let prepare: Prepare?
    private let transport: any UploadTransport
    nonisolated let activity = AppActivity()
    private let logger = Logger(subsystem: "UploadKeeper", category: "queue")

    private var store: UploadStore?
    private var records: [UUID: Upload] = [:]
    private var startTask: Task<Void, any Error>?
    private var eventLoop: Task<Void, Never>?

    /// Uploads iOS should be running but did not list after a relaunch, with their attempt number.
    /// Their result may still be on its way, so they are not sent again immediately.
    private var missing: [UUID: Int] = [:]
    private var localFailures: [UUID: Int] = [:]
    /// Requests of uploads running in the app, reused when they move to the background.
    private var openRequests: [UUID: URLRequest] = [:]
    /// Attempts being stopped so they can move. Their cancellation is not a failure.
    private var moving: [UUID: Int] = [:]

    private var observers: [UUID: AsyncStream<[Upload]>.Continuation] = [:]
    private var backgroundWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var unclaimedDelivery: Date?

    public init(configuration: Configuration, prepare: Prepare? = nil) {
        self.init(configuration: configuration, prepare: prepare,
                  transport: URLSessionTransport(configuration: configuration))
        if configuration.uploadsFasterWhileOpen { activity.observe() }
    }

    init(configuration: Configuration, prepare: Prepare?, transport: any UploadTransport) {
        self.configuration = configuration
        self.prepare = prepare
        self.transport = transport
        var policy = configuration.retryPolicy
        // With `prepare`, an expired token or link can be replaced, so these are worth a retry.
        if prepare != nil { policy.retryableStatusCodes.formUnion([401, 403]) }
        self.policy = policy
        activity.onBackground { [weak self] in await self?.moveToBackground() }
    }

    deinit {
        eventLoop?.cancel()
        observers.values.forEach { $0.finish() }
    }

    // MARK: - Public API

    /// Loads the saved queue and reconnects to uploads iOS kept running. Safe to call repeatedly.
    public func start() async throws {
        if let startTask { return try await startTask.value }
        let task = Task { try await self.restore() }
        startTask = task
        do {
            try await task.value
        } catch {
            startTask = nil
            throw error
        }
    }

    /// Every upload the queue knows about, oldest first.
    public var uploads: [Upload] {
        records.values.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    /// The whole queue now, and again after every change. Slow readers skip to the latest.
    public func changes() -> AsyncStream<[Upload]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [Upload].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        continuation.yield(uploads)
        return stream
    }

    /// Copies a file into the queue, saves it, and hands it to iOS.
    ///
    /// Once this returns, the original can be deleted and the app can be killed.
    @discardableResult
    public func enqueue(
        fileAt file: URL, to request: UploadRequest, metadata: [String: String] = [:]
    ) async throws -> Upload {
        guard ["http", "https"].contains(request.url.scheme?.lowercased()) else {
            throw UploadQueueError.unsupportedURL(request.url)
        }
        try await start()
        let store = try openStore()
        let id = UUID()
        let upload: Upload
        do {
            // Off the actor, so building a large form does not hold up other uploads.
            let size = try await Task.detached {
                try store.importPayload(from: file, form: request.form, id: id)
            }.value
            upload = Upload(id: id, request: request, metadata: metadata, createdAt: Date(), totalBytes: size)
            try store.save(upload)
        } catch {
            store.deletePayload(id)
            throw error
        }
        records[id] = upload
        publish()
        await launch(id)
        return records[id] ?? upload
    }

    /// Stops an upload and deletes the queue's copy of the file.
    public func cancel(_ id: UUID) async throws {
        try await start()
        guard var upload = records[id] else { throw UploadQueueError.unknownUpload(id) }
        guard upload.status.isActive else { return }
        upload.status = .cancelled
        upload.nextAttemptAt = nil
        try openStore().save(upload)
        update(upload)
        store?.deletePayload(id)
        await transport.cancel(upload.token)
    }

    /// Tries a failed upload again, with a full set of attempts.
    public func retry(_ id: UUID) async throws {
        try await start()
        guard var upload = records[id] else { throw UploadQueueError.unknownUpload(id) }
        guard upload.status == .failed else { throw UploadQueueError.notFailed(id) }
        upload.status = .pending
        upload.failureCount = 0
        upload.bytesSent = 0
        upload.nextAttemptAt = nil
        try openStore().save(upload)
        update(upload)
        await launch(id)
    }

    /// Forgets an upload, cancelling it first if needed.
    public func remove(_ id: UUID) async throws {
        try await cancel(id)
        guard records[id] != nil else { return }
        try openStore().delete(id)
        records[id] = nil
        localFailures[id] = nil
        publish()
    }

    /// Call this when iOS wakes the app for this session. Returns once every result is saved.
    ///
    ///     .backgroundTask(.urlSession("my-uploads")) { await queue.processBackgroundEvents() }
    public func processBackgroundEvents() async {
        do { try await start() } catch {
            logger.error("Could not restore the queue: \(error.localizedDescription, privacy: .public)")
            return
        }
        // The results may all have been handled before this call.
        if let delivered = unclaimedDelivery, Date().timeIntervalSince(delivered) < 10 {
            unclaimedDelivery = nil
            return
        }
        let id = UUID()
        // iOS allows roughly 30 seconds. Never hold on longer if the final event does not come.
        let timeout = Task {
            try await Task.sleep(nanoseconds: 20_000_000_000)
            self.resumeWaiter(id)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { backgroundWaiters[id] = continuation }
            }
        } onCancel: {
            Task { await self.resumeWaiter(id) }
        }
        timeout.cancel()
    }

    // MARK: - Restoring after a launch

    private func openStore() throws -> UploadStore {
        if let store { return store }
        let root = try configuration.directory ?? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("UploadKeeper", isDirectory: true)
            .appendingPathComponent(configuration.identifier, isDirectory: true)
        let store = try UploadStore(root: root)
        self.store = store
        return store
    }

    private func restore() async throws {
        records = try openStore().load()
        for id in records.keys { records[id]?.bytesSent = 0 }
        publish()

        let events = transport.events
        eventLoop = Task { [weak self] in
            for await event in events { await self?.handle(event) }
        }
        transport.activate()
        let running = await transport.activeTasks()

        for token in running {
            guard let upload = records[token.uploadID], upload.status.isActive, upload.attempt == token.attempt else {
                await transport.cancel(token)
                continue
            }
        }
        for upload in uploads where upload.status.isActive {
            if upload.status == .pending {
                launchLater(upload.id, at: upload.nextAttemptAt)
            } else if running.contains(upload.token) {
                continue
            } else if upload.session == .foreground {
                // It ran inside the old process, so no result can still be on its way.
                Task { [weak self] in await self?.launch(upload.id) }
            } else {
                missing[upload.id] = upload.attempt
            }
        }
        guard !missing.isEmpty else { return }
        let grace = configuration.recoveryGracePeriod
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, grace) * 1_000_000_000))
            await self?.recoverMissing()
        }
    }

    /// Sends uploads again when iOS has lost track of them.
    private func recoverMissing() async {
        let lost = missing
        missing = [:]
        for (id, attempt) in lost {
            guard let upload = records[id], upload.status.isActive, upload.attempt == attempt else { continue }
            logger.notice("Sending \(id.uuidString, privacy: .public) again: iOS no longer has attempt \(attempt)")
            await launch(id)
        }
    }

    // MARK: - Attempts

    private func launch(_ id: UUID, notBefore: Date? = nil, reusing request: URLRequest? = nil) async {
        guard let before = records[id], before.status.isActive else { return }
        let resumeData = store?.resumeData(id)
        let result: Result<URLRequest?, any Error>
        if resumeData != nil {
            result = .success(nil) // iOS continues with the original request.
        } else if let request {
            result = .success(request)
        } else {
            result = await makeRequest(for: before)
        }

        // `prepare` may take a while. Stop if the upload was cancelled or launched meanwhile.
        guard var upload = records[id], upload.status.isActive, upload.attempt == before.attempt else { return }

        let request: URLRequest?
        switch result {
        case .success(let prepared):
            request = prepared
        case .failure(let error as PermanentUploadError):
            return fail(upload, UploadFailure(kind: .preparation, message: error.reason))
        case .failure(let error):
            upload.lastFailure = UploadFailure(kind: .preparation, message: error.localizedDescription)
            return postpone(upload)
        }
        guard let store, store.hasPayload(id) else {
            return fail(upload, UploadFailure(kind: .missingFile, message: "The queued file is missing."))
        }

        let work: UploadWork
        if let request {
            work = .send(request, file: store.payloadURL(id))
        } else if let resumeData {
            work = .resume(resumeData)
        } else { return }

        upload.attempt += 1
        upload.isResumed = resumeData != nil
        if !upload.isResumed { upload.bytesSent = 0 }
        // Delayed attempts always go to iOS, which can start them while the app is suspended.
        let isFast = configuration.uploadsFasterWhileOpen && activity.isOpen && notBefore == nil
        upload.session = isFast ? .foreground : .background
        upload.nextAttemptAt = notBefore
        upload.status = notBefore == nil ? .uploading : .waitingToRetry
        do {
            // Save first. If the app dies before the next line, the next launch sees an attempt that
            // iOS does not know about and sends it again.
            try store.save(upload)
        } catch {
            logger.error("Could not save the queue: \(error.localizedDescription, privacy: .public)")
            return postpone(before)
        }
        localFailures[id] = nil
        openRequests[id] = isFast ? request : nil
        update(upload)
        transport.start(work, size: upload.totalBytes, token: upload.token, in: upload.session, notBefore: notBefore)
    }

    /// Runs when the user leaves the app, before iOS suspends it.
    private func moveToBackground() async {
        let open = uploads.filter { $0.session == .foreground && $0.status == .uploading }
        await withTaskGroup(of: Void.self) { group in
            for upload in open { group.addTask { await self.moveToBackground(upload) } }
        }
    }

    private func moveToBackground(_ upload: Upload) async {
        let id = upload.id
        guard !activity.isOpen, records[id]?.token == upload.token, moving[id] == nil else { return }
        moving[id] = upload.attempt
        defer { moving[id] = nil }
        let resumeData = await transport.suspend(upload.token)
        // It may have finished or been cancelled in the meantime.
        guard let current = records[id], current.status.isActive, current.token == upload.token else { return }
        store?.setResumeData(resumeData, id)
        await launch(id, reusing: openRequests[id])
    }

    private func makeRequest(for upload: Upload) async -> Result<URLRequest?, any Error> {
        var request = URLRequest(url: upload.request.url)
        request.httpMethod = upload.request.method
        for (name, value) in upload.request.headers { request.setValue(value, forHTTPHeaderField: name) }
        if let header = configuration.idempotencyHeader {
            request.setValue(upload.id.uuidString, forHTTPHeaderField: header)
        }
        do {
            if let prepare { request = try await prepare(request, upload) }
            guard ["http", "https"].contains(request.url?.scheme?.lowercased()) else {
                throw PermanentUploadError("Only http and https URLs can be uploaded to.")
            }
            // The body always comes from the file. iOS rejects a request that has both.
            request.httpBody = nil
            // The boundary has to match the one already written into the file.
            if let form = upload.request.form {
                request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
            }
            return .success(request)
        } catch {
            return .failure(error)
        }
    }

    /// Waits in the app, because there is no request to hand to iOS yet. These failures (offline
    /// token refresh, full disk) do not use up attempts.
    private func postpone(_ upload: Upload) {
        var upload = upload
        let count = localFailures[upload.id, default: 0] + 1
        localFailures[upload.id] = count
        let date = Date().addingTimeInterval(policy.delay(afterFailure: count))
        upload.status = .pending
        upload.nextAttemptAt = date
        save(upload)
        launchLater(upload.id, at: date)
    }

    private func launchLater(_ id: UUID, at date: Date?) {
        let attempt = records[id]?.attempt
        Task { [weak self] in
            if let wait = date?.timeIntervalSinceNow, wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
            await self?.launchIfPending(id, attempt: attempt)
        }
    }

    private func launchIfPending(_ id: UUID, attempt: Int?) async {
        guard let upload = records[id], upload.status == .pending, upload.attempt == attempt else { return }
        await launch(id)
    }

    // MARK: - Results

    private func handle(_ event: TransportEvent) async {
        switch event {
        case .progress(let token, let bytesSent):
            guard var upload = records[token.uploadID], upload.status.isActive,
                  upload.attempt == token.attempt else { return }
            missing[upload.id] = nil
            upload.status = .uploading
            upload.nextAttemptAt = nil
            upload.bytesSent = bytesSent
            update(upload) // Not saved: progress changes too often and is only for display.

        case .finished(let token, let outcome):
            await finish(token, outcome)

        case .backgroundEventsDelivered:
            // Nothing more is coming, so there is no need to wait out the grace period.
            await recoverMissing()
            if backgroundWaiters.isEmpty {
                unclaimedDelivery = Date()
            } else {
                for id in Array(backgroundWaiters.keys) { resumeWaiter(id) }
            }
        }
    }

    private func finish(_ token: AttemptToken, _ outcome: TransportOutcome) async {
        guard var upload = records[token.uploadID], upload.status.isActive else { return }

        // A success counts even from an older attempt: the server has the file.
        if case .response(let response) = outcome, (200..<300).contains(response.statusCode) {
            let current = upload.token
            missing[upload.id] = nil
            upload.status = .completed
            upload.bytesSent = upload.totalBytes
            upload.nextAttemptAt = nil
            upload.lastFailure = nil
            upload.response = response
            if save(upload) { store?.deletePayload(upload.id) }
            if current != token { await transport.cancel(current) }
            return
        }

        guard token.attempt == upload.attempt, moving[upload.id] != token.attempt else { return }
        missing[upload.id] = nil

        let failure: UploadFailure
        var canRetry: Bool
        var resumeData: Data?
        var retryAfter: TimeInterval?
        switch outcome {
        case .response(let response):
            failure = UploadFailure(kind: .server, message: "The server answered \(response.statusCode).",
                                    statusCode: response.statusCode)
            canRetry = policy.retryableStatusCodes.contains(response.statusCode)
            retryAfter = RetryPolicy.retryAfter(response.header("Retry-After"))
            upload.response = response
        case .error(let code, let message, let isForceQuit, let data):
            resumeData = data
            failure = UploadFailure(
                kind: .transport, message: isForceQuit ? "Stopped because the app was force-quit." : message)
            if isForceQuit {
                // The user closed the app. That says nothing about the file, so start over at once.
                upload.lastFailure = failure
                save(upload)
                store?.setResumeData(resumeData, upload.id)
                return await launch(upload.id)
            }
            canRetry = code.map { !RetryPolicy.permanentErrorCodes.contains($0) } ?? true
        }

        // Without new resume data the next attempt starts from zero. That is always worth a try if this
        // one was resumed: the server may simply have forgotten the first part.
        store?.setResumeData(resumeData, upload.id)
        if upload.isResumed { canRetry = true }

        upload.failureCount += 1
        upload.lastFailure = failure
        guard canRetry, upload.failureCount < policy.maxAttempts else { return fail(upload, failure) }
        save(upload)
        let delay = policy.delay(afterFailure: upload.failureCount, retryAfter: retryAfter)
        await launch(upload.id, notBefore: Date().addingTimeInterval(delay))
    }

    /// Keeps the file, so `retry(_:)` still works.
    private func fail(_ upload: Upload, _ failure: UploadFailure) {
        var upload = upload
        upload.status = .failed
        upload.lastFailure = failure
        upload.nextAttemptAt = nil
        save(upload)
    }

    // MARK: - Helpers

    @discardableResult
    private func save(_ upload: Upload) -> Bool {
        update(upload)
        do {
            try openStore().save(upload)
            return true
        } catch {
            logger.error("Could not save the queue: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func update(_ upload: Upload) {
        records[upload.id] = upload
        if !upload.status.isActive { openRequests[upload.id] = nil }
        publish()
    }

    private func publish() {
        guard !observers.isEmpty else { return }
        let snapshot = uploads
        observers.values.forEach { $0.yield(snapshot) }
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }
    private func resumeWaiter(_ id: UUID) { backgroundWaiters.removeValue(forKey: id)?.resume() }
}
