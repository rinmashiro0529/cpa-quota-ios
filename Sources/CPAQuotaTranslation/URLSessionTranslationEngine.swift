import Foundation
import CPAQuotaKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct URLSessionTranslationEngine: TranslationEngine {
    private let transport: any TranslationTransport

    public init() { self.init(transport: URLSessionTranslationTransport()) }
    public init(transport: any TranslationTransport) { self.transport = transport }

    public func stream(_ request: TranslationRequest) -> AsyncThrowingStream<TranslationStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let worker = Task {
                do {
                    try await run(request, into: continuation)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: TranslationFailure.mapped(error))
                }
            }
            continuation.onTermination = { @Sendable _ in worker.cancel() }
        }
    }

    private enum Wire: Hashable {
        case openAI(reasoningHint: Bool)
        case anthropic(maxTokens: Int)

        var isAnthropic: Bool {
            if case .anthropic = self { return true }
            return false
        }
    }

    /// Only non-2xx response headers can lead here. A 2xx SSE/decode/network
    /// failure is never replayed, even if no visible output reached the UI.
    private struct Rejection: Error {
        let status: Int
        let detail: String

        var rejectsMessagesEndpoint: Bool {
            return detail.contains("chat/completions") || detail.contains("chat completions")
                || detail.contains("unsupported messages endpoint") || detail.contains("messages endpoint is not supported")
                || detail.contains("/messages is not supported")
        }
        var requiresMessages: Bool {
            return detail.contains("/messages") || detail.contains("messages endpoint")
        }

        func maxTokensFallback(current: Int) -> Int? {
            guard detail.contains("max_tokens"), current > 256 else { return nil }
            let patterns = [
                #"max_tokens[^0-9]*\d+\s*>\s*(\d+)"#,
                #"maximum(?:\s+allowed)?(?:\s+is|\s+of)?\s*[:=]?\s*(\d+)"#,
                #"at most\s+(\d+)"#,
                #"<=?\s*(\d+)"#,
                #"limit(?:\s+of|\s+is)?\s*[:=]?\s*(\d+)"#
            ]
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: detail, range: NSRange(detail.startIndex..., in: detail)),
                      match.numberOfRanges >= 2,
                      let range = Range(match.range(at: 1), in: detail),
                      let limit = Int(detail[range]),
                      limit >= 256, limit < current else {
                    continue
                }
                return limit
            }
            let ceilingMarkers = [
                "exceed", "too large", "too high", "maximum", "at most",
                "greater than", "must be less", "cannot be greater"
            ]
            guard ceilingMarkers.contains(where: { detail.contains($0) }) else { return nil }
            if current > 8_192 { return 8_192 }
            if current > 4_096 { return 4_096 }
            return nil
        }
    }

    private func run(_ request: TranslationRequest,
                     into output: AsyncThrowingStream<TranslationStreamEvent, any Error>.Continuation) async throws {
        let defaultMaxTokens = defaultAnthropicMaxTokens(for: request.modelID)
        var wire: Wire = isClaude(request) ? .anthropic(maxTokens: defaultMaxTokens) : .openAI(reasoningHint: true)
        var attempted: Set<Wire> = []
        while true {
            try Task.checkCancellation()
            attempted.insert(wire)
            do {
                try await read(makeRequest(request, wire: wire), wire: wire, into: output)
                return
            } catch let rejection as Rejection {
                let validation = rejection.status == 400 || rejection.status == 422
                let next: Wire
                switch wire {
                case .anthropic where [404, 405, 501].contains(rejection.status)
                    || (validation && rejection.rejectsMessagesEndpoint):
                    next = .openAI(reasoningHint: false)
                case .anthropic(let currentMax) where validation:
                    guard let fallbackMax = rejection.maxTokensFallback(current: currentMax) else {
                        throw TranslationFailure.http(rejection.status)
                    }
                    next = .anthropic(maxTokens: fallbackMax)
                case .openAI(reasoningHint: true) where validation:
                    next = .openAI(reasoningHint: false)
                case .openAI(reasoningHint: false) where validation && rejection.requiresMessages:
                    next = .anthropic(maxTokens: defaultMaxTokens)
                default:
                    throw TranslationFailure.http(rejection.status)
                }
                guard !attempted.contains(next) else { throw TranslationFailure.http(rejection.status) }
                wire = next
            }
        }
    }

    private func isClaude(_ request: TranslationRequest) -> Bool {
        let owner = request.modelOwnedBy?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let id = request.modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let leaf = id.split(separator: "/").last ?? Substring(id)
        return owner.contains("anthropic") || owner == "claude"
            || leaf == "claude" || leaf.hasPrefix("claude-") || leaf.hasPrefix("claude_")
    }

    private func defaultAnthropicMaxTokens(for modelID: String) -> Int {
        let id = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let leaf = String(id.split(separator: "/").last ?? Substring(id))
        if leaf.contains("claude-3-5") || leaf.contains("claude-3.5") || leaf.contains("claude_3_5") {
            return 8_192
        }
        let isClaude3 = leaf.contains("claude-3-") || leaf.contains("claude-3.") || leaf.contains("claude_3_")
        let isClaude37 = leaf.contains("3-7") || leaf.contains("3.7") || leaf.contains("3_7")
        if isClaude3 && !isClaude37 {
            return 4_096
        }
        return 16_384
    }

    private func makeRequest(_ input: TranslationRequest, wire: Wire) throws -> URLRequest {
        let path = wire.isAnthropic ? "messages" : "chat/completions"
        var request = URLRequest(url: input.baseURL.appendingPathComponent(path), timeoutInterval: 45)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let user = ["role": "user", "content": input.prompt]
        var body: [String: Any] = ["model": input.modelID, "stream": true]
        switch wire {
        case .openAI(let hint):
            request.setValue("Bearer " + input.apiKey.exposedValue, forHTTPHeaderField: "Authorization")
            body["messages"] = [["role": "system", "content": input.instructions], user]
            if hint { body["reasoning_effort"] = "none" }
        case .anthropic(let maxTokens):
            request.setValue(input.apiKey.exposedValue, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["system"] = input.instructions
            body["messages"] = [user]
            body["max_tokens"] = maxTokens
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func read(_ request: URLRequest, wire: Wire,
                      into output: AsyncThrowingStream<TranslationStreamEvent, any Error>.Continuation) async throws {
        let exchange = transport.open(request)
        defer { exchange.cancel() }
        var decoder = TranslationEventDecoder(anthropic: wire.isAnthropic) { output.yield($0) }
        var status: Int?
        var errorBody = Data()
        let detailLimit = 8192
        var remainingBytes = 2_097_152
        for try await event in exchange.events {
            try Task.checkCancellation()
            switch event {
            case .response(let code, let retryAfter):
                guard status == nil else { throw TranslationFailure.invalidResponse }
                status = code
                switch code {
                case 200..<300: break
                case 400, 422:
                    if wire == .openAI(reasoningHint: true) { throw Rejection(status: code, detail: "") }
                case 404, 405, 501: throw Rejection(status: code, detail: "")
                default: throw TranslationFailure.http(code, retryAfter: retryAfter)
                }
            case .bytes(let data):
                guard let status else { throw TranslationFailure.invalidResponse }
                if status == 400 || status == 422 {
                    errorBody.append(contentsOf: data.prefix(detailLimit - errorBody.count))
                } else {
                    guard data.count <= remainingBytes else {
                        // Retain complete events inside the budget; the oversized chunk is never a successful response.
                        if (200..<300).contains(status) { try? decoder.consume(data.prefix(remainingBytes)) }
                        try Task.checkCancellation()
                        throw TranslationFailure.truncated
                    }
                    remainingBytes -= data.count
                    try decoder.consume(data)
                    if decoder.done { return }
                }
            }
            if errorBody.count == detailLimit { break }
        }
        try Task.checkCancellation()
        guard let status else { throw TranslationFailure.invalidResponse }
        if status == 400 || status == 422 {
            throw Rejection(status: status, detail: String(decoding: errorBody, as: UTF8.self).lowercased())
        }
        try decoder.finish()
    }
}
