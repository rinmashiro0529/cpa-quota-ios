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
    private var truncated = false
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
                guard line.count < Self.limit else { throw TranslationFailure.truncated }
                line.append(byte)
            }
        }
    }

    mutating func finish() throws {
        if !line.isEmpty { try finishLine() }
        if !payload.isEmpty { try dispatch() }
        if truncated { try complete() }
        if !done {
            thinking.flushPendingText(emit: emit)
            throw sawEvent ? TranslationFailure.streamInterrupted : .invalidResponse
        }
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
        let addedBytes = value.count + (payload.isEmpty ? 0 : 1)
        guard addedBytes <= Self.limit - payload.count else { throw TranslationFailure.truncated }
        if !payload.isEmpty { payload.append(10) }
        payload.append(contentsOf: value)
    }

    private mutating func dispatch() throws {
        try Task.checkCancellation()
        sawEvent = true
        defer { payload.removeAll(keepingCapacity: true) }
        if !anthropic, Self.matchesTrimmedDone(payload) {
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
            case "message_delta":
                let reason = (object["delta"] as? [String: Any])?["stop_reason"] as? String
                switch reason {
                case "max_tokens", "refusal", "tool_use", "model_context_window_exceeded": truncated = true
                default: break
                }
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
        } else if let choice = (object["choices"] as? [[String: Any]])?.first {
            switch choice["finish_reason"] as? String {
            case "length", "content_filter", "tool_calls", "function_call": truncated = true
            default: break
            }
            if let delta = choice["delta"] as? [String: Any] {
                accept(text: delta["content"] as? String,
                       reasoning: delta["reasoning_content"] as? String ?? delta["reasoning"] as? String)
            }
        }
    }

    private mutating func accept(text: String?, reasoning: String?) {
        if let reasoning, !reasoning.isEmpty { emit(.reasoning(reasoning)) }
        if let text, !text.isEmpty { thinking.consume(text, filterInline: !anthropic, emit: emit) }
    }

    private mutating func complete() throws {
        thinking.finish(emit: emit)
        guard !truncated else { throw TranslationFailure.truncated }
        guard thinking.hasVisibleText else { throw TranslationFailure.invalidResponse }
        done = true
    }

    private static func matchesTrimmedDone(_ data: Data) -> Bool {
        var start = data.startIndex
        var end = data.endIndex
        while start < end, data[start] == 0x20 || data[start] == 0x09 { start = data.index(after: start) }
        while end > start {
            let prev = data.index(before: end)
            if data[prev] == 0x20 || data[prev] == 0x09 {
                end = prev
            } else {
                break
            }
        }
        return data[start..<end].elementsEqual("[DONE]".utf8)
    }
}

/// Only a possible delimiter suffix is held between deltas, never a whole reasoning block.
private struct InlineThinkingFilter {
    private var inside = false
    private var pending = ""
    private(set) var hasVisibleText = false

    mutating func consume(_ delta: String, filterInline: Bool, emit: (TranslationStreamEvent) -> Void) {
        guard filterInline, !hasVisibleText else {
            output(delta[...], emit: emit)
            return
        }
        var remaining = (pending + delta)[...]
        pending = ""
        while !remaining.isEmpty {
            if !inside {
                let whitespace = remaining.prefix(while: \.isWhitespace)
                output(whitespace, emit: emit)
                remaining = remaining[whitespace.endIndex...]
                let open = "<think>"
                if remaining.hasPrefix(open) {
                    inside = true
                    remaining = remaining.dropFirst(open.count)
                    continue
                }
                if open.hasPrefix(remaining) {
                    pending = String(remaining)
                } else {
                    output(remaining, emit: emit)
                }
                return
            }
            let tag = "</think>"
            if let range = remaining.range(of: tag, options: .literal) {
                output(remaining[..<range.lowerBound], emit: emit)
                inside = false
                remaining = remaining[range.upperBound...]
            } else {
                // Hold a split closing tag without buffering the reasoning block.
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

    /// Flushes a partial opening-tag prefix held in `pending` on premature EOF
    /// without leaking buffered reasoning content when inside a `<think>` block.
    mutating func flushPendingText(emit: (TranslationStreamEvent) -> Void) {
        guard !inside, !pending.isEmpty else { return }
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
