import Foundation
import PreviewWire

/// Every session this daemon is running, and the only place that creates or ends one. It also
/// clears away what a crash of its own would leave behind: a simulator it created and never got
/// to delete.
public actor SessionRegistry {
    public let context: SessionContext
    private var sessions: [String: PreviewSession] = [:]

    public init(context: SessionContext) {
        self.context = context
    }

    public func create(_ request: SessionRequest) -> PreviewSession {
        let id = Self.makeID()
        let session = PreviewSession(id: id, request: request, context: context)
        sessions[id] = session
        Task { await session.start() }
        return session
    }

    public func session(_ id: String) -> PreviewSession? { sessions[id] }

    public func list() async -> [SessionInfo] {
        var infos: [SessionInfo] = []
        for session in sessions.values { infos.append(await session.info()) }
        return infos.sorted { $0.startedAt < $1.startedAt }
    }

    public func remove(_ id: String) async -> Bool {
        guard let session = sessions.removeValue(forKey: id) else { return false }
        await session.stop()
        return true
    }

    public func shutdown() async {
        for id in Array(sessions.keys) { _ = await remove(id) }
    }

    public func clearOrphans() async -> Int {
        guard let devices = try? await context.simulator.devices() else { return 0 }
        var cleared = 0
        for (_, device) in devices where device.name.hasPrefix("pv-") {
            if device.booted { try? await context.simulator.shutdown(device.udid) }
            if (try? await context.simulator.delete(device.udid)) != nil { cleared += 1 }
        }
        return cleared
    }

    static func makeID() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<6).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }
}
