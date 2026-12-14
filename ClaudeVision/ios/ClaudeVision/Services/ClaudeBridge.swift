import Foundation
import AVFoundation
import Network

/// Bridges the iOS app to either:
/// - Channel mode (WebSocket → Claude Code session, uses ALL your MCP tools + skills)
/// - Gateway mode (REST → standalone gateway server, uses Claude API)
///
/// Channel mode is the default and preferred mode.
class ClaudeBridge: NSObject, ObservableObject, URLSessionWebSocketDelegate {
    @Published var isConnected: Bool = false
    @Published var mode: ConnectionMode = .channel

    enum ConnectionMode: String {
        case channel  // WebSocket → Claude Code session
        case gateway  // REST → gateway server (fallback)
    }

    // Callbacks
    var onReply: ((String, String?) -> Void)?    // (text, audioURL?)
    var onStatus: ((String) -> Void)?
    var onThinking: ((String) -> Void)?
    var onDisconnect: (() -> Void)?

    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    /// Settings as saved (home host + optional away host).
    private var baseConfig: ClaudeConfig
    /// Settings pointed at whichever host is in use right now.
    private var config: ClaudeConfig
    /// "home" or "away", for the UI.
    @Published var activeRoute: String = "home"
    private var conversationId: String?
    private var reconnectAttempts = 0
    private let maxReconnectAttempts = 8
    private var isManualDisconnect = false
    private var reconnectPending = false
    private let pathMonitor = NWPathMonitor()
    private var lastPathKind: String?
    private var pingTimer: Timer?

    init(config: ClaudeConfig) {
        self.baseConfig = config
        self.config = config
        super.init()
        startPathMonitor()
    }

    deinit { pathMonitor.cancel() }

    /// Leaving home (Wi-Fi → cellular) or coming back makes the old address
    /// wrong, so reconnect and let selectHost() pick home or away again.
    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let kind: String
            if path.status != .satisfied { kind = "none" }
            else if path.usesInterfaceType(.wifi) { kind = "wifi" }
            else if path.usesInterfaceType(.cellular) { kind = "cellular" }
            else { kind = "other" }
            DispatchQueue.main.async {
                guard let self else { return }
                let previous = self.lastPathKind
                self.lastPathKind = kind
                guard let previous, previous != kind, kind != "none",
                      !self.isManualDisconnect, self.webSocket != nil else { return }
                print("[Bridge] Network changed \(previous) → \(kind); reconnecting")
                self.reconnectAttempts = 0
                self.isConnected = false
                self.openWebSocket()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "visionclaude.path"))
    }

    func updateConfig(_ config: ClaudeConfig) {
        self.baseConfig = config
        self.config = config
    }

    // MARK: - Home / away host selection

    /// Quick reachability probe of the channel server's /health endpoint.
    private static func probe(_ config: ClaudeConfig, timeout: TimeInterval = 2.5) async -> Bool {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, response) = try await session.data(from: config.healthURL)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code != 200 { print("[Bridge] Probe \(config.cleanHost): HTTP \(code)") }
            return code == 200
        } catch {
            let ns = error as NSError
            print("[Bridge] Probe \(config.cleanHost) failed: \(ns.domain) \(ns.code) \(ns.localizedDescription)")
            return false
        }
    }

    /// Picks the host to use: home when it answers, otherwise the away host
    /// (e.g. the Mac's Tailscale name). Both are probed at the same time.
    private func selectHost() async -> ClaudeConfig {
        let base = baseConfig
        guard base.awayHostIsUsable else { return base }
        guard base.hostIsUsable else {
            await MainActor.run { self.activeRoute = "away" }
            return base.using(host: base.cleanAwayHost)
        }
        let away = base.using(host: base.cleanAwayHost)
        async let homeOK = Self.probe(base)
        async let awayOK = Self.probe(away)
        let (h, a) = await (homeOK, awayOK)
        let useAway = !h && a
        print("[Bridge] Host probe: home=\(h) away=\(a) → \(useAway ? "away" : "home")")
        await MainActor.run { self.activeRoute = useAway ? "away" : "home" }
        return useAway ? away : base
    }

    // MARK: - Channel Mode (WebSocket)

    func connectWebSocket() {
        isManualDisconnect = false
        reconnectAttempts = 0
        openWebSocket()
    }

    /// Chooses home/away, then opens the socket. Used for first connect and reconnects.
    private func openWebSocket() {
        guard baseConfig.anyHostIsUsable else {
            print("[Bridge] Not connecting: host not set to the Mac")
            onStatus?("host_not_set")
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let chosen = await self.selectHost()
            guard !self.isManualDisconnect else { return }
            self.config = chosen
            self.openWebSocket(to: chosen)
        }
    }

    private func openWebSocket(to config: ClaudeConfig) {
        webSocket?.cancel(with: .goingAway, reason: nil)
        urlSession?.invalidateAndCancel()
        guard config.hostIsUsable else {
            print("[Bridge] Not connecting: host not set to the Mac")
            onStatus?("host_not_set")
            return
        }
        let wsURL = config.wsURL
        print("[Bridge] Connecting WebSocket to ws://\(config.cleanHost):\(config.safePort)/ws")  // token not logged

        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        self.urlSession = session
        var request = URLRequest(url: wsURL)
        if !config.trimmedToken.isEmpty {
            request.setValue("Bearer \(config.trimmedToken)", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: request)
        self.webSocket = task
        task.resume()
        receiveMessage(on: task)
    }

    func disconnect() {
        isManualDisconnect = true
        pingTimer?.invalidate()
        pingTimer = nil
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        isConnected = false
        onDisconnect?()
    }

    private func receiveMessage(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleWebSocketMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        self.handleWebSocketMessage(text)
                    }
                @unknown default:
                    break
                }
                self.receiveMessage(on: task) // Keep listening
            case .failure(let error):
                print("[Bridge] WebSocket receive error: \(error)")
                DispatchQueue.main.async {
                    guard task === self.webSocket else { return }  // an old socket we replaced
                    self.isConnected = false
                    self.attemptReconnect()
                }
            }
        }
    }

    private func handleWebSocketMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch type {
            case "status":
                let status = json["status"] as? String ?? ""
                print("[Bridge] Status: \(status)")
                if status == "connected" {
                    self.isConnected = true
                    self.reconnectAttempts = 0
                    self.startPingTimer()
                }
                self.onStatus?(status)

            case "reply":
                let replyText = json["text"] as? String ?? ""
                let audioUrl = json["audio_url"] as? String
                let fullAudioUrl: String?
                if let audioPath = audioUrl {
                    // The server requires the channel token for /files/ too.
                    var comps = URLComponents(string: "http://\(self.config.cleanHost):\(self.config.safePort)\(audioPath)")
                    if !self.config.trimmedToken.isEmpty {
                        let existing = comps?.queryItems ?? []
                        comps?.queryItems = existing + [URLQueryItem(name: "token", value: self.config.trimmedToken)]
                    }
                    fullAudioUrl = comps?.url?.absoluteString
                } else {
                    fullAudioUrl = nil
                }
                print("[Bridge] Reply: \(replyText.prefix(80))...")
                self.onReply?(replyText, fullAudioUrl)

            case "thinking":
                let thinkText = json["text"] as? String ?? ""
                self.onThinking?(thinkText)

            default:
                break
            }
        }
    }

    // MARK: - Send Messages

    /// Send text + optional image via WebSocket (channel mode)
    func sendMessage(text: String, image: Data? = nil, source: String = "iphone") {
        guard mode == .channel else {
            // Fallback to REST
            Task { try? await chatREST(text: text, images: image.map { [$0] } ?? []) }
            return
        }

        var payload: [String: Any] = [
            "id": "ios-\(Date().timeIntervalSince1970)",
            "text": text,
            "source": source,
        ]

        if let imageData = image {
            payload["image"] = imageData.base64EncodedString()
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        webSocket?.send(.string(jsonString)) { error in
            if let error {
                print("[Bridge] WebSocket send error: \(error)")
            }
        }

        print("[Bridge] Sent: \"\(text.prefix(60))\" source=\(source) image=\(image != nil)")
    }

    /// Upload image via HTTP multipart (for large images, avoids base64 bloat over WS)
    /// Tell the server about a request the phone answered itself (Home Assistant fast path),
    /// so it lands in the shared activity log. Best effort; failures are ignored.
    func logLocalExchange(heard: String, said: String) {
        var request = URLRequest(url: config.baseURL.appendingPathComponent("log"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        if !config.trimmedToken.isEmpty {
            request.setValue("Bearer \(config.trimmedToken)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["heard": heard, "said": said, "via": "home assistant"])
        URLSession.shared.dataTask(with: request).resume()
    }

    func uploadImage(text: String, image: Data, source: String = "iphone") async throws {
        let url = config.baseURL.appendingPathComponent("upload")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if !config.trimmedToken.isEmpty {
            request.setValue("Bearer \(config.trimmedToken)", forHTTPHeaderField: "Authorization")
        }

        let boundary = "VisionClaude-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        let fields: [(String, String)] = [
            ("id", "ios-\(Date().timeIntervalSince1970)"),
            ("text", text),
            ("source", source),
        ]
        for (key, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"image\"; filename=\"frame.jpg\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(image)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        request.httpBody = body

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 204 else {
            throw ClaudeBridgeError.serverError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Upload failed")
        }
        print("[Bridge] Uploaded \(source) image (\(image.count / 1024)KB)")
    }

    /// Send a short glasses video clip, tagged with the sentence that triggered it.
    func uploadClip(for spokenText: String, video: Data, source: String = "rayban") async throws {
        let url = config.baseURL.appendingPathComponent("clip")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        if !config.trimmedToken.isEmpty {
            request.setValue("Bearer \(config.trimmedToken)", forHTTPHeaderField: "Authorization")
        }
        let boundary = "VisionClaude-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        for (key, value) in [("for", spokenText), ("source", source)] {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"video\"; filename=\"clip.mp4\"\r\nContent-Type: video/mp4\r\n\r\n".data(using: .utf8)!)
        body.append(video)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 204 else {
            throw ClaudeBridgeError.serverError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Clip upload failed")
        }
        print("[Bridge] Uploaded clip (\(video.count / 1024)KB)")
    }

    // MARK: - Gateway Mode (REST fallback)

    func chatREST(text: String, images: [Data] = []) async throws -> ChatResponse {
        let base64Images = images.map { $0.base64EncodedString() }
        let request = ChatRequest(text: text, images: base64Images, conversation_id: conversationId)

        var urlRequest = URLRequest(url: config.chatURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.timeoutInterval = 60
        urlRequest.httpBody = try JSONEncoder().encode(request)

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw ClaudeBridgeError.serverError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, message: body)
        }

        let chatResponse = try JSONDecoder().decode(ChatResponse.self, from: data)
        conversationId = chatResponse.conversation_id
        return chatResponse
    }

    func checkHealth() async throws -> HealthResponse {
        let url = await selectHost().healthURL
        let (data, _) = try await URLSession.shared.data(from: url)
        return try JSONDecoder().decode(HealthResponse.self, from: data)
    }

    // MARK: - Reconnection

    private func attemptReconnect() {
        guard !reconnectPending else { return }  // receive failure and close both report the same drop
        guard !isManualDisconnect, reconnectAttempts < maxReconnectAttempts else {
            print("[Bridge] Giving up reconnection after \(reconnectAttempts) attempts")
            return
        }
        reconnectAttempts += 1
        let delay = min(Double(reconnectAttempts) * 2.0, 10.0)
        print("[Bridge] Reconnecting in \(delay)s (attempt \(reconnectAttempts))")
        reconnectPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.reconnectPending = false
            guard !self.isManualDisconnect else { return }
            self.openWebSocket()  // re-picks home/away, so moving between networks recovers
        }
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let task = self?.webSocket else { return }
            task.sendPing { error in
                guard let error else { return }
                print("[Bridge] Ping failed: \(error)")
                DispatchQueue.main.async {
                    guard let self, task === self.webSocket else { return }
                    self.isConnected = false
                    self.attemptReconnect()
                }
            }
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol proto: String?) {
        print("[Bridge] WebSocket opened")
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        print("[Bridge] WebSocket closed: \(closeCode)")
        DispatchQueue.main.async { [weak self] in
            guard let self, webSocketTask === self.webSocket else { return }
            self.isConnected = false
            self.attemptReconnect()
        }
    }

    func resetConversation() {
        conversationId = nil
    }
}

enum ClaudeBridgeError: LocalizedError {
    case invalidResponse
    case serverError(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Invalid response from server"
        case .serverError(let code, let message):
            return "Server error (\(code)): \(message)"
        }
    }
}
