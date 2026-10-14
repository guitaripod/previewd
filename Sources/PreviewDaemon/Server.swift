import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import PreviewWire

/// What the daemon says about the machine it runs on, cached briefly: asking Xcode and the
/// simulator costs a process each, and a client polls.
public actor HostReader {
    private let simulator: any SimulatorControl
    private let tool: SimVideoTool
    private var cached: (at: Date, status: PreviewStatus)?

    public init(simulator: any SimulatorControl, tool: SimVideoTool) {
        self.simulator = simulator
        self.tool = tool
    }

    public func status(access: String?) async -> PreviewStatus {
        if let cached, Date().timeIntervalSince(cached.at) < 20 { return cached.status }
        var xcode: XcodeFacts?
        if let output = try? await ProcessRunner.run("/usr/bin/xcodebuild", ["-version"], timeout: 30), output.succeeded {
            let lines = output.text.split(separator: "\n").map(String.init)
            let path = (try? await ProcessRunner.run("/usr/bin/xcode-select", ["-p"], timeout: 10))?.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            xcode = XcodeFacts(
                version: lines.first.map { $0.replacingOccurrences(of: "Xcode ", with: "") } ?? "",
                build: lines.dropFirst().first.map { $0.replacingOccurrences(of: "Build version ", with: "") } ?? "",
                path: path ?? "")
        }
        let runtimes = ((try? await simulator.runtimes()) ?? []).map(\.fact)
        #if arch(arm64)
            let arch = "arm64"
        #else
            let arch = "x86_64"
        #endif
        let status = PreviewStatus(
            version: PreviewDaemonInfo.version,
            host: PreviewWire.HostFacts(
                name: ProcessInfo.processInfo.hostName, os: ProcessInfo.processInfo.operatingSystemVersionString,
                arch: arch),
            xcode: xcode, runtimes: runtimes,
            streaming: StreamingFacts(
                encodings: ["mjpeg"], maximumFramesPerSecond: 60, touch: false,
                tool: tool.locate() == nil ? nil : "sim-video \(SimVideoRelease.version)"),
            access: access)
        cached = (Date(), status)
        return status
    }
}

private func jsonResponse<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
    let data = (try? PreviewJSON.encoder.encode(value)) ?? Data("{}".utf8)
    var buffer = ByteBuffer()
    buffer.writeBytes(data)
    var headers = HTTPFields()
    headers[.contentType] = "application/json"
    headers[.cacheControl] = "no-store"
    return Response(status: status, headers: headers, body: .init(byteBuffer: buffer))
}

private func notFound(_ message: String) -> Response {
    jsonResponse(["error": message], status: .notFound)
}

private func decodeBody<T: Decodable>(_ request: Request, as type: T.Type) async throws -> T {
    let buffer = try await request.body.collect(upTo: 1_000_000)
    return try PreviewJSON.decoder.decode(T.self, from: Data(buffer.readableBytesView))
}

/// Refuses every request that does not carry the daemon's password, when it has one. A daemon
/// bound to loopback for local use runs without; one that listens on a network never should.
struct PasswordMiddleware<Context: RequestContext>: RouterMiddleware {
    let expected: String

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws
        -> Response
    {
        guard let header = request.headers[.authorization], header.hasPrefix("Basic "),
            let decoded = Data(base64Encoded: String(header.dropFirst(6))).map({ String(decoding: $0, as: UTF8.self) }),
            decoded.split(separator: ":", maxSplits: 1).last.map(String.init) == expected
        else {
            var headers = HTTPFields()
            headers[.wwwAuthenticate] = "Basic realm=\"previewd\""
            return Response(status: .unauthorized, headers: headers)
        }
        return try await next(request, context)
    }
}

private enum StreamItem: Sendable {
    case frame(PreviewFrame)
    case beat
}

public enum PreviewServer {
    public static func router(
        registry: SessionRegistry, doctor: Doctor, fixes: FixCenter, facts: HostReader, password: String?
    ) -> Router<BasicRequestContext> {
        let router = Router()
        if let password { router.add(middleware: PasswordMiddleware(expected: password)) }
        let access = password == nil ? "open" : "password"

        router.get("status") { _, _ in
            jsonResponse(await facts.status(access: access))
        }

        router.get("doctor") { _, _ in
            jsonResponse(await doctor.run())
        }

        router.post("fixes/:id") { _, context in
            let fix = context.parameters.get("id") ?? ""
            guard let job = await fixes.start(fix) else { return notFound("no fix called \(fix)") }
            return jsonResponse(job, status: .accepted)
        }

        router.get("fixes/:id") { _, context in
            guard let job = await fixes.job(context.parameters.get("id") ?? "") else { return notFound("no such fix") }
            return jsonResponse(job)
        }

        router.get("projects") { request, _ in
            let path = request.uri.queryParameters.get("path").map { String($0) } ?? NSHomeDirectory()
            return jsonResponse(ProjectDiscovery.find(in: (path as NSString).expandingTildeInPath))
        }

        router.get("sessions") { _, _ in
            jsonResponse(await registry.list())
        }

        router.post("sessions") { request, _ in
            let body = try await decodeBody(request, as: SessionRequest.self)
            let session = await registry.create(body)
            return jsonResponse(await session.info(), status: .created)
        }

        router.get("sessions/:id") { _, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            return jsonResponse(await session.info())
        }

        router.delete("sessions/:id") { _, context in
            let removed = await registry.remove(context.parameters.get("id") ?? "")
            return removed ? Response(status: .noContent) : notFound("no such session")
        }

        router.post("sessions/:id/rebuild") { _, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            Task { await session.rebuild(trigger: "asked") }
            return Response(status: .accepted)
        }

        router.post("sessions/:id/launch") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            struct Launch: Decodable { var arguments: [String]? }
            let body = try await decodeBody(request, as: Launch.self)
            await session.relaunch(arguments: body.arguments)
            return Response(status: .accepted)
        }

        router.post("sessions/:id/appearance") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            struct Value: Decodable { var value: String }
            await session.setAppearance(try await decodeBody(request, as: Value.self).value)
            return Response(status: .accepted)
        }

        router.post("sessions/:id/contentsize") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            struct Value: Decodable { var value: String }
            await session.setContentSize(try await decodeBody(request, as: Value.self).value)
            return Response(status: .accepted)
        }

        router.get("sessions/:id/frame.jpg") { _, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            guard let frame = await session.hub.latest else { return notFound("no picture yet") }
            var buffer = ByteBuffer()
            buffer.writeBytes(frame.jpeg)
            var headers = HTTPFields()
            headers[.contentType] = "image/jpeg"
            headers[.cacheControl] = "no-store"
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: buffer))
        }

        router.get("sessions/:id/frames") { _, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            let hub = session.hub
            let (subscriber, frames) = await hub.subscribe()
            let hello = try? PreviewJSON.encoder.encode(await session.info())
            let body = ResponseBody { writer in
                let merged = AsyncStream<StreamItem>.makeStream(bufferingPolicy: .bufferingNewest(4))
                let feeder = Task {
                    for await frame in frames { merged.continuation.yield(.frame(frame)) }
                    merged.continuation.finish()
                }
                let beater = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        merged.continuation.yield(.beat)
                    }
                }
                defer {
                    feeder.cancel()
                    beater.cancel()
                    Task { await hub.unsubscribe(subscriber) }
                }
                if let hello {
                    var buffer = ByteBuffer()
                    buffer.writeBytes(FrameCodec.encode(.event(hello)))
                    try await writer.write(buffer)
                }
                for await item in merged.stream {
                    var buffer = ByteBuffer()
                    switch item {
                    case .frame(let frame):
                        buffer.writeBytes(FrameCodec.encode(.frame(microseconds: frame.microseconds, jpeg: frame.jpeg)))
                    case .beat:
                        buffer.writeBytes(FrameCodec.encode(.heartbeat))
                    }
                    try await writer.write(buffer)
                }
                try await writer.finish(nil)
            }
            var headers = HTTPFields()
            headers[.contentType] = "application/x-tailscode-preview"
            headers[.cacheControl] = "no-store"
            return Response(status: .ok, headers: headers, body: body)
        }

        router.get("sessions/:id/events") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            let since = request.uri.queryParameters.get("since").flatMap { Int($0) } ?? 0
            let (replay, live, sink) = await session.eventsSince(since)
            let body = ResponseBody { writer in
                defer { Task { await session.dropSink(sink) } }
                func write(_ event: SessionEvent) async throws {
                    let json = (try? PreviewJSON.encoder.encode(event)) ?? Data("{}".utf8)
                    var buffer = ByteBuffer()
                    buffer.writeString("id: \(event.seq)\nevent: \(event.kind)\ndata: ")
                    buffer.writeBytes(json)
                    buffer.writeString("\n\n")
                    try await writer.write(buffer)
                }
                for event in replay { try await write(event) }
                for await event in live { try await write(event) }
                try await writer.finish(nil)
            }
            var headers = HTTPFields()
            headers[.contentType] = "text/event-stream"
            headers[.cacheControl] = "no-cache"
            return Response(status: .ok, headers: headers, body: body)
        }

        return router
    }
}
