import Foundation

/// Sends a turn to a Claude Code session on a computer on the same Wi-Fi (see `pc/` in the repo).
/// The session keeps its own context, so there is no history here.
struct PC {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "PC: \(message)" }
    }

    let address: String
    let token: String
    let language: Language

    static let port = 8787

    /// `192.168.1.20`, `my-mac.local:8787` or a full `http://` URL.
    static func url(_ address: String, path: String) -> URL? {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        if !base.contains("://") { base = "http://" + base }
        guard var parts = URLComponents(string: base) else { return nil }
        if parts.port == nil { parts.port = port }
        parts.path = path
        return parts.url
    }

    /// One user turn. Claude Code may answer in several parts (say "on it", then the result); `onText` gets each.
    func reply(text: String, image: Data?, onText: @escaping @MainActor (String) -> Void) async throws -> String {
        guard let url = Self.url(address, path: "/message") else { throw Failure(message: "no address set") }
        var body: [String: Any] = ["text": text, "language": language.rawValue]
        if let image { body["image"] = image.base64EncodedString() }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // Idle time between lines; the computer sends a blank line every few seconds while Claude works.
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Bearer \(token.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status != 200 {
            var raw = ""
            for try await line in bytes.lines { raw += line }
            throw Failure(message: status == 401 ? "wrong token" : "\(status) \(raw)")
        }

        var full = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            if let error = event["error"] as? String { throw Failure(message: error) }
            if let t = event["text"] as? String, !t.isEmpty {
                let part = full.isEmpty ? t : " " + t
                full += part
                await onText(part)
            }
            if event["done"] as? Bool == true { break }
        }
        return full
    }
}
