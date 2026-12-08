import Foundation
import CPAQuotaKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct TranslationRequest: Sendable {
    /// Inference root, including the server's path prefix and `/v1`.
    public let baseURL: URL
    public let apiKey: CPAClientAPIKey
    public let modelID: String
    public let modelOwnedBy: String?
    public let instructions: String
    public let prompt: String

    public init(baseURL: URL, apiKey: CPAClientAPIKey, modelID: String, modelOwnedBy: String? = nil,
                instructions: String, prompt: String) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.modelID = modelID
        self.modelOwnedBy = modelOwnedBy
        self.instructions = instructions
        self.prompt = prompt
    }
}

/// Incremental deltas, not cumulative snapshots. Reasoning is never part of the translation.
public enum TranslationStreamEvent: Sendable, Equatable {
    case text(String)
    case reasoning(String)
}

public protocol TranslationEngine: Sendable {
    func stream(_ request: TranslationRequest) -> AsyncThrowingStream<TranslationStreamEvent, any Error>
}

public enum TranslationFailure: Error, Equatable, Sendable {
    case unauthorized(statusCode: Int)
    case forbidden(statusCode: Int)
    case modelUnavailable(statusCode: Int)
    case rateLimited(retryAfter: Date?)
    case upstream(statusCode: Int)
    case redirectRefused
    case timeout
    case network
    case streamInterrupted
    case truncated
    case invalidResponse
    case cancelled

    static func http(_ status: Int, retryAfter: String? = nil) -> Self {
        switch status {
        case 300..<400: .redirectRefused
        case 401: .unauthorized(statusCode: status)
        case 403: .forbidden(statusCode: status)
        case 404: .modelUnavailable(statusCode: status)
        case 408, 504: .timeout
        case 429: .rateLimited(retryAfter: WireDate.retryAfter(retryAfter, now: Date()))
        default: .upstream(statusCode: status)
        }
    }

    static func mapped(_ error: any Error) -> Self {
        if let failure = error as? Self { return failure }
        if error is CancellationError { return .cancelled }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return .network }
        switch nsError.code {
        case NSURLErrorCancelled: return .cancelled
        case NSURLErrorTimedOut: return .timeout
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL, NSURLErrorBadServerResponse,
             NSURLErrorCannotParseResponse: return .invalidResponse
        default: return .network
        }
    }
}
