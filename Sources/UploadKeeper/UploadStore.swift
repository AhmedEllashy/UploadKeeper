import Foundation
import os

/// Keeps one JSON file per upload, plus the queue's own copy of each file.
///
/// Paths are always rebuilt from the upload's ID, because iOS moves the app's container on updates
/// and a saved absolute path would stop working.
struct UploadStore: Sendable {
    private let records: URL
    private let payloads: URL
    /// What iOS needs to continue an interrupted upload, one file per upload.
    private let resumes: URL
    private static let logger = Logger(subsystem: "UploadKeeper", category: "store")

    init(root: URL) throws {
        records = root.appendingPathComponent("records", isDirectory: true)
        payloads = root.appendingPathComponent("payloads", isDirectory: true)
        resumes = root.appendingPathComponent("resume", isDirectory: true)
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        // iOS can relaunch the app while the phone is locked, so files must be readable then.
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        for directory in [records, payloads, resumes] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: attributes)
        }
        var root = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    func payloadURL(_ id: UUID) -> URL { payloads.appendingPathComponent(id.uuidString) }
    private func resumeURL(_ id: UUID) -> URL { resumes.appendingPathComponent(id.uuidString) }
    private func recordURL(_ id: UUID) -> URL { records.appendingPathComponent("\(id.uuidString).json") }

    func load() throws -> [UUID: Upload] {
        var result: [UUID: Upload] = [:]
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "json" {
            // A file that cannot be read (as opposed to decoded) is an error for the whole load:
            // skipping it here would also delete its payload below.
            let data = try Data(contentsOf: file)
            do {
                let upload = try JSONDecoder().decode(Upload.self, from: data)
                result[upload.id] = upload
            } catch {
                Self.logger.error("Setting aside unreadable record \(file.lastPathComponent, privacy: .public)")
                try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("corrupt"))
            }
        }
        removeStrayPayloads(known: result)
        return result
    }

    func save(_ upload: Upload) throws {
        try JSONEncoder().encode(upload).write(to: recordURL(upload.id), options: Self.writing)
    }

    private static var writing: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        .atomic
        #endif
    }

    func resumeData(_ id: UUID) -> Data? { try? Data(contentsOf: resumeURL(id)) }

    /// Losing this only means starting from zero, so errors are ignored.
    func setResumeData(_ data: Data?, _ id: UUID) {
        try? FileManager.default.removeItem(at: resumeURL(id))
        try? data?.write(to: resumeURL(id), options: Self.writing)
    }

    /// Copies the file in and returns the body's size. A plain file on the same disk is an instant
    /// APFS clone. Forms are written out in full.
    func importPayload(from source: URL, form: UploadForm?, id: UUID) throws -> Int64 {
        let target = payloadURL(id)
        if let form {
            try form.write(file: source, to: target)
        } else {
            try FileManager.default.copyItem(at: source, to: target)
        }
        #if os(iOS)
        // A copy keeps the original's protection level, which may block reading while locked.
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: target.path)
        #endif
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    func hasPayload(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: payloadURL(id).path) }
    func deletePayload(_ id: UUID) {
        try? FileManager.default.removeItem(at: payloadURL(id))
        setResumeData(nil, id)
    }

    func delete(_ id: UUID) throws {
        try FileManager.default.removeItem(at: recordURL(id))
        deletePayload(id)
    }

    /// Cleans up copies left by a crash between copying a file and saving its record. Copies whose
    /// record was set aside as corrupt are kept.
    private func removeStrayPayloads(known: [UUID: Upload]) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: payloads.path)) ?? []
        for name in names {
            guard let id = UUID(uuidString: name) else { continue }
            let corrupt = recordURL(id).appendingPathExtension("corrupt").path
            let isNeeded = known[id].map { $0.status.isActive || $0.status == .failed }
                ?? FileManager.default.fileExists(atPath: corrupt)
            if !isNeeded { deletePayload(id) }
        }
    }
}
