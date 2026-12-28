import SwiftUI
import UploadKeeper

private let sessionID = "com.example.UploadKeeperDemo.uploads"

@main
struct DemoApp: App {
    @State private var model = QueueModel()

    var body: some Scene {
        WindowGroup {
            QueueView(model: model)
                .task { await model.run() }
        }
        .backgroundTask(.urlSession(sessionID)) {
            await model.queue.processBackgroundEvents()
        }
    }
}

@MainActor @Observable
final class QueueModel {
    /// Read once at launch. Also set by "-fast YES" in Scripts/kill-test.py.
    static let isFast = UserDefaults.standard.bool(forKey: "fast")
    let queue: UploadQueue
    private(set) var uploads: [Upload] = []
    private(set) var serverStatus = "Checking the server..."
    var errorMessage: String?

    init() {
        let defaults = UserDefaults.standard
        // Remember "-server", because opening the app from its icon passes no arguments.
        defaults.set(defaults.string(forKey: "server") ?? "127.0.0.1:8099", forKey: "server")
        // Scripts/kill-test.py passes "-reset YES" on an iPhone, where reinstalling would ask for permissions again.
        if defaults.bool(forKey: "reset") {
            try? FileManager.default.removeItem(at: .applicationSupportDirectory.appending(path: "UploadKeeper"))
        }
        var configuration = UploadQueue.Configuration(identifier: sessionID)
        configuration.uploadsFasterWhileOpen = Self.isFast
        queue = UploadQueue(configuration: configuration)
    }

    /// Also makes iOS ask for local network access, which only happens while the app is open.
    /// Keeps trying, because the first try fails while that question is on screen.
    func checkServer() async {
        while !Task.isCancelled {
            let server = UserDefaults.standard.string(forKey: "server") ?? ""
            do {
                guard let url = URL(string: "http://\(server)/hello") else { throw URLError(.badURL) }
                _ = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 5))
                serverStatus = "Connected to \(server)"
                print(serverStatus)
                return
            } catch {
                serverStatus = "Can't reach \(server): \(error.localizedDescription)"
                print(serverStatus, error)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func run() async {
        UIApplication.shared.isIdleTimerDisabled = UserDefaults.standard.bool(forKey: "keepAwake")
        await report { try await self.queue.start() }
        // Scripts/kill-test.py launches the app with "-addFileMB 20".
        let megabytes = UserDefaults.standard.integer(forKey: "addFileMB")
        if megabytes > 0 {
            await addFile(megabytes: megabytes, asForm: UserDefaults.standard.bool(forKey: "form"))
        }
        for await uploads in await queue.changes() { self.uploads = uploads.reversed() }
    }

    func addFile(megabytes: Int, asForm: Bool = false) async {
        await report {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try await Task.detached {
                let block = Data((0..<1_000_000).map { _ in UInt8.random(in: .min ... .max) })
                try Data().write(to: file)
                let handle = try FileHandle(forWritingTo: file)
                for _ in 0..<megabytes { try handle.write(contentsOf: block) }
                try handle.close()
            }.value
            defer { try? FileManager.default.removeItem(at: file) }
            let server = UserDefaults.standard.string(forKey: "server") ?? ""
            guard let url = URL(string: "http://\(server)/files/\(file.lastPathComponent)") else {
                throw URLError(.badURL)
            }
            if UserDefaults.standard.bool(forKey: "timed"), let adding = URL(string: "http://\(server)/adding") {
                _ = try await URLSession.shared.data(from: adding)
            }
            let form = UploadForm(fileName: "test.bin", fields: ["album": "عائلتي"])
            try await self.queue.enqueue(
                fileAt: file, to: asForm ? UploadRequest(url: url, form: form) : UploadRequest(url: url),
                metadata: ["name": "\(megabytes) MB \(asForm ? "form" : "file")"])
        }
    }

    func cancel(_ upload: Upload) async { await report { try await self.queue.cancel(upload.id) } }
    func retry(_ upload: Upload) async { await report { try await self.queue.retry(upload.id) } }

    func clearFinished() async {
        for upload in uploads where !upload.status.isActive {
            await report { try await self.queue.remove(upload.id) }
        }
    }

    private func report(_ work: () async throws -> Void) async {
        do { try await work() } catch { errorMessage = error.localizedDescription }
    }
}

struct QueueView: View {
    @Bindable var model: QueueModel
    @AppStorage("fast") private var isFast = false
    @AppStorage("server") private var server = ""
    @State private var isEditingServer = false

    var body: some View {
        NavigationStack {
            List(model.uploads) { upload in
                UploadRow(upload: upload)
                    .swipeActions {
                        if upload.status.isActive {
                            Button("Cancel", role: .destructive) { Task { await model.cancel(upload) } }
                        } else if upload.status == .failed {
                            Button("Retry") { Task { await model.retry(upload) } }
                        }
                    }
            }
            .overlay {
                if model.uploads.isEmpty {
                    ContentUnavailableView("No uploads", systemImage: "tray.and.arrow.up",
                                           description: Text("Start Scripts/server.py, then add a file."))
                }
            }
            .navigationTitle("Uploads")
            .toolbar {
                Menu("Options", systemImage: "ellipsis") {
                    Button("Add 200 MB file") { Task { await model.addFile(megabytes: 200) } }
                    Button("Add 20 MB form") { Task { await model.addFile(megabytes: 20, asForm: true) } }
                    Toggle("Faster while open (after restart)", isOn: $isFast)
                    Button("Server address...") { isEditingServer = true }
                    Button("Clear finished") { Task { await model.clearFinished() } }
                        .disabled(model.uploads.allSatisfy(\.status.isActive))
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack {
                    Text(model.serverStatus).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Add 20 MB file") { Task { await model.addFile(megabytes: 20) } }
                            .buttonStyle(.borderedProminent)
                        // The same sudden death as a crash or a low-memory kill.
                        Button("Kill app", role: .destructive) { kill(getpid(), SIGKILL) }
                            .buttonStyle(.bordered)
                    }
                }
                .controlSize(.large)
                .padding()
            }
            .task { await model.checkServer() }
            .alert("Server address", isPresented: $isEditingServer) {
                TextField("name.local:8099", text: $server)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save") { Task { await model.checkServer() } }
            }
            .alert("Something went wrong", isPresented: .constant(model.errorMessage != nil)) {
                Button("OK") { model.errorMessage = nil }
            } message: { Text(model.errorMessage ?? "") }
        }
    }
}

struct UploadRow: View {
    let upload: Upload

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(upload.metadata["name"] ?? "File").font(.headline)
                Spacer()
                Text(statusText).font(.subheadline).foregroundStyle(color)
            }
            ProgressView(value: upload.fractionCompleted).tint(color)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        switch upload.status {
        case .pending: "Waiting"
        case .uploading: upload.fractionCompleted.formatted(.percent.precision(.fractionLength(0)))
        case .waitingToRetry: "Will retry"
        case .completed: "Done"
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        }
    }

    private var color: Color {
        switch upload.status {
        case .completed: .green
        case .failed: .red
        case .waitingToRetry: .orange
        case .pending, .cancelled: .secondary
        case .uploading: .blue
        }
    }

    private var detail: String {
        var attempt = "Attempt \(upload.attempt) · \(upload.session == .foreground ? "In the app" : "In the background")"
        if upload.isResumed { attempt += " · Continued" }
        guard let failure = upload.lastFailure else { return attempt }
        return "\(attempt) · \(failure.message)"
    }
}
