import Foundation

/// Describes a `multipart/form-data` body: one file plus any text fields.
public struct UploadForm: Codable, Hashable, Sendable {
    public var fileField: String
    public var fileName: String
    public var fileType: String
    public var fields: [String: String]
    let boundary: String

    public init(
        fileField: String = "file", fileName: String, fileType: String = "application/octet-stream",
        fields: [String: String] = [:]
    ) {
        self.fileField = fileField
        self.fileName = fileName
        self.fileType = fileType
        self.fields = fields
        boundary = "UploadKeeper-\(UUID().uuidString)"
    }

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    /// Writes the whole body to a file, because background uploads can only send files. Copies in
    /// pieces so large videos do not have to fit in memory.
    func write(file source: URL, to target: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try Data().write(to: target, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        var head = ""
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.escape(name))\"\r\n\r\n\(value)\r\n"
        }
        head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.escape(fileField))\"; "
        head += "filename=\"\(Self.escape(fileName))\"\r\nContent-Type: \(Self.singleLine(fileType))\r\n\r\n"
        try output.write(contentsOf: Data(head.utf8))
        while try autoreleasepool(invoking: {
            guard let piece = try input.read(upToCount: 1 << 20), !piece.isEmpty else { return false }
            try output.write(contentsOf: piece)
            return true
        }) {}
        try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    /// Escapes names the way browsers do, so a quote or line break cannot add extra headers.
    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
            .replacingOccurrences(of: "\"", with: "%22")
    }

    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).joined()
    }
}
