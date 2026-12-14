import Foundation
import Security

/// Fast path for plain home commands ("turn off desk lamp").
///
/// Each sentence first goes to Home Assistant's built-in Assist agent, which
/// matches commands against device names locally in well under a second. If it
/// recognizes and handles the sentence, that's the answer. If it doesn't
/// (no match, unknown device, error, timeout), the caller sends the sentence to
/// Claude instead, with the glasses image, so "turn off that lamp" still works.
struct HomeAssistantClient {
    struct Result {
        let speech: String
    }

    /// Sentences that point at something ("turn that off", "lights in here",
    /// "this is the floor lamp") need the glasses image, so they skip the fast
    /// path and go straight to Claude.
    /// Questions about the user's own life ("what time is my dentist appointment") go to Claude: Home Assistant's
    /// matcher is fuzzy and answers those with the current time.
    static func isPersonalQuestion(_ text: String) -> Bool {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        guard let first = words.first else { return false }
        let questionStarts: Set<String> = ["what", "what's", "whats", "when", "when's", "where", "where's", "who",
            "who's", "why", "how", "how's", "is", "are", "do", "does", "did", "will", "can", "should", "which", "am"]
        let isQuestion = questionStarts.contains(first) || text.trimmingCharacters(in: .whitespaces).hasSuffix("?")
        guard isQuestion else { return false }
        let personal: Set<String> = ["my", "i", "i'm", "me", "game", "practice", "schedule", "calendar", "shift",
            "work", "working", "class", "school", "meeting", "event", "appointment", "tomorrow", "tonight",
            "week", "weekend", "email", "text", "texts", "reminder", "reminders", "plex", "movie", "show"]
        return !Set(words).isDisjoint(with: personal)
    }

    /// Narrower than needsVision: only phrases that clearly point at something in view,
    /// so the camera turns on by itself for "turn off that lamp" but not "is it going to rain".
    static func pointsAtSomething(_ text: String) -> Bool {
        let words = text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty }
        let strong: Set<String> = ["this", "these", "those", "look", "looking", "see", "seeing", "remember"]
        if !Set(words).isDisjoint(with: strong) { return true }
        // Shop inspections: starting a car (read the repair order) and calling out damage
        // should come with a photo without the technician having to double-press.
        let shop: Set<String> = ["inspection", "inspect", "ro", "order"]
        if !Set(words).isDisjoint(with: shop) || wantsClip(text) { return true }
        let things: Set<String> = ["lamp", "light", "lights", "thing", "one", "device", "speaker", "tv", "switch", "plug", "room"]
        for (i, w) in words.enumerated() where w == "that" && i + 1 < words.count && things.contains(words[i + 1]) {
            return true
        }
        return words.contains("here") && words.contains("in")
    }

    /// Shop inspections: the technician called out a failed part ("bushing is torn") or asked
    /// for a video ("video that", "record this"). These get a photo right away plus a short
    /// clip from the glasses camera.
    static func wantsClip(_ text: String) -> Bool {
        let words = Set(text.lowercased()
            .components(separatedBy: CharacterSet.letters.union(CharacterSet(charactersIn: "'")).inverted)
            .filter { !$0.isEmpty })
        let failure: Set<String> = [
            "ripped", "torn", "tore", "leak", "leaking", "leaks", "seeping", "cracked", "cracking",
            "broken", "worn", "bent", "rusted", "damaged", "missing", "loose", "play", "dry", "rotted",
            "seized", "bulging", "chewed",
            "video", "record", "film", "clip"]
        return !words.isDisjoint(with: failure)
    }

    static func needsVision(_ text: String) -> Bool {
        let words = Set(text.lowercased()
            .components(separatedBy: CharacterSet.letters.inverted)
            .filter { !$0.isEmpty })
        let pointing: Set<String> = ["this", "that", "these", "those", "here", "it", "them", "there", "remember"]
        return !words.isDisjoint(with: pointing)
    }

    let baseURL: URL
    let token: String
    var timeout: TimeInterval = 2.5

    /// Returns the spoken reply when Home Assistant handled the sentence,
    /// or nil when Claude should take it.
    func handle(_ text: String) async -> Result? {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/conversation/process"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "text": text,
            "language": "en",
            // The built-in agent only: local intent matching, no LLM, so it's fast
            // and says "no match" instead of guessing.
            "agent_id": "conversation.home_assistant",
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                print("[HA] HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0) in \(ms) ms → Claude")
                return nil
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let resp = json["response"] as? [String: Any],
                  let type = resp["response_type"] as? String else { return nil }
            let speech = ((resp["speech"] as? [String: Any])?["plain"] as? [String: Any])?["speech"] as? String ?? ""
            if type == "action_done" || type == "query_answer" {
                print("[HA] \(type) in \(ms) ms")
                return Result(speech: speech.isEmpty ? "Done." : speech)
            }
            let code = (resp["data"] as? [String: Any])?["code"] as? String ?? type
            print("[HA] not handled (\(code)) in \(ms) ms → Claude")
            return nil
        } catch {
            let ns = error as NSError
            print("[HA] \(ns.domain) \(ns.code) after \(Int(Date().timeIntervalSince(started) * 1000)) ms → Claude")
            return nil
        }
    }
}

/// The Home Assistant token lives in the iOS Keychain, not in UserDefaults.
enum HomeAssistantToken {
    private static let service = "visionclaude.homeassistant"
    private static let account = "token"

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ token: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
