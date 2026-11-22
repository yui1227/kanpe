import Foundation

struct LLMConfig: Sendable {
    var backend: LLMBackend
    var baseURL: String
    var model: String
    var systemPrompt: String
    var glossary: String

    var fullSystemPrompt: String {
        let g = glossary.trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty ? systemPrompt : systemPrompt + "\n\n專有名詞對照（原文=譯文）：\n" + g
    }

    var cacheKey: String { "\(backend.rawValue)|\(model)|\(fullSystemPrompt.hashValue)" }
}

enum LLMError: LocalizedError {
    case badURL(String)
    case http(Int, String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .badURL(let s):          return "伺服器網址無效：\(s)"
        case .http(let code, let b):  return "LLM 錯誤 \(code)：\(b.prefix(200))"
        case .emptyResponse:          return "模型沒有回傳內容"
        }
    }
}

/// 本地 LLM 翻譯（串流）。支援 Ollama 原生 API 與 OpenAI 相容 API。
enum LLMTranslator {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 120
        return URLSession(configuration: cfg)
    }()

    static func translate(text: String,
                          config: LLMConfig,
                          onPartial: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        switch config.backend {
        case .ollama:
            do {
                return try await ollama(text, config, think: false, onPartial)
            } catch LLMError.http(let code, let body) where code == 400 && body.lowercased().contains("think") {
                // 舊版 Ollama 或不支援 think 參數的模型：拿掉參數重試
                return try await ollama(text, config, think: nil, onPartial)
            }
        case .openAI:
            return try await openAI(text, config, onPartial)
        }
    }

    /// 先把模型載進記憶體並常駐（Ollama keep_alive = -1）
    static func prewarm(_ config: LLMConfig) async throws {
        switch config.backend {
        case .ollama:
            guard let url = URL(string: trimmedBase(config.baseURL) + "/api/generate") else {
                throw LLMError.badURL(config.baseURL)
            }
            _ = try await postData(url, ["model": config.model, "keep_alive": -1, "stream": false])
        case .openAI:
            guard let url = openAIURL(config.baseURL) else { throw LLMError.badURL(config.baseURL) }
            _ = try await postData(url, [
                "model": config.model,
                "messages": [["role": "user", "content": "hi"]],
                "max_tokens": 1,
                "stream": false,
            ])
        }
    }

    // MARK: - Ollama

    private static func ollama(_ text: String, _ c: LLMConfig, think: Bool?,
                               _ onPartial: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        guard let url = URL(string: trimmedBase(c.baseURL) + "/api/chat") else {
            throw LLMError.badURL(c.baseURL)
        }
        var body: [String: Any] = [
            "model": c.model,
            "messages": [
                ["role": "system", "content": c.fullSystemPrompt],
                ["role": "user", "content": text],
            ],
            "stream": true,
            "keep_alive": -1,
            "options": ["temperature": 0.2],
        ]
        if let think { body["think"] = think }

        let bytes = try await postStream(url, body)
        var full = ""
        for try await line in bytes.lines {
            guard let obj = json(line) else { continue }
            if let err = obj["error"] as? String { throw LLMError.http(500, err) }
            if let msg = obj["message"] as? [String: Any],
               let piece = msg["content"] as? String, !piece.isEmpty {
                full += piece
                await onPartial(stripThinking(full))
            }
            if obj["done"] as? Bool == true { break }
        }
        return try finalize(full)
    }

    // MARK: - OpenAI 相容（LM Studio、mlx_lm.server、llama.cpp server…）

    private static func openAI(_ text: String, _ c: LLMConfig,
                               _ onPartial: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        guard let url = openAIURL(c.baseURL) else { throw LLMError.badURL(c.baseURL) }
        let body: [String: Any] = [
            "model": c.model,
            "messages": [
                ["role": "system", "content": c.fullSystemPrompt],
                ["role": "user", "content": text],
            ],
            "stream": true,
            "temperature": 0.2,
        ]
        let bytes = try await postStream(url, body)
        var full = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let obj = json(payload),
                  let choices = obj["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any],
                  let piece = delta["content"] as? String, !piece.isEmpty else { continue }
            full += piece
            await onPartial(stripThinking(full))
        }
        return try finalize(full)
    }

    // MARK: - HTTP helpers

    private static func makeRequest(_ url: URL, _ body: [String: Any]) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    private static func postStream(_ url: URL, _ body: [String: Any]) async throws -> URLSession.AsyncBytes {
        let (bytes, resp) = try await session.bytes(for: makeRequest(url, body))
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var text = ""
            for try await line in bytes.lines {
                text += line
                if text.count > 2000 { break }
            }
            throw LLMError.http(http.statusCode, errorMessage(text))
        }
        return bytes
    }

    private static func postData(_ url: URL, _ body: [String: Any]) async throws -> Data {
        let (data, resp) = try await session.data(for: makeRequest(url, body))
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LLMError.http(http.statusCode, errorMessage(String(decoding: data, as: UTF8.self)))
        }
        return data
    }

    private static func errorMessage(_ raw: String) -> String {
        guard let obj = json(raw) else { return raw }
        if let e = obj["error"] as? String { return e }
        if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
        return raw
    }

    private static func trimmedBase(_ s: String) -> String {
        var b = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while b.hasSuffix("/") { b.removeLast() }
        return b
    }

    private static func openAIURL(_ base: String) -> URL? {
        let b = trimmedBase(base)
        return URL(string: b.hasSuffix("/v1") ? b + "/chat/completions" : b + "/v1/chat/completions")
    }

    private static func json(_ s: String) -> [String: Any]? {
        guard let d = s.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    private static func finalize(_ full: String) throws -> String {
        let result = stripThinking(full)
        if result.isEmpty { throw LLMError.emptyResponse }
        return result
    }

    /// 去掉推理模型的 <think>…</think>（沒關閉的話後面全部隱藏）
    static func stripThinking(_ s: String) -> String {
        var out = s
        while let start = out.range(of: "<think>") {
            if let end = out.range(of: "</think>", range: start.upperBound..<out.endIndex) {
                out.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                out.removeSubrange(start.lowerBound..<out.endIndex)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
