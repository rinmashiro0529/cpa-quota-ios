import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum TranslationHTTPEvent: Sendable {
    case response(statusCode: Int, retryAfter: String?)
    case bytes(Data)
}

/// Exactly one response header followed by zero or more **raw** body chunks.
/// The engine cancels the exchange on all exit paths, including an early SSE terminal marker.
public struct TranslationHTTPExchange: Sendable {
    public let events: AsyncThrowingStream<TranslationHTTPEvent, any Error>
    public let cancel: @Sendable () -> Void

    public init(events: AsyncThrowingStream<TranslationHTTPEvent, any Error>,
                cancel: @escaping @Sendable () -> Void = {}) {
        self.events = events
        self.cancel = cancel
    }
}

public protocol TranslationTransport: Sendable {
    func open(_ request: URLRequest) -> TranslationHTTPExchange
}

struct URLSessionTranslationTransport: TranslationTransport {
    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        return config
    }

    func open(_ request: URLRequest) -> TranslationHTTPExchange {
        let (events, continuation) = AsyncThrowingStream<TranslationHTTPEvent, any Error>.makeStream()
        let delegate = RedirectRefusingDelegate(continuation)
        let session = URLSession(configuration: Self.configuration(), delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        return TranslationHTTPExchange(events: events, cancel: { session.invalidateAndCancel() })
    }
}

final class RedirectRefusingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let maxRawBodyBytes = 2_097_152
    static let maxErrorBodyBytes = 8_192

    private let continuation: AsyncThrowingStream<TranslationHTTPEvent, any Error>.Continuation
    private let lock = NSLock()
    private var statusCode: Int?
    private var receivedBytes = 0
    private var isFinished = false

    init(_ continuation: AsyncThrowingStream<TranslationHTTPEvent, any Error>.Continuation) {
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            let shouldFinish = lock.withLock { () -> Bool in
                guard !isFinished else { return false }
                isFinished = true
                return true
            }
            if shouldFinish {
                continuation.finish(throwing: TranslationFailure.invalidResponse)
            }
            completionHandler(.cancel)
            return
        }
        let shouldYield = lock.withLock { () -> Bool in
            guard !isFinished else { return false }
            statusCode = http.statusCode
            return true
        }
        guard shouldYield else {
            completionHandler(.cancel)
            return
        }
        continuation.yield(.response(statusCode: http.statusCode,
                                     retryAfter: http.value(forHTTPHeaderField: "Retry-After")))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        enum Action {
            case ignore
            case yield(Data)
            case yieldAndFinishErrorBody(Data)
            case yieldAndTruncate(Data?)
        }

        let action = lock.withLock { () -> Action in
            guard !isFinished else { return .ignore }
            if statusCode == 400 || statusCode == 422 {
                let remaining = max(0, Self.maxErrorBodyBytes - receivedBytes)
                let slice = Data(data.prefix(remaining))
                receivedBytes += slice.count
                if receivedBytes >= Self.maxErrorBodyBytes {
                    isFinished = true
                    return .yieldAndFinishErrorBody(slice)
                }
                return slice.isEmpty ? .ignore : .yield(slice)
            }
            let remaining = Self.maxRawBodyBytes - receivedBytes
            if data.count > remaining {
                isFinished = true
                let prefix = remaining > 0 ? Data(data.prefix(remaining)) : nil
                receivedBytes = Self.maxRawBodyBytes
                return .yieldAndTruncate(prefix)
            }
            receivedBytes += data.count
            return .yield(data)
        }

        switch action {
        case .ignore:
            break
        case .yield(let chunk):
            continuation.yield(.bytes(chunk))
        case .yieldAndFinishErrorBody(let chunk):
            if !chunk.isEmpty { continuation.yield(.bytes(chunk)) }
            dataTask.cancel()
            continuation.finish()
        case .yieldAndTruncate(let prefix):
            if let prefix, !prefix.isEmpty { continuation.yield(.bytes(prefix)) }
            dataTask.cancel()
            continuation.finish(throwing: TranslationFailure.truncated)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let shouldFinish = lock.withLock { () -> Bool in
            guard !isFinished else { return false }
            isFinished = true
            return true
        }
        if shouldFinish {
            continuation.finish(throwing: error)
        }
    }
}
