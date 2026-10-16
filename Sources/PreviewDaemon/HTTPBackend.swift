import Foundation
import PreviewWire

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The preview host over HTTP, from any machine that can reach it: the agent's tools run where
/// the agent runs, which need not be the Mac that draws the screen.
public struct HTTPPreviewBackend: PreviewBackend {
    private let base: URL
    private let password: String?
    private let session: URLSession

    public init(base: URL, password: String?) {
        self.base = base
        self.password = password
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration)
    }

    private func request(_ method: String, _ path: String, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = method
        if let password {
            let token = Data("preview:\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw PreviewToolError.failed("The preview host answered \(status): \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
        return data
    }

    public func sessions() async throws -> [SessionInfo] {
        try PreviewJSON.decoder.decode([SessionInfo].self, from: await send(request("GET", "sessions")))
    }

    public func session(_ id: String) async throws -> SessionInfo {
        try PreviewJSON.decoder.decode(SessionInfo.self, from: await send(request("GET", "sessions/\(id)")))
    }

    public func latestFrame(_ id: String) async throws -> Data {
        try await send(request("GET", "sessions/\(id)/frame.jpg"))
    }

    public func rebuild(_ id: String) async throws {
        _ = try await send(request("POST", "sessions/\(id)/rebuild"))
    }

    public func touch(_ id: String, _ request: TouchRequest) async throws {
        _ = try await send(self.request("POST", "sessions/\(id)/touch", body: try PreviewJSON.encoder.encode(request)))
    }

    public func inspect(_ id: String, operation: String, arguments: [String: Any]) async throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: arguments)
        return try await send(request("POST", "sessions/\(id)/inspect/\(operation)", body: body))
    }
}
