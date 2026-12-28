import Foundation

/// Decides which failures are worth another attempt, and how long to wait.
public struct RetryPolicy: Hashable, Sendable {
    /// Failures allowed before the upload is marked as failed.
    public var maxAttempts: Int
    public var baseDelay: TimeInterval
    public var maxDelay: TimeInterval
    /// Random spread, from 0 to 1, so many devices do not retry at the same moment.
    public var jitter: Double
    public var retryableStatusCodes: Set<Int>

    public init(
        maxAttempts: Int = 8,
        baseDelay: TimeInterval = 2,
        maxDelay: TimeInterval = 15 * 60,
        jitter: Double = 0.2,
        retryableStatusCodes: Set<Int> = [408, 425, 429, 500, 502, 503, 504]
    ) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.jitter = jitter
        self.retryableStatusCodes = retryableStatusCodes
    }

    static let longestRetryAfter: TimeInterval = 24 * 60 * 60

    /// The wait after the given number of failures (1 for the first).
    func delay(afterFailure count: Int, retryAfter: TimeInterval? = nil) -> TimeInterval {
        let exponent = Double(min(max(count, 1), 32) - 1)
        let backoff = min(maxDelay, baseDelay * pow(2, exponent))
        let spread = jitter > 0 ? Double.random(in: (1 - jitter)...(1 + jitter)) : 1
        let requested = min(max(retryAfter ?? 0, 0), Self.longestRetryAfter)
        return max(backoff * spread, requested)
    }

    /// Reads a `Retry-After` header, which holds either seconds or an HTTP date.
    static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return seconds.isFinite ? max(0, seconds) : nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }

    static let permanentErrorCodes: Set<URLError.Code> = [
        .badURL, .unsupportedURL, .fileDoesNotExist, .fileIsDirectory, .noPermissionsToReadFile,
        .appTransportSecurityRequiresSecureConnection, .dataLengthExceedsMaximum,
    ]
}
