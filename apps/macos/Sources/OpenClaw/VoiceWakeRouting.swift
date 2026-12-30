import Foundation
import OSLog

/// Resolves the gateway's voice wake routing table (`voicewake.routing.get`) so a
/// spoken wake word can pick the agent/session that answers instead of always using
/// the currently selected webchat session.
enum VoiceWakeRouting {
    private static let logger = Logger(subsystem: "ai.openclaw", category: "voicewake.routing")

    struct Target: Decodable, Equatable {
        let mode: String?
        let agentId: String?
        let sessionKey: String?
    }

    struct Route: Decodable, Equatable {
        let trigger: String
        let target: Target
    }

    struct Config: Decodable, Equatable {
        let version: Int?
        let defaultTarget: Target?
        let routes: [Route]?
    }

    private struct Payload: Decodable {
        let config: Config
    }

    static func normalizeTrigger(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map { token in
                token.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols))
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Returns the session key a wake trigger routes to, or nil when the trigger
    /// should keep the currently selected session ("current" target).
    static func sessionKey(
        forTrigger trigger: String?,
        gateway: GatewayConnection = .shared) async -> String?
    {
        let normalized = self.normalizeTrigger(trigger)
        guard !normalized.isEmpty else { return nil }
        guard let config = await self.loadConfig(gateway: gateway) else { return nil }
        let route = config.routes?.first { self.normalizeTrigger($0.trigger) == normalized }
        let target = route?.target ?? config.defaultTarget
        return await self.sessionKey(for: target, gateway: gateway)
    }

    private static func sessionKey(for target: Target?, gateway: GatewayConnection) async -> String? {
        guard let target else { return nil }
        if let sessionKey = target.sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sessionKey.isEmpty
        {
            return sessionKey
        }
        if let agentId = target.agentId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !agentId.isEmpty
        {
            let mainKey = await gateway.cachedMainKey() ?? "main"
            return "agent:\(agentId):\(mainKey)"
        }
        return nil
    }

    private static func loadConfig(gateway: GatewayConnection) async -> Config? {
        do {
            let data = try await gateway.request(
                method: GatewayConnection.Method.voicewakeRoutingGet.rawValue,
                params: nil,
                timeoutMs: 5000)
            return try JSONDecoder().decode(Payload.self, from: data).config
        } catch {
            self.logger.debug(
                "voicewake routing fetch failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
