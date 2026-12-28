import Foundation
import os
import Testing
@testable import UploadKeeper

@Suite struct Basics {
    @Test func uploadsAndKeepsTheResponse() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let source = try app.makeFile("hello")
        let upload = try await queue.enqueue(fileAt: source, to: app.target, metadata: ["photo": "42"])
        try FileManager.default.removeItem(at: source)

        let started = try #require(app.system.started.first)
        #expect(started.request.httpMethod == "PUT")
        #expect(started.request.value(forHTTPHeaderField: "X-Test") == "yes")
        #expect(started.request.value(forHTTPHeaderField: "Idempotency-Key") == upload.id.uuidString)
        #expect(app.payloads() == [upload.id.uuidString])

        app.system.send(.progress(started.token, bytesSent: 2))
        try await eventually { await queue.upload(upload.id)?.fractionCompleted == 0.4 }

        app.system.respond(started.token, 201, body: "file-9")
        try await eventually { await queue.upload(upload.id)?.status == .completed }
        let done = try #require(await queue.upload(upload.id))
        #expect(done.response?.body == Data("file-9".utf8))
        #expect(done.metadata == ["photo": "42"])
        #expect(app.payloads().isEmpty)
    }

    @Test func rejectsFilesAndURLsItCannotUpload() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let ftp = URL(string: "ftp://example.com/x")!
        await #expect(throws: UploadQueueError.unsupportedURL(ftp)) {
            try await queue.enqueue(fileAt: app.makeFile(), to: UploadRequest(url: ftp))
        }
        await #expect(throws: (any Error).self) {
            try await queue.enqueue(fileAt: app.root.appendingPathComponent("nope"), to: app.target)
        }
        #expect(await queue.uploads.isEmpty)
        #expect(app.payloads().isEmpty)
    }

    @Test func cancelStopsTheTaskAndIgnoresLateResults() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        try await queue.cancel(upload.id)
        app.system.send(.finished(upload.token, .error(code: .cancelled, message: "cancelled", isForceQuit: false)))
        try await settle()
        #expect(await queue.upload(upload.id)?.status == .cancelled)
        #expect(app.system.cancelled == [upload.token])
        #expect(app.system.started.count == 1)
        #expect(app.payloads().isEmpty)
        try await queue.remove(upload.id)
        #expect(await queue.uploads.isEmpty)
    }

    @Test func changesStreamReportsCompletion() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        let changes = await queue.changes()
        app.system.respond(upload.token, 200)
        for await uploads in changes where uploads.first?.status == .completed { return }
        Issue.record("The stream ended before the upload completed")
    }
}

@Suite struct Retrying {
    @Test func serverErrorIsRetriedByTheSystemWithTheSameKey() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.respond(upload.token, 503, headers: ["retry-after": "60"])
        try await eventually { app.system.started.count == 2 }
        let retry = app.system.started[1]
        #expect(try #require(retry.notBefore).timeIntervalSinceNow > 55)
        #expect(retry.request.value(forHTTPHeaderField: "Idempotency-Key") == upload.id.uuidString)
        #expect(await queue.upload(upload.id)?.status == .waitingToRetry)
        app.system.respond(retry.token, 200)
        try await eventually { await queue.upload(upload.id)?.status == .completed }
    }

    @Test func givesUpAfterTheLimitThenAllowsAManualRetry() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(maxAttempts: 2)
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.respond(upload.token, 500)
        try await eventually { app.system.started.count == 2 }
        app.system.respond(app.system.started[1].token, 500)
        try await eventually { await queue.upload(upload.id)?.status == .failed }
        #expect(app.payloads().count == 1)

        try await queue.retry(upload.id)
        #expect(app.system.started.count == 3)
        app.system.respond(app.system.started[2].token, 200)
        try await eventually { await queue.upload(upload.id)?.status == .completed }
    }

    @Test(arguments: [400, 404, 413]) func clientErrorsAreNotRetried(status: Int) async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.respond(upload.token, status)
        try await eventually { await queue.upload(upload.id)?.status == .failed }
        #expect(await queue.upload(upload.id)?.lastFailure?.statusCode == status)
        #expect(app.system.started.count == 1)
    }

    @Test func expiredLinkIsReplacedOnRetry() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(prepare: { request, upload in
            var request = request
            request.url = URL(string: "https://example.com/signed?attempt=\(upload.attempt + 1)")
            return request
        })
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.respond(upload.token, 403)
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started.map { $0.request.url?.query } == ["attempt=1", "attempt=2"])
    }

    @Test func prepareErrorsWaitWithoutUsingUpAttempts() async throws {
        let app = Harness()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let (queue, _) = app.launchApp(maxAttempts: 2, prepare: { request, _ in
            if calls.withLock({ $0 += 1; return $0 }) < 4 { throw URLError(.notConnectedToInternet) }
            return request
        })
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        #expect(await queue.upload(upload.id)?.status == .pending)
        try await eventually { app.system.started.count == 1 }
        #expect(await queue.upload(upload.id)?.failureCount == 0)
    }

    @Test func permanentPrepareErrorFailsAtOnce() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(prepare: { _, _ in throw PermanentUploadError("Signed out") })
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        #expect(upload.status == .failed)
        #expect(upload.lastFailure?.message == "Signed out")
    }

    @Test func cancellingDuringPrepareStartsNothing() async throws {
        let app = Harness()
        let (entered, enter) = AsyncStream.makeStream(of: UUID.self)
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let (queue, _) = app.launchApp(prepare: { request, upload in
            enter.yield(upload.id)
            for await _ in gate { break }
            return request
        })
        let file = try app.makeFile()
        async let enqueued = queue.enqueue(fileAt: file, to: app.target)
        var iterator = entered.makeAsyncIterator()
        let id = try #require(await iterator.next())
        try await queue.cancel(id)
        open.yield()
        #expect(try await enqueued.status == .cancelled)
        #expect(app.system.started.isEmpty)
    }

    @Test func backoffGrowsAndIsCapped() {
        let policy = RetryPolicy(baseDelay: 2, maxDelay: 60, jitter: 0)
        #expect([1, 2, 3, 6, 5000].map { policy.delay(afterFailure: $0) } == [2, 4, 8, 60, 60])
        #expect(policy.delay(afterFailure: 1, retryAfter: 30) == 30)
        #expect(policy.delay(afterFailure: 1, retryAfter: 1e12) == RetryPolicy.longestRetryAfter)
    }

    @Test func readsBothRetryAfterForms() {
        let now = Date(timeIntervalSince1970: 1_445_412_420) // Wed, 21 Oct 2015 07:27:00 GMT
        #expect(RetryPolicy.retryAfter("120") == 120)
        #expect(RetryPolicy.retryAfter("Wed, 21 Oct 2015 07:28:00 GMT", now: now) == 60)
        #expect(RetryPolicy.retryAfter("soon") == nil)
        #expect(RetryPolicy.retryAfter(nil) == nil)
    }
}

@Suite struct Relaunching {
    @Test func stillRunningUploadIsAdoptedNotRepeated() async throws {
        let app = Harness()
        let id = try await enqueueThenDie(app)
        let (queue, _) = app.launchApp()
        try await queue.start()
        try await settle()
        #expect(app.system.started.count == 1)
        app.system.respond(app.system.started[0].token, 200)
        try await eventually { await queue.upload(id)?.status == .completed }
    }

    @Test func resultFromWhileTheAppWasDeadIsNotUploadedAgain() async throws {
        let app = Harness()
        let id = try await enqueueThenDie(app)
        app.system.respond(app.system.started[0].token, 200, body: "ok")

        let (queue, transport) = app.launchApp(grace: 10)
        try await queue.start()
        #expect(await queue.upload(id)?.status == .uploading)
        transport.deliverStored()
        await queue.processBackgroundEvents()
        #expect(await queue.upload(id)?.status == .completed)
        #expect(await queue.upload(id)?.response?.body == Data("ok".utf8))
        #expect(app.system.started.count == 1)
    }

    @Test func uploadLostByTheSystemIsSentAgain() async throws {
        let app = Harness()
        let id = try await enqueueThenDie(app)
        app.system.loseTasks()
        let (queue, _) = app.launchApp()
        try await queue.start()
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started[1].token == AttemptToken(uploadID: id, attempt: 2))
        app.system.respond(app.system.started[1].token, 200)
        try await eventually { await queue.upload(id)?.status == .completed }
    }

    /// The old attempt's success turns up after the file was already sent again.
    @Test func lateSuccessFromAnOldAttemptCancelsTheRepeat() async throws {
        let app = Harness()
        let id = try await enqueueThenDie(app)
        app.system.loseTasks()
        let (queue, _) = app.launchApp()
        try await queue.start()
        try await eventually { app.system.started.count == 2 }
        app.system.respond(app.system.started[0].token, 200)
        try await eventually { await queue.upload(id)?.status == .completed }
        try await eventually { app.system.cancelled == [app.system.started[1].token] }
    }

    @Test func forceQuitRestartsAtOnceWithoutCountingAsAFailure() async throws {
        let app = Harness()
        let id = try await enqueueThenDie(app)
        app.system.send(.finished(app.system.started[0].token,
                                  .error(code: .cancelled, message: "cancelled", isForceQuit: true)))
        let (queue, transport) = app.launchApp(grace: 10)
        try await queue.start()
        transport.deliverStored()
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started[1].notBefore == nil)
        #expect(await queue.upload(id)?.failureCount == 0)
    }

    @Test func uploadSavedButNeverStartedIsStarted() async throws {
        let app = Harness()
        let (first, _) = app.launchApp(prepare: { _, _ in throw URLError(.notConnectedToInternet) })
        let id = try await first.enqueue(fileAt: app.makeFile(), to: app.target).id
        app.system.killApp()
        let (queue, _) = app.launchApp()
        try await queue.start()
        try await eventually { app.system.started.contains { $0.token.uploadID == id } }
    }

    @Test func tasksTheQueueDoesNotKnowAreCancelled() async throws {
        let app = Harness()
        let stray = AttemptToken(uploadID: UUID(), attempt: 1)
        app.system.state.withLock { _ = $0.running.insert(stray) }
        let (queue, _) = app.launchApp()
        try await queue.start()
        #expect(app.system.cancelled == [stray])
    }

    @Test func oneDamagedRecordDoesNotLoseTheOthers() async throws {
        let app = Harness()
        let good = try await enqueueThenDie(app)
        let damaged = UUID()
        let records = app.root.appendingPathComponent("queue/records")
        try Data("{".utf8).write(to: records.appendingPathComponent("\(damaged.uuidString).json"))
        try Data("x".utf8).write(to: app.root.appendingPathComponent("queue/payloads/\(damaged.uuidString)"))
        let stray = UUID().uuidString
        try Data("x".utf8).write(to: app.root.appendingPathComponent("queue/payloads/\(stray)"))

        let (queue, _) = app.launchApp()
        try await queue.start()
        #expect(await queue.uploads.map(\.id) == [good])
        #expect(Set(app.payloads()) == [good.uuidString, damaged.uuidString])
    }

    @Test func backgroundWakeReturnsWhenTheTaskIsCancelled() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp()
        let wake = Task { await queue.processBackgroundEvents() }
        try await settle()
        wake.cancel()
        let begin = Date()
        await wake.value
        #expect(Date().timeIntervalSince(begin) < 2)
    }

    private func enqueueThenDie(_ app: Harness) async throws -> UUID {
        let (queue, _) = app.launchApp()
        let id = try await queue.enqueue(fileAt: app.makeFile(), to: app.target).id
        app.system.killApp()
        return id
    }
}

@Test func tokenSurvivesTheRoundTrip() {
    let token = AttemptToken(uploadID: UUID(), attempt: 12)
    #expect(AttemptToken(token.description) == token)
    #expect(AttemptToken("other-library-task") == nil)
    #expect(AttemptToken(nil) == nil)
}
