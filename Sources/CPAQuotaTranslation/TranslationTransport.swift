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

final class RedirectRefusingDelegate: NSObject, URLSessionDataDelegate {
    private let continuation: AsyncThrowingStream<TranslationHTTPEvent, any Error>.Continuation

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
            continuation.finish(throwing: TranslationFailure.invalidResponse)
            completionHandler(.cancel)
            return
        }
        continuation.yield(.response(statusCode: http.statusCode,
                                     retryAfter: http.value(forHTTPHeaderField: "Retry-After")))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(.bytes(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        continuation.finish(throwing: error)
    }
}
