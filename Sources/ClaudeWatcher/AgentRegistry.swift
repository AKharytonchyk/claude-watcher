import Foundation

/// The set of enabled agent adapters — the source of truth for what the
/// listener watches and where sessions come from.
final class AgentRegistry {
    let adapters: [AgentAdapter]

    init(adapters: [AgentAdapter]) {
        self.adapters = adapters
    }

    /// Build from `CWATCH_AGENTS` (comma-separated ids; default "claude").
    static func enabled() -> AgentRegistry {
        let ids = ProcessInfo.processInfo.environment["CWATCH_AGENTS"]?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            ?? ["claude"]

        var adapters: [AgentAdapter] = []
        for id in ids {
            switch id {
            case "claude": adapters.append(ClaudeAdapter())
            // case "codex": adapters.append(CodexAdapter())   // specs/0001
            default: break
            }
        }
        if adapters.isEmpty { adapters.append(ClaudeAdapter()) }
        return AgentRegistry(adapters: adapters)
    }

    /// Watch paths that exist right now. FSEvents silently delivers nothing for
    /// a path that is absent when the stream is created, so a missing dir is
    /// left out and picked up when it appears (the caller re-arms).
    func allWatchPaths() -> [String] {
        adapters.flatMap { $0.watchPaths }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Live sessions across available adapters.
    func liveSessions() -> [AgentSession] {
        adapters.filter { $0.isAvailable }.flatMap { $0.liveSessions() }
    }
}
