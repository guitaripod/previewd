import Foundation
import PreviewWire

/// What a feature adds to the way an app is started: libraries to load into it, environment it
/// should see and arguments it should be given. A session asks every contributor each time it
/// launches, so a feature never edits the launch itself.
public struct LaunchAdditions: Sendable, Equatable {
    public var libraries: [String]
    public var environment: [String: String]
    public var arguments: [String]

    public init(libraries: [String] = [], environment: [String: String] = [:], arguments: [String] = []) {
        self.libraries = libraries
        self.environment = environment
        self.arguments = arguments
    }
}

public protocol LaunchContributor: Sendable {
    func additions(sessionID: String, deviceUDID: String, product: BuildProduct) async -> LaunchAdditions
}

/// How a change to the sources reached a running app, other than by building it again. The first
/// road that works is used; `fallback` hands the change back to the full build, which is always
/// there and always right.
public enum ReloadResult: Sendable {
    case handled(BuildReport)
    case fallback(String)
}

public protocol ReloadStrategy: Sendable {
    func reload(
        session id: String, deviceUDID: String, project: ResolvedProject, scheme: String, trigger: String
    ) async -> ReloadResult

    func sessionEnded(_ id: String) async
}
