import Foundation

/// Uses only the account catalog and public Responses endpoint; never uses an API-key fallback.
enum ChatGPTInferenceClient {
    static func selectedModel(_ catalog: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: catalog) as? [String: Any], let models = object["models"] as? [[String: Any]] else { throw ChatGPTError.noModel }
        let available = models.filter { $0["visibility"] as? String == "list" && $0["slug"] as? String != nil }
        // Prefer a cheaper model only when present in this account's eligible catalog.
        // Preserve server ordering within a tier; do not invent a model identifier.
        let ranked = available.enumerated().sorted { left, right in
            func rank(_ model: [String: Any]) -> Int {
                let slug = (model["slug"] as? String ?? "").lowercased()
                if slug.contains("nano") || slug.contains("luna") { return 0 }
                if slug.contains("mini") { return 1 }
                return 2
            }
            let a = rank(left.element), b = rank(right.element)
            return a == b ? left.offset < right.offset : a < b
        }
        guard let slug = ranked.first?.element["slug"] as? String, !slug.isEmpty else { throw ChatGPTError.noModel }
        return slug
    }
    struct StreamParser {
        private(set) var text = ""
        private(set) var completed = false
        private var dataLines: [String] = []
        private var eventBytes = 0
        mutating func consume(_ line: String) throws {
            if line.isEmpty {
                defer { dataLines = []; eventBytes = 0 }
                guard !dataLines.isEmpty else { return }
                let raw = dataLines.joined(separator: "\n")
                if raw == "[DONE]" { return }
                guard let bytes = raw.data(using: .utf8), let event = try JSONSerialization.jsonObject(with: bytes) as? [String: Any], let type = event["type"] as? String else { throw ChatGPTError.incomplete }
                switch type {
                case "response.output_text.delta":
                    guard !completed, let delta = event["delta"] as? String, text.utf8.count + delta.utf8.count <= 2_097_152 else { throw ChatGPTError.incomplete }
                    text += delta
                case "response.completed":
                    guard let response = event["response"] as? [String: Any], response["status"] as? String == "completed" else { throw ChatGPTError.incomplete }
                    completed = true
                case "error", "response.failed", "response.incomplete": throw ChatGPTError.requestFailed
                default: break
                }
            } else if line.hasPrefix("data:") {
                let value = String(line.dropFirst(5)).trimmingCharacters(in: .init(charactersIn: " "))
                eventBytes += value.utf8.count
                guard eventBytes <= 2_097_152 else { throw ChatGPTError.incomplete }
                dataLines.append(value)
            }
        }
        mutating func finish() throws -> String {
            if !dataLines.isEmpty { try consume("") }
            guard completed, !text.isEmpty else { throw ChatGPTError.incomplete }
            return text
        }
    }
    static func eligibleModel(token: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        request.timeoutInterval = 12
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (catalog, response) = try await ChatGPTAuthorization.network.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, catalog.count <= 2_097_152 else {
            throw ChatGPTError.requestFailed
        }
        return try selectedModel(catalog)
    }

    static func generate(token: String, prompt: String, instructions: String) async throws -> String {
        guard prompt.utf8.count + instructions.utf8.count < 1_048_576 else { throw ChatGPTError.requestFailed }
        let model = try await eligibleModel(token: token)
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/responses")!); request.httpMethod = "POST"; request.timeoutInterval = 120
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization"); request.setValue("application/json", forHTTPHeaderField: "Content-Type"); request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "input": [["role": "user", "content": prompt]], "instructions": instructions + "\nReturn only valid JSON.", "store": false, "stream": true])
        let (bytes, response) = try await ChatGPTAuthorization.network.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("text/event-stream") == true else { throw ChatGPTError.requestFailed }
        var parser = StreamParser(); var line = Data(); var total = 0
        for try await byte in bytes {
            try Task.checkCancellation(); total += 1
            guard total <= 8_388_608, line.count <= 2_097_152 else { throw ChatGPTError.incomplete }
            if byte == 10 {
                if line.last == 13 { line.removeLast() }
                guard let decoded = String(data: line, encoding: .utf8) else { throw ChatGPTError.incomplete }
                try parser.consume(decoded); line.removeAll(keepingCapacity: true)
            } else { line.append(byte) }
        }
        if !line.isEmpty {
            guard let decoded = String(data: line, encoding: .utf8) else { throw ChatGPTError.incomplete }
            try parser.consume(decoded)
        }
        let result = try parser.finish()
        guard let json = result.data(using: .utf8), (try? JSONSerialization.jsonObject(with: json, options: [.fragmentsAllowed])) != nil else { throw ChatGPTError.incomplete }
        return result
    }
}
