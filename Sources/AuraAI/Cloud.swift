import Foundation

protocol CloudInference: Sendable {
    func run(prompt: String, settings: AISettings, key: String, image: Data?,
             emit: @Sendable (String) throws -> Void) async throws -> AIUsage?
}

struct CloudStatus: LocalizedError {
    let code: Int
    var errorDescription: String? {
        switch code {
        case 401, 403: "Провайдер отклонил ключ или доступ к модели (HTTP \(code))."
        case 429: "Превышен лимит провайдера. Проверьте квоту API."
        default: "Провайдер отклонил запрос (HTTP \(code)). Проверьте модель и параметры."
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Never supply unrelated browser/system-auth credentials to an API.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

struct CloudAPI: CloudInference {
    var configuration: @Sendable () -> URLSessionConfiguration = { .ephemeral }

    static func mime(_ image: Data, settings: AISettings) throws -> String {
        guard image.count <= 8 * 1024 * 1024, settings.supportsImages else {
            throw AIError("Нужны модель с поддержкой изображений и файл до 8 МБ.")
        }
        if image.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) { return "image/png" }
        if image.starts(with: [255, 216, 255]) { return "image/jpeg" }
        throw AIError("Выберите PNG или JPEG.")
    }

    static func request(prompt: String, settings: AISettings, key: String, image: Data?) throws -> URLRequest {
        guard let url = settings.cloudURL, settings.validCloudSettings else { throw AIError.settings }
        guard MacKeychain.valid(key) else { throw AIError.key }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        var body: [String: Any] = ["model": settings.model, "stream": true, "store": false]
        let openAI = settings.provider == .openAI
        var parts: [[String: Any]] = [["type": openAI ? "input_text" : "text", "text": prompt]]
        if let image {
            let mime = try Self.mime(image, settings: settings)
            let source = "data:\(mime);base64,\(image.base64EncodedString())"
            if openAI { parts.append(["type": "input_image", "image_url": source]) }
            else { parts.append(["type": "image_url", "image_url": ["url": source]]) }
        }
        if openAI {
            body["input"] = [["role": "user", "content": parts]]
            body["max_output_tokens"] = settings.maxOutputTokens
            if settings.model.hasPrefix("gpt-5.4-mini") {
                body["reasoning"] = ["effort": "none"]
                body["temperature"] = settings.temperature
            } else if settings.model.hasPrefix("gpt-4") {
                body["temperature"] = settings.temperature
            }
        } else {
            let content: Any = image == nil ? prompt as Any : parts as Any
            body["messages"] = [["role": "user", "content": content]]
            body["stream_options"] = ["include_usage": true]
            body["max_tokens"] = settings.maxOutputTokens
            body["temperature"] = settings.temperature
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func run(prompt: String, settings: AISettings, key: String, image: Data?,
             emit: @Sendable (String) throws -> Void) async throws -> AIUsage? {
        let request = try Self.request(prompt: prompt, settings: settings, key: key, image: image)
        let config = configuration()
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpAdditionalHeaders = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw AIError.response }
        guard http.statusCode == 200 else { throw CloudStatus(code: http.statusCode) }
        guard http.mimeType?.lowercased() == "text/event-stream" else { throw AIError.response }
        var decoder = EventDecoder(settings: settings)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            if let delta = try decoder.consume(line) { try emit(delta) }
            if decoder.finished { return decoder.usage }
        }
        throw AIError.response
    }
}

/// Handles the single-line SSE data fields emitted by Responses and Chat Completions.
struct EventDecoder {
    let settings: AISettings
    private(set) var finished = false
    private(set) var usage: AIUsage?

    mutating func consume(_ line: String) throws -> String? {
        guard !finished, line.hasPrefix("data:") else { return nil }
        let value = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.provider == .compatible && value == "[DONE]" { finished = true; return nil }
        guard value.utf8.count <= 4_194_304,
              let event = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any],
              event["error"] as? [String: Any] == nil else { throw AIError.response }
        if settings.provider == .openAI {
            switch event["type"] as? String {
            case "response.output_text.delta", "response.refusal.delta": return event["delta"] as? String
            case "response.completed":
                guard let response = event["response"] as? [String: Any] else { throw AIError.response }
                usage = parseUsage(response["usage"], input: "input_tokens", output: "output_tokens")
                finished = true
            case "error", "response.failed", "response.incomplete": throw AIError.response
            default: break
            }
            return nil
        }
        if let stats = parseUsage(event["usage"], input: "prompt_tokens", output: "completion_tokens") { usage = stats }
        let choice = (event["choices"] as? [[String: Any]])?.first
        if let reason = choice?["finish_reason"] as? String, reason != "stop" { throw AIError.response }
        return (choice?["delta"] as? [String: Any])?["content"] as? String
    }

    private func parseUsage(_ value: Any?, input: String, output: String) -> AIUsage? {
        guard let fields = value as? [String: Any], let sent = fields[input] as? Int,
              let received = fields[output] as? Int, (1...10_000_000).contains(sent),
              (0...10_000_000).contains(received) else { return nil }
        return AIUsage(input: sent, output: received, settings: settings)
    }
}
