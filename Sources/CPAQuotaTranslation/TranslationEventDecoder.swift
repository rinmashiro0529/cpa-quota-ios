import Foundation

/// Operates on bytes so a split UTF-8 scalar or CRLF across network packets isn't a delimiter.
struct TranslationEventDecoder {
    let anthropic: Bool
    let emit: (TranslationStreamEvent) -> Void
    private var line = Data()
    private var payload = Data()
    private var skipLF = false
    private var firstLine = true
    private var sawEvent = false
    private var thinking = InlineThinkingFilter()
    private(set) var done = false
    private static let limit = 1_048_576

    init(anthropic: Bool, emit: @escaping (TranslationStreamEvent) -> Void) {
        self.anthropic = anthropic
        self.emit = emit
    }

    mutating func consume(_ chunk: Data) throws {
        for byte in chunk {
            if skipLF {
                skipLF = false
                if byte == 10 { continue }
            }
            if byte == 10 || byte == 13 {
                skipLF = byte == 13
                try finishLine()
                if done { return }
            } else {
                guard line.count < Self.limit else { throw TranslationFailure.invalidResponse }
                line.append(byte)
            }
        }
    }

    mutating func finish() throws {
        if !line.isEmpty { try finishLine() }
        if !payload.isEmpty { try dispatch() }
        guard done else { throw sawEvent ? TranslationFailure.streamInterrupted : .invalidResponse }
    }

    private mutating func finishLine() throws {
        defer { line.removeAll(keepingCapacity: true) }
        if firstLine {
            firstLine = false
            if line.starts(with: [0xEF, 0xBB, 0xBF]) { line.removeFirst(3) }
        }
        if line.isEmpty {
            if !payload.isEmpty { try dispatch() }
            return
        }
        guard line.starts(with: "data:".utf8) else { return }
        var value = line.dropFirst(5)
        if value.first == 32 { value = value.dropFirst() }
        if !payload.isEmpty { payload.append(10) }
        guard value.count <= Self.limit - payload.count else { throw TranslationFailure.invalidResponse }
        payload.append(contentsOf: value)
    }

    private mutating func dispatch() throws {
        try Task.checkCancellation()
        sawEvent = true
        defer { payload.removeAll(keepingCapacity: true) }
        if !anthropic, payload.elementsEqual("[DONE]".utf8) {
            try complete()
            return
        }
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
            throw TranslationFailure.invalidResponse
        }
        if let error = object["error"] as? [String: Any] {
            if let status = (error["status"] ?? error["code"]) as? Int {
                throw TranslationFailure.http(status)
            }
            switch (error["type"] ?? error["code"]) as? String {
            case "authentication_error", "invalid_api_key": throw TranslationFailure.unauthorized(statusCode: 401)
            case "permission_error": throw TranslationFailure.forbidden(statusCode: 403)
            case "not_found_error", "model_not_found": throw TranslationFailure.modelUnavailable(statusCode: 404)
            case "rate_limit_error", "rate_limit_exceeded": throw TranslationFailure.rateLimited(retryAfter: nil)
            case "overloaded_error": throw TranslationFailure.upstream(statusCode: 529)
            default: throw TranslationFailure.invalidResponse
            }
        }

        if anthropic {
            switch object["type"] as? String {
            case "message_stop": try complete()
            case "content_block_start":
                if let block = object["content_block"] as? [String: Any] {
                    accept(text: block["text"] as? String, reasoning: block["thinking"] as? String)
                }
            case "content_block_delta":
                guard let delta = object["delta"] as? [String: Any] else { throw TranslationFailure.invalidResponse }
                switch delta["type"] as? String {
                case "text_delta": accept(text: delta["text"] as? String, reasoning: nil)
                case "thinking_delta": accept(text: nil, reasoning: delta["thinking"] as? String)
                default: break
                }
            default: break
            }
        } else if let choices = object["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any] {
            accept(text: delta["content"] as? String,
                   reasoning: delta["reasoning_content"] as? String ?? delta["reasoning"] as? String)
        }
    }

    private mutating func accept(text: String?, reasoning: String?) {
        if let reasoning, !reasoning.isEmpty { emit(.reasoning(reasoning)) }
        if let text, !text.isEmpty { thinking.consume(text, emit: emit) }
    }

    private mutating func complete() throws {
        thinking.finish(emit: emit)
        guard thinking.hasVisibleText else { throw TranslationFailure.invalidResponse }
        done = true
    }
}

/// Only a possible delimiter suffix is held between deltas, never a whole reasoning block.
private struct InlineThinkingFilter {
    private var inside = false
    private var pending = ""
    private(set) var hasVisibleText = false

    mutating func consume(_ delta: String, emit: (TranslationStreamEvent) -> Void) {
        var remaining = (pending + delta)[...]
        pending = ""
        while !remaining.isEmpty {
            let tag = inside ? "</think>" : "<think>"
            if let range = remaining.range(of: tag, options: .literal) {
                output(remaining[..<range.lowerBound], emit: emit)
                inside.toggle()
                remaining = remaining[range.upperBound...]
            } else {
                // Don't display "<thi" at the end of one delta before seeing the next.
                var suffix = tag.dropLast()
                while !suffix.isEmpty && !remaining.hasSuffix(suffix) { suffix = suffix.dropLast() }
                pending = String(suffix)
                output(remaining.dropLast(suffix.count), emit: emit)
                return
            }
        }
    }

    mutating func finish(emit: (TranslationStreamEvent) -> Void) {
        output(pending[...], emit: emit)
        pending = ""
    }

    private mutating func output(_ part: Substring, emit: (TranslationStreamEvent) -> Void) {
        guard !part.isEmpty else { return }
        if inside {
            emit(.reasoning(String(part)))
        } else {
            if !hasVisibleText { hasVisibleText = part.contains { !$0.isWhitespace } }
            emit(.text(String(part)))
        }
    }
}
