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

    private enum Wire: Equatable { case openAI(reasoningHint: Bool), anthropic }

    /// Only non-2xx response headers can lead here. A 2xx SSE/decode/network
    /// failure is never replayed, even if no visible output reached the UI.
    private struct Rejection: Error {
        let status: Int
        let detail: String

        var rejectsReasoning: Bool {
            detail.contains("reasoning_effort") || detail.contains("reasoning.effort")
                || (detail.contains("reasoning") && (detail.contains("unsupported") || detail.contains("not supported")))
        }
        var requiresMessages: Bool {
            detail.contains("/messages") || detail.contains("messages endpoint")
        }
    }

    private func run(_ request: TranslationRequest,
                     into output: AsyncThrowingStream<TranslationStreamEvent, any Error>.Continuation) async throws {
        var wire = Wire.openAI(reasoningHint: true)
        while true {
            try Task.checkCancellation()
            do {
                try await read(makeRequest(request, wire: wire), anthropic: wire == .anthropic, into: output)
                return
            } catch let rejection as Rejection {
                let validation = rejection.status == 400 || rejection.status == 422
                if wire == .openAI(reasoningHint: true), validation, rejection.rejectsReasoning {
                    wire = .openAI(reasoningHint: false)
                } else if wire != .anthropic,
                          (validation && rejection.requiresMessages)
                            || (isClaude(request) && [401, 404, 405, 501].contains(rejection.status)) {
                    wire = .anthropic
                } else {
                    throw TranslationFailure.http(rejection.status)
                }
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

    private func makeRequest(_ input: TranslationRequest, wire: Wire) throws -> URLRequest {
        let path = wire == .anthropic ? "messages" : "chat/completions"
        var request = URLRequest(url: input.baseURL.appendingPathComponent(path), timeoutInterval: 20)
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
        case .anthropic:
            request.setValue(input.apiKey.exposedValue, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["system"] = input.instructions
            body["messages"] = [user]
            body["max_tokens"] = 4096
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func read(_ request: URLRequest, anthropic: Bool,
                      into output: AsyncThrowingStream<TranslationStreamEvent, any Error>.Continuation) async throws {
        let exchange = transport.open(request)
        defer { exchange.cancel() }
        var decoder = TranslationEventDecoder(anthropic: anthropic) { output.yield($0) }
        var status: Int?
        var errorBody = Data()
        let detailLimit = 8192
        for try await event in exchange.events {
            try Task.checkCancellation()
            switch event {
            case .response(let code, let retryAfter):
                guard status == nil else { throw TranslationFailure.invalidResponse }
                status = code
                switch code {
                case 200..<300, 400, 422: break
                case 401, 404, 405, 501: throw Rejection(status: code, detail: "")
                default: throw TranslationFailure.http(code, retryAfter: retryAfter)
                }
            case .bytes(let data):
                guard let status else { throw TranslationFailure.invalidResponse }
                if status == 400 || status == 422 {
                    errorBody.append(contentsOf: data.prefix(detailLimit - errorBody.count))
                } else {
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
