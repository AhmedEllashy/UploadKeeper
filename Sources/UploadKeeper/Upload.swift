import Foundation

/// Where and how a file should be uploaded.
///
/// Requests are saved to disk as plain JSON. Put short-lived secrets such as access tokens in the
/// queue's `prepare` closure instead of `headers`, so they are never written to disk.
public struct UploadRequest: Codable, Hashable, Sendable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    /// Set this to send the file as a form instead of as the plain request body.
    public var form: UploadForm?

    /// Sends the file itself as the request body, as presigned S3 links expect.
    public init(url: URL, method: String = "PUT", headers: [String: String] = [:]) {
        self.url = url
        self.method = method
        self.headers = headers
    }

    /// Sends the file as `multipart/form-data`, the way a web page does.
    public init(url: URL, form: UploadForm, method: String = "POST", headers: [String: String] = [:]) {
        self.init(url: url, method: method, headers: headers)
        self.form = form
    }
}

/// The server's answer to a finished upload.
public struct UploadResponse: Codable, Hashable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    /// The response body, cut off at 1 MB.
    public let body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

public struct UploadFailure: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// The connection failed, or iOS stopped the transfer.
        case transport
        /// The server answered with an error status.
        case server
        /// The `prepare` closure threw an error.
        case preparation
        /// The queue's own copy of the file is gone.
        case missingFile
    }

    public let kind: Kind
    public let message: String
    public let statusCode: Int?

    init(kind: Kind, message: String, statusCode: Int? = nil) {
        self.kind = kind
        self.message = message
        self.statusCode = statusCode
    }
}

/// A snapshot of one file in the queue.
public struct Upload: Codable, Hashable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        /// Saved, but not handed to iOS yet.
        case pending
        /// Handed to iOS.
        case uploading
        /// Handed to iOS with a start date in the future, after a failed attempt.
        case waitingToRetry
        case completed
        case failed
        case cancelled

        public var isActive: Bool {
            switch self {
            case .pending, .uploading, .waitingToRetry: true
            case .completed, .failed, .cancelled: false
            }
        }
    }

    public enum Session: String, Codable, Sendable {
        /// Runs in iOS's own process and survives the app being killed.
        case background
        /// Runs in the app, only while it is open. See `Configuration.uploadsFasterWhileOpen`.
        case foreground
    }

    public let id: UUID
    public let request: UploadRequest
    /// Your own values, for example a local record ID. Saved with the upload.
    public let metadata: [String: String]
    public let createdAt: Date
    /// The size of the request body. For forms this is slightly more than the file.
    public let totalBytes: Int64

    public internal(set) var status: Status = .pending
    public internal(set) var bytesSent: Int64 = 0
    /// How many times this file has been handed to iOS.
    public internal(set) var attempt = 0
    /// Failures counted against `RetryPolicy.maxAttempts`.
    public internal(set) var failureCount = 0
    public internal(set) var nextAttemptAt: Date?
    public internal(set) var lastFailure: UploadFailure?
    public internal(set) var response: UploadResponse?
    public internal(set) var session: Session = .background
    /// True when the current attempt continued an earlier one instead of starting from zero.
    public internal(set) var isResumed = false

    public var fractionCompleted: Double {
        if status == .completed { return 1 }
        guard totalBytes > 0 else { return 0 }
        return min(1, Double(bytesSent) / Double(totalBytes))
    }

    var token: AttemptToken { AttemptToken(uploadID: id, attempt: attempt) }
}

/// Throw this from `prepare` to give up on an upload instead of trying again later.
public struct PermanentUploadError: Error, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

public enum UploadQueueError: Error, Hashable, Sendable {
    /// Background sessions only accept `http` and `https` URLs.
    case unsupportedURL(URL)
    case unknownUpload(UUID)
    /// Only failed uploads can be retried by hand.
    case notFailed(UUID)
}
