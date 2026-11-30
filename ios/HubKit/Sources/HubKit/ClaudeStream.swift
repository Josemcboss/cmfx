import Foundation

/// One `data:` line of the Messages API's stream (server-sent events).
public enum ClaudeStream: Equatable {
    case text(String)
    /// stop_reason "refusal": Claude declined the question.
    case refusal
    case error(String)

    /// nil: nothing to show (thinking, pings, block starts and stops).
    public static func parse(_ line: String) -> ClaudeStream? {
        guard line.hasPrefix("data: "),
              let j = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any]
        else { return nil }
        let delta = j["delta"] as? [String: Any]
        switch j["type"] as? String {
        case "content_block_delta" where delta?["type"] as? String == "text_delta":
            return (delta?["text"] as? String).map { .text($0) }
        case "message_delta" where delta?["stop_reason"] as? String == "refusal":
            return .refusal
        case "error":
            return .error((j["error"] as? [String: Any])?["message"] as? String ?? "stream error")
        default:
            return nil
        }
    }
}
