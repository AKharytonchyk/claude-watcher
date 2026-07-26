import Foundation

/// Details mined from a session's transcript (~/.claude/projects/<enc>/<id>.jsonl).
struct SessionDetail {
    var lastPrompt: String?    // user's most recent prompt
    var lastSaid: String?      // most recent assistant text
    var contextTokens: Int?    // most recent turn's context size (input + cache)
    var model: String?         // model of that turn
}

/// Reads transcript detail on demand, cached by file modification time so
/// repeatedly opening the menu doesn't re-parse an unchanged file.
final class TranscriptReader {
    private var cache: [String: (mtime: Date, size: Int, detail: SessionDetail)] = [:]
    /// Sessions already read in full once, so we never pay for it twice.
    private var fullyRead: Set<String> = []
    private static let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    /// Only the tail of a transcript is read. The entries we want are the most
    /// recent ones, and reading a long transcript whole is slow enough to stall
    /// the UI — splitting a 70 MB file into lines measures ~1.1s, and this runs
    /// on every refresh while a session is active. A single turn can append more
    /// than this (seen: 3.6 MB), so the window is not load-bearing: whatever the
    /// tail misses is carried over or read once in full (see `parse`).
    private static let tailBytes = 1 << 20   // 1 MiB

    func detail(for session: Session) -> SessionDetail {
        guard let url = transcriptURL(for: session) else { return SessionDetail() }
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = values?.contentModificationDate ?? .distantPast
        let size = values?.fileSize ?? 0
        let cached = cache[session.sessionId]
        if let cached, cached.mtime == mtime { return cached.detail }
        // Transcripts are appended to, so what we read before still holds. A file
        // that SHRANK was rewritten instead, and those values may be gone — drop
        // them and let it be read afresh.
        let rewritten = (cached?.size ?? 0) > size
        if rewritten { fullyRead.remove(session.sessionId) }
        let detail = parse(url, id: session.sessionId, size: size,
                           previous: rewritten ? nil : cached?.detail)
        cache[session.sessionId] = (mtime, size, detail)
        return detail
    }

    /// Claude Code stores transcripts under a folder that is the cwd with every
    /// non-alphanumeric character replaced by "-".
    private func transcriptURL(for session: Session) -> URL? {
        // Defense-in-depth: the id becomes a path component, so refuse anything
        // that isn't a plain id — a crafted id otherwise can't escape
        // ~/.claude/projects via "..".
        let id = session.sessionId
        guard !id.isEmpty, id.allSatisfy({ Self.allowed.contains($0) || $0 == "-" }) else { return nil }
        let encoded = String(session.cwd.map { Self.allowed.contains($0) ? $0 : "-" })
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects/\(encoded)/\(id).jsonl")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Read the tail and scan it. A long turn can push an entry we need out of
    /// the window (a single turn has been seen appending 3.6 MB after a prompt),
    /// so anything the tail didn't show is carried over from the previous parse:
    /// a newer entry always lands at the end of the file, so a value we already
    /// know cannot have moved. Only a session we have never read whole pays for
    /// a full read, and only once.
    private func parse(_ url: URL, id: String, size: Int, previous: SessionDetail?) -> SessionDetail {
        if size > Self.tailBytes, let text = tail(of: url, bytes: Self.tailBytes) {
            var detail = scan(text)
            if detail.lastPrompt == nil { detail.lastPrompt = previous?.lastPrompt }
            if detail.lastSaid == nil { detail.lastSaid = previous?.lastSaid }
            if detail.contextTokens == nil {
                detail.contextTokens = previous?.contextTokens
                detail.model = previous?.model
            }
            if detail.lastPrompt != nil, detail.contextTokens != nil { return detail }
            if fullyRead.contains(id) { return detail } // whole file already seen
        }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return SessionDetail()
        }
        fullyRead.insert(id)
        return scan(content)
    }

    /// The last `bytes` of a file, trimmed forward to the first line break so
    /// the leading partial line (and any UTF-8 char split by the cut) is dropped.
    private func tail(of url: URL, bytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            let offset = end > UInt64(bytes) ? end - UInt64(bytes) : 0
            try handle.seek(toOffset: offset)
            guard var data = try handle.readToEnd() else { return nil }
            if offset > 0, let newline = data.firstIndex(of: 0x0A) {
                data = data[data.index(after: newline)...]
            }
            // Decode leniently: an actively-appended transcript can end
            // mid-line, and that line simply fails to parse as it would anyway.
            return String(decoding: data, as: UTF8.self)
        } catch { return nil }
    }

    /// Scan from the end so we hit the most recent entries first, stopping as
    /// soon as the fields we need are found.
    private func scan(_ text: String) -> SessionDetail {
        var detail = SessionDetail()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            if detail.lastPrompt != nil, detail.lastSaid != nil,
               detail.contextTokens != nil { break }

            if detail.lastPrompt == nil, line.contains("\"last-prompt\""),
               let obj = json(line), let p = obj["lastPrompt"] as? String, !p.isEmpty {
                detail.lastPrompt = p
            }
            if line.contains("\"role\":\"assistant\"") {
                if detail.lastSaid == nil, let text = assistantText(line) {
                    detail.lastSaid = text
                }
                if detail.contextTokens == nil, line.contains("\"usage\""),
                   let usage = usageInfo(line) {
                    detail.contextTokens = usage.tokens
                    detail.model = usage.model
                }
            }
        }
        return detail
    }

    /// Context size (input + both cache buckets) and model of an assistant turn.
    private func usageInfo(_ line: Substring) -> (tokens: Int, model: String?)? {
        guard let obj = json(line),
              let msg = obj["message"] as? [String: Any],
              msg["role"] as? String == "assistant",
              let usage = msg["usage"] as? [String: Any]
        else { return nil }
        let tokens = (usage["input_tokens"] as? Int ?? 0)
            + (usage["cache_read_input_tokens"] as? Int ?? 0)
            + (usage["cache_creation_input_tokens"] as? Int ?? 0)
        guard tokens > 0 else { return nil }
        return (tokens, msg["model"] as? String)
    }

    private func json(_ line: Substring) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    /// Concatenated text blocks of an assistant message line, if any.
    private func assistantText(_ line: Substring) -> String? {
        guard let obj = json(line),
              let msg = obj["message"] as? [String: Any],
              msg["role"] as? String == "assistant",
              let content = msg["content"] as? [[String: Any]]
        else { return nil }
        let text = content
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// One-line, length-capped version of a possibly multi-line string.
func oneLine(_ text: String, max: Int) -> String {
    let flat = text.replacingOccurrences(of: "\n", with: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return flat.count <= max ? flat : String(flat.prefix(max - 1)) + "…"
}
