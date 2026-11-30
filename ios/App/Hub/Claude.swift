import Foundation
import HubKit
import UIKit

// The watch's Claude app (the chats app in assistant mode, like Gemini). The user's own Anthropic API key
// (platform.claude.com), streamed answers word by word into the watch's bubbles. Raw HTTP: there is no Swift SDK.

@MainActor @Observable final class ClaudeService: WatchService {
    static let app = "Claude"
    static let defaultModel = "claude-opus-5-5", defaultEffort = Effort.low
    static let models = ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
    /// The page's pickers.
    var model = UserDefaults.standard.string(forKey: "claude-model") ?? ClaudeService.defaultModel {
        didSet { UserDefaults.standard.set(model, forKey: "claude-model") }
    }
    var effort = UserDefaults.standard.string(forKey: "claude-effort").flatMap(Effort.init) ?? ClaudeService.defaultEffort {
        didSet { UserDefaults.standard.set(effort.rawValue, forKey: "claude-effort") }
    }

    /// `output_config.effort`: how much Claude thinks before and while it answers.
    enum Effort: String, CaseIterable, Identifiable {
        case low, medium, high
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
    }

    var status: String?
    private var answering: Task<Void, Never>?
    private var asking: String?

    /// A conversation kept on the phone (the last 3); its id is the watch's row id.
    struct Convo: Codable { var id: UInt8; var turns: [Turn] }
    struct Turn: Codable { var user: Bool; var text: String }
    private static let key = "claude-convos", keep = 3, newChat: UInt8 = 1
    /// newest first
    private var convos: [Convo] = (UserDefaults.standard.data(forKey: key))
        .flatMap { try? JSONDecoder().decode([Convo].self, from: $0) } ?? []
    /// the conversation answers go to (nil: the watch's New chat, made on its first question)
    private var current: UInt8?

    func receive(_ m: Data) {
        guard let ask = ChatsProto.parse(m) else { return }
        switch ask {
        case .ready: send(list())
        case .open(let id):
            current = id == Self.newChat ? nil : id
            if let c = convos.first(where: { $0.id == id }) { send(chat(c)) }
            else { send([ChatsProto.open(Self.newChat, title: "Claude")]) }
        case .send(let id, let text):
            // the watch asks again when it heard nothing for a while: the same question still being answered is kept
            if text == asking, answering != nil { return send(ChatsProto.quick(GeminiProto.prompts)) }
            if id != Self.newChat, convos.contains(where: { $0.id == id }) { current = id }
            answering?.cancel()
            asking = text
            answering = Task { await answer(text); self.answering = nil; self.asking = nil }
        case .remove(let id):
            // a conversation deleted on the watch
            convos.removeAll { $0.id == id }
            if current == id { current = nil }
            save()
            send(list())
        case .tap, .credit, .stop, .filter, .react, .replyTo, .delete: break
        }
    }

    /// The page's "Check the key": the chosen model's card, which costs nothing.
    func check() async {
        status = nil
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models/\(model)")!)
        req.timeoutInterval = 15
        authorize(&req)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            status = code == 200 ? "The key works: \(model)." : "Claude \(code): \(Self.reason(data))"
        } catch { status = error.localizedDescription }
    }

    private func authorize(_ req: inout URLRequest) {
        req.setValue(Secrets.claudeKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    }

    private static func reason(_ data: Data) -> String {
        ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
            ?? "the request was refused"
    }

    private func send(_ msgs: [Data]) { Task { try? await Hub.shared.send(Self.app, msgs) } }

    private func list() -> [Data] {
        var new = ChatsProto.Row(id: Self.newChat, name: "New chat", preview: "Ask anything")
        new.isNew = true // the watch's + button
        var rows = [new]
        for c in convos {
            rows.append(.init(id: c.id, name: c.turns.first { $0.user }?.text ?? "Chat",
                              preview: c.turns.last { !$0.user }?.text ?? ""))
        }
        return ChatsProto.list(rows) + ChatsProto.quick(GeminiProto.prompts)
    }

    /// `H` and the conversation's last 10 bubbles.
    private func chat(_ c: Convo) -> [Data] {
        let bubbles = c.turns.flatMap { t in ChatsProto.chunks(GeminiProto.clean(t.text), GeminiProto.bubble).map { (me: t.user, kind: ChatsProto.plain, text: $0) } }
        return ChatsProto.chat(c.id, title: "Claude", Array(bubbles.suffix(10)))
    }

    private func save() {
        if let d = try? JSONEncoder().encode(convos) { UserDefaults.standard.set(d, forKey: Self.key) }
    }

    private func answer(_ prompt: String) async {
        // the answer may take a while; iOS gives a woken app a few seconds unless it asks for more
        let bg = UIApplication.shared.beginBackgroundTask(withName: "claude")
        defer { UIApplication.shared.endBackgroundTask(bg) }
        var s = GeminiProto.Streamer()
        // the conversation, moved to the front (a new one for New chat; the oldest beyond 3 goes)
        var c: Convo
        if let id = current, let i = convos.firstIndex(where: { $0.id == id }) {
            c = convos.remove(at: i)
        } else {
            let used = Set(convos.map(\.id))
            c = Convo(id: (2...250).map(UInt8.init).first { !used.contains($0) } ?? 2, turns: [])
        }
        let fresh = c.turns.isEmpty
        c.turns.append(Turn(user: true, text: prompt))
        convos.insert(c, at: 0)
        convos = Array(convos.prefix(Self.keep))
        current = c.id
        save()
        do {
            // the watch hears at once that the phone has it: a New chat takes its id, else a harmless Q
            if fresh { try await Hub.shared.send(Self.app, chat(c)) }
            else { try await Hub.shared.send(Self.app, ChatsProto.quick(GeminiProto.prompts)) }
            guard !Secrets.claudeKey.isEmpty else {
                try await Hub.shared.send(Self.app, s.feed("Add your Claude API key in CMFX on the iPhone."))
                return
            }
            var full = ""
            for try await piece in stream(c.turns) {
                full += piece
                try await Hub.shared.send(Self.app, s.feed(piece))
            }
            try await Hub.shared.send(Self.app, s.finish())
            if let i = convos.firstIndex(where: { $0.id == c.id }) {
                convos[i].turns.append(Turn(user: false, text: full.isEmpty ? "(no answer)" : full))
                convos[i].turns = Array(convos[i].turns.suffix(20))
                save()
            }
            // the list on the watch: this conversation first
            try? await Hub.shared.send(Self.app, list())
        } catch is CancellationError {
        } catch {
            status = error.localizedDescription
            try? await Hub.shared.send(Self.app, s.feed(" (error: \(error.localizedDescription))"))
        }
    }

    private func request(_ turns: [Turn]) -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            // a cost cap for a watch answer; thinking counts against it too
            "max_tokens": 4096,
            "stream": true,
            "thinking": ["type": "adaptive"],
            "output_config": ["effort": effort.rawValue],
            "system": "You answer on a small round watch. Answer in the user's language, in plain sentences, no markdown, no lists, no emoji. At most 60 words.",
            "messages": turns.map { ["role": $0.user ? "user" : "assistant", "content": $0.text] },
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        authorize(&req)
        // a declined question is re-run on another model in the same call; Haiku has no server-side fallback
        if !model.contains("haiku") {
            body["fallbacks"] = "default"
            req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return req
    }

    private func stream(_ turns: [Turn]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { c in
            let t = Task {
                do {
                    let (bytes, resp) = try await URLSession.shared.bytes(for: self.request(turns))
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    guard code == 200 else {
                        var data = Data()
                        for try await b in bytes {
                            data.append(b)
                            if data.count >= 4096 { break }
                        }
                        throw HubError.failed("Claude \(code): \(Self.reason(data))")
                    }
                    for try await line in bytes.lines {
                        switch ClaudeStream.parse(line) {
                        case .text(let piece)?: c.yield(piece)
                        case .refusal?: c.yield(" (Claude declined to answer this.)")
                        case .error(let m)?: throw HubError.failed("Claude: \(m)")
                        case nil: break
                        }
                    }
                    c.finish()
                } catch { c.finish(throwing: error) }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }
}
