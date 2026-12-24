import Foundation

/// A controlled, bounded Retry-After marker. Never incorporates a server body,
/// URL, auth header or credential. Used by both protocol and WAL layers.
public enum StorageRetryAdvice {
    public static func retryDelay(_ error: Error) -> TimeInterval? {
        guard case .serverError(let code, let message) = error as? StorageError,
              code == 429 || code == 503,
              message.hasPrefix("retry-after:"),
              let value = Double(message.dropFirst("retry-after:".count)), value.isFinite, value >= 0 else { return nil }
        return min(86400,value)
    }
    public static func throttledResponse(_ response: URLResponse) -> StorageError? {
        guard let http = response as? HTTPURLResponse, [429,503].contains(http.statusCode),
              let raw = http.value(forHTTPHeaderField:"Retry-After")?.trimmingCharacters(in:.whitespacesAndNewlines) else { return nil }
        let seconds: TimeInterval?
        if let amount=Double(raw), amount.isFinite, amount>=0 { seconds=amount }
        else {
            let f=DateFormatter();f.locale=Locale(identifier:"en_US_POSIX");f.timeZone=TimeZone(secondsFromGMT:0);f.dateFormat="EEE, dd MMM yyyy HH:mm:ss z"
            seconds=f.date(from:raw).map{max(0,$0.timeIntervalSinceNow)}
        }
        guard let seconds else { return nil }
        return .serverError(statusCode:http.statusCode,message:"retry-after:"+String(min(86400,seconds)))
    }
}
