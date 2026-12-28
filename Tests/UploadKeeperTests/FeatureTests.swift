import Foundation
import Testing
@testable import UploadKeeper

@Suite struct Forms {
    @Test func writesAFormTheServerCanRead() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(prepare: { request, _ in
            var request = request
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type") // Must not break the form.
            return request
        })
        let form = UploadForm(fileField: "photo", fileName: "a\"b\r\nX: 1.jpg", fileType: "image/jpeg",
                              fields: ["title": "صورة", "album": "7"])
        let upload = try await queue.enqueue(
            fileAt: app.makeFile("JPEG"), to: UploadRequest(url: app.target.url, form: form))

        let body = try Data(contentsOf: app.root.appendingPathComponent("queue/payloads/\(upload.id.uuidString)"))
        let b = form.boundary
        let expected = "--\(b)\r\nContent-Disposition: form-data; name=\"album\"\r\n\r\n7\r\n"
            + "--\(b)\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nصورة\r\n"
            + "--\(b)\r\nContent-Disposition: form-data; name=\"photo\"; filename=\"a%22b%0D%0AX: 1.jpg\"\r\n"
            + "Content-Type: image/jpeg\r\n\r\nJPEG\r\n--\(b)--\r\n"
        #expect(String(decoding: body, as: UTF8.self) == expected)
        #expect(upload.totalBytes == Int64(body.count))
        let request = try #require(app.system.started.first).request
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=\(b)")
    }

    @Test func copiesFilesLargerThanOnePiece() throws {
        let app = Harness()
        let text = String(repeating: "0123456789", count: 250_000)
        let source = try app.makeFile(text)
        let target = app.root.appendingPathComponent("form")
        try UploadForm(fileName: "big").write(file: source, to: target)
        let body = try String(contentsOf: target, encoding: .utf8)
        #expect(body.contains("\r\n\r\n\(text)\r\n--"))
    }

    @Test func keepsTheSameBoundaryAfterARelaunch() async throws {
        let app = Harness()
        let (first, _) = app.launchApp()
        let request = UploadRequest(url: app.target.url, form: UploadForm(fileName: "a"))
        _ = try await first.enqueue(fileAt: app.makeFile(), to: request)
        app.system.killApp()
        app.system.loseTasks()
        let (queue, _) = app.launchApp()
        try await queue.start()
        try await eventually { app.system.started.count == 2 }
        let types = app.system.started.map { $0.request.value(forHTTPHeaderField: "Content-Type") }
        #expect(types[0] != nil && types[0] == types[1])
    }
}

@Suite struct FasterWhileOpen {
    @Test func staysInTheBackgroundUnlessTurnedOnAndOpen() async throws {
        for (fast, open, expected) in [(false, true, Upload.Session.background), (true, false, .background),
                                       (true, true, .foreground)] {
            let app = Harness()
            let (queue, _) = app.launchApp(fast: fast)
            if open { queue.activity.opened() }
            #expect(try await queue.enqueue(fileAt: app.makeFile(), to: app.target).session == expected)
        }
    }

    @Test func movesToTheBackgroundWithoutCountingAFailure() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(fast: true)
        queue.activity.opened()
        let id = try await queue.enqueue(fileAt: app.makeFile(), to: app.target).id
        queue.activity.closed()
        try await eventually { app.system.started.count == 2 }
        try await settle()
        #expect(app.system.started.map(\.session) == [.foreground, .background])
        #expect(app.system.started[1].request == app.system.started[0].request)
        #expect(await queue.upload(id)?.failureCount == 0)
        app.system.respond(app.system.started[1].token, 200)
        try await eventually { await queue.upload(id)?.status == .completed }
        #expect(app.system.started.count == 2)
    }

    @Test func continuesPartWayWhenTheServerAllowsIt() async throws {
        let app = Harness()
        app.system.state.withLock { $0.resumeData = Data("continue".utf8) }
        let (queue, _) = app.launchApp(fast: true)
        queue.activity.opened()
        let id = try await queue.enqueue(fileAt: app.makeFile(), to: app.target).id
        queue.activity.closed()
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started[1].resumeData == Data("continue".utf8))
        #expect(await queue.upload(id)?.isResumed == true)
    }

    @Test func finishingWhileMovingIsNotSentAgain() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(fast: true)
        queue.activity.opened()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.respond(upload.token, 200)
        queue.activity.closed()
        try await eventually { await queue.upload(upload.id)?.status == .completed }
        try await settle()
        #expect(app.system.started.count == 1)
    }

    @Test func cancellingWhileMovingStartsNothing() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(fast: true)
        queue.activity.opened()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        queue.activity.closed()
        try await queue.cancel(upload.id)
        try await settle()
        #expect(await queue.upload(upload.id)?.status == .cancelled)
        #expect(app.system.started.count == 1)
    }

    /// The crash took the upload with it, so the next launch must not wait for a result.
    @Test func crashWhileOpenRestartsWithoutTheGracePeriod() async throws {
        let app = Harness()
        let (first, _) = app.launchApp(fast: true)
        first.activity.opened()
        _ = try await first.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.killApp()
        app.system.loseTasks()
        let (queue, _) = app.launchApp(grace: 60, fast: true)
        try await queue.start()
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started[1].session == .background)
    }

    @Test func retriesGoToTheBackgroundEvenWhenOpen() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(fast: true)
        queue.activity.opened()
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.respond(upload.token, 503)
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started[1].session == .background)
    }
}

@Suite struct Resuming {
    private func fail(_ app: Harness, _ token: AttemptToken, resume: String?) {
        app.system.send(.finished(token, .error(code: .networkConnectionLost, message: "lost", isForceQuit: false,
                                                resumeData: resume.map { Data($0.utf8) })))
    }

    @Test func resumeDataSurvivesARelaunch() async throws {
        let app = Harness()
        let (first, _) = app.launchApp()
        let upload = try await first.enqueue(fileAt: app.makeFile(), to: app.target)
        app.system.killApp()
        fail(app, upload.token, resume: "part")
        let (queue, transport) = app.launchApp(grace: 10)
        try await queue.start()
        transport.deliverStored()
        try await eventually { app.system.started.count == 2 }
        #expect(app.system.started[1].resumeData == Data("part".utf8))
    }

    /// A 404 normally fails for good. After a resume it can mean the server dropped the first part.
    @Test func startsFromZeroWhenTheServerForgot() async throws {
        let app = Harness()
        let (queue, _) = app.launchApp(maxAttempts: 5)
        let upload = try await queue.enqueue(fileAt: app.makeFile(), to: app.target)
        fail(app, upload.token, resume: "part")
        try await eventually { app.system.started.count == 2 }
        app.system.respond(app.system.started[1].token, 404)
        try await eventually { app.system.started.count == 3 }
        #expect(app.system.started[2].resumeData == nil)
        #expect(app.system.started[2].request.url == app.target.url)
        app.system.respond(app.system.started[2].token, 404)
        try await eventually { await queue.upload(upload.id)?.status == .failed }
    }
}
