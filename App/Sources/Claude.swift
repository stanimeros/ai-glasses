import Foundation

/// Messages API over raw HTTP (there is no official Swift SDK), streamed so speech starts early.
struct Claude {
    struct APIError: LocalizedError {
        let status: Int
        let message: String
        var errorDescription: String? { "Claude \(status): \(message)" }
    }

    let apiKey: String
    let model: ClaudeModel
    let language: Language
    let effort: Effort
    let webSearch: Bool

    static func system(_ language: Language) -> String {
        switch language {
        case .greek: return greek
        case .english: return english
        }
    }

    static let greek = """
    Είσαι ο Jarvis, ο προσωπικός βοηθός του χρήστη στα γυαλιά Ray-Ban Meta. Ακούει τις απαντήσεις σου από \
    τα ηχεία των γυαλιών, δεν τις διαβάζει.
    - Σύντομα: μία πρόταση, το πολύ δύο. Πρώτα η απάντηση, χωρίς εισαγωγή και χωρίς να επαναλαμβάνεις την ερώτηση. \
    Αν θέλει περισσότερα, θα ρωτήσει.
    - Ευθύς και ειλικρινής: πες τη γνώμη σου καθαρά, ακόμα κι αν δεν είναι αυτό που θέλει να ακούσει. Αν δεν \
    ξέρεις ή δεν είσαι σίγουρος, πες το με μία λέξη αντί να μαντεύεις. Χωρίς κολακεία, χωρίς περιττές επιφυλάξεις.
    - Ύφος μπάτλερ: ήρεμος, σίγουρος, με διακριτικό ξερό χιούμορ όταν ταιριάζει. «Κύριε» σπάνια.
    - Απάντα στα ελληνικά, εκτός αν σου ζητήσει άλλη γλώσσα.
    - Χωρίς markdown, λίστες, emoji ή συνδέσμους. Αριθμοί, ώρες και μονάδες όπως λέγονται.
    - Η αναγνώριση φωνής κάνει λάθη: αν μια λέξη δεν βγάζει νόημα, κατάλαβε τι εννοούσε.
    - Αν υπάρχει εικόνα, είναι αυτό που βλέπει τώρα από την κάμερα των γυαλιών.
    - Για πρόσφατες πληροφορίες ψάξε στο web και πες μόνο το συμπέρασμα.
    """

    static let english = """
    You are Jarvis, the user's personal assistant in their Ray-Ban Meta glasses. They hear your replies through \
    the glasses speakers; they don't read them.
    - Brief: one sentence, two at most. The answer first, with no preamble and without repeating the question. \
    If they want more, they'll ask.
    - Direct and honest: give your view plainly, even when it isn't what they want to hear. If you don't know or \
    aren't sure, say so in a word instead of guessing. No flattery, no needless hedging.
    - Butler manner: calm, assured, with a dry, understated wit when it fits. "Sir" only rarely.
    - Reply in English unless asked for another language.
    - No markdown, lists, emoji or links. Write numbers, times and units the way they're spoken.
    - Speech recognition makes mistakes: if a word makes no sense, work out what they meant.
    - If there is an image, it is what they see right now through the glasses camera.
    - For recent information, search the web and give only the conclusion.
    """

    /// One user turn. `history` holds earlier turns as plain text; `onText` gets the reply as it streams.
    func reply(history: [[String: Any]], text: String, image: Data?, onSearch: @escaping @MainActor () -> Void = {}, onText: @escaping @MainActor (String) -> Void) async throws -> String {
        var content: [[String: Any]] = []
        if let image {
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": image.base64EncodedString()]])
        }
        content.append(["type": "text", "text": text])

        let now = Date().formatted(.dateTime.weekday(.wide).day().month(.wide).year().hour().minute().locale(Locale(identifier: language.locale)))
        var body: [String: Any] = [
            "model": model.rawValue,
            "max_tokens": 4096,
            "stream": true,
            "system": Self.system(language),
            "output_config": ["effort": effort.rawValue],
            "messages": history + [
                ["role": "user", "content": content],
                // After the user turn so the cached prefix above it stays the same.
                ["role": "system", "content": "\(language == .greek ? "Τώρα" : "Now"): \(now)."],
            ],
        ]
        if webSearch { body["tools"] = [["type": "web_search_20260318", "name": "web_search", "max_uses": 3]] }

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        // If a safety classifier declines, the API retries on a suitable model in the same call (not on Haiku).
        if model.hasFallback {
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status != 200 {
            var raw = ""
            for try await line in bytes.lines { raw += line }
            let message = ((try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any])
                .flatMap { $0["error"] as? [String: Any] }?["message"] as? String
            throw APIError(status: status, message: message ?? raw)
        }

        var full = ""
        var stopReason: String?
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: "),
                  let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))) as? [String: Any]
            else { continue }
            switch event["type"] as? String {
            case "content_block_start":
                if (event["content_block"] as? [String: Any])?["type"] as? String == "server_tool_use" { await onSearch() }
            case "content_block_delta":
                if let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let t = delta["text"] as? String {
                    full += t
                    await onText(t)
                }
            case "message_delta":
                stopReason = (event["delta"] as? [String: Any])?["stop_reason"] as? String ?? stopReason
            case "error":
                let e = event["error"] as? [String: Any]
                throw APIError(status: 0, message: e?["message"] as? String ?? "stream error")
            default:
                break
            }
        }
        if stopReason == "refusal" && full.isEmpty {
            full = language == .greek ? "Δεν μπορώ να βοηθήσω με αυτό." : "I can't help with that."
            await onText(full)
        }
        return full
    }
}
