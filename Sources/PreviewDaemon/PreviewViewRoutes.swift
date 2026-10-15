import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import PreviewWire

public enum DiffOutcome: Sendable, Equatable {
    case report(DiffReport)
    case badRequest(String)
    case notFound(String)
    case unreadable(String)
    case unavailable
}

/// Answers "what changed between these two pictures" for the compare view. `b` may be `live`, the
/// picture on the screen right now.
public enum DiffService {
    public static func diff(
        history: SessionHistory, hub: FrameHub, a: String?, b: String?, decoder: PictureDecoder
    ) async -> DiffOutcome {
        guard decoder.isAvailable else { return .unavailable }
        guard let a, let b else { return .badRequest("a and b are both needed") }
        guard let before = await jpeg(for: a, history: history, hub: hub) else { return .notFound("no picture called \(a)") }
        guard let after = await jpeg(for: b, history: history, hub: hub) else { return .notFound("no picture called \(b)") }
        guard let left = decoder.decode(before), let right = decoder.decode(after) else {
            return .unreadable("a picture could not be decoded")
        }
        return .report(ImageDiff.compare(left, right))
    }

    private static func jpeg(for name: String, history: SessionHistory, hub: FrameHub) async -> Data? {
        if name == "live" { return await hub.latest?.jpeg }
        guard let id = Int(name) else { return nil }
        return await history.shot(id)?.jpeg
    }
}

/// The routes behind the compare, rewind and matrix views. They sit in a file of their own so the
/// main router only has to be told they exist.
public enum PreviewViewRoutes {
    public static func install(
        on router: Router<PreviewRequestContext>, registry: SessionRegistry, decoder: PictureDecoder
    ) {
        router.get("sessions/:id/replay") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            let seconds = request.uri.queryParameters.get("seconds").flatMap { Double($0) } ?? 5
            let frames = await session.hub.recent(seconds: min(60, max(0, seconds)))
            let body = ResponseBody { writer in
                for frame in frames {
                    var buffer = ByteBuffer()
                    buffer.writeBytes(FrameCodec.encode(.frame(microseconds: frame.microseconds, jpeg: frame.jpeg)))
                    try await writer.write(buffer)
                }
                try await writer.finish(nil)
            }
            var headers = HTTPFields()
            headers[.contentType] = "application/x-tailscode-preview"
            headers[.cacheControl] = "no-store"
            return Response(status: .ok, headers: headers, body: body)
        }

        router.get("sessions/:id/history") { _, context in
            guard let history = await registry.history(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            return jsonResponse(await history.infos())
        }

        router.get("sessions/:id/history/:n/picture.jpg") { _, context in
            guard let history = await registry.history(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            guard let number = context.parameters.get("n").flatMap({ Int($0) }), let shot = await history.shot(number) else {
                return notFound("no such picture")
            }
            return jpegResponse(shot.jpeg)
        }

        router.get("sessions/:id/diff") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? ""),
                let history = await registry.history(session.id)
            else { return notFound("no such session") }
            let outcome = await DiffService.diff(
                history: history, hub: session.hub, a: request.uri.queryParameters.get("a").map { String($0) },
                b: request.uri.queryParameters.get("b").map { String($0) }, decoder: decoder)
            switch outcome {
            case .report(let report): return jsonResponse(report)
            case .badRequest(let message): return jsonResponse(["error": message], status: .badRequest)
            case .notFound(let message): return notFound(message)
            case .unreadable(let message): return jsonResponse(["error": message], status: .unprocessableContent)
            case .unavailable: return jsonResponse(["error": "not available on this platform"], status: .notImplemented)
            }
        }

        router.post("sessions/:id/variants") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return notFound("no such session")
            }
            let body: VariantsRequest
            do {
                body = try await decodeBody(request, as: VariantsRequest.self)
            } catch {
                return jsonResponse(["error": "the variants could not be read"], status: .badRequest)
            }
            switch await registry.variants.start(session: session.id, request: body, target: SessionVariantTarget(session: session)) {
            case .success(let job):
                return jsonResponse(["job": job], status: .accepted)
            case .failure(.empty):
                return jsonResponse(["error": "no variants were given"], status: .badRequest)
            case .failure(.tooMany(let limit)):
                return jsonResponse(["error": "at most \(limit) variants at a time"], status: .badRequest)
            case .failure(.busy(let job)):
                return jsonResponse(["error": "variants are already running", "job": job], status: .conflict)
            }
        }

        router.get("variants/:job") { _, context in
            guard let job = await registry.variants.job(context.parameters.get("job") ?? "") else {
                return notFound("no such run")
            }
            return jsonResponse(job)
        }

        router.get("variants/:job/:file") { _, context in
            let file = context.parameters.get("file") ?? ""
            guard file.hasSuffix(".jpg"), let index = Int(file.dropLast(4)),
                let jpeg = await registry.variants.picture(job: context.parameters.get("job") ?? "", index: index)
            else { return notFound("no such picture") }
            return jpegResponse(jpeg)
        }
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

private func jpegResponse(_ jpeg: Data) -> Response {
    var buffer = ByteBuffer()
    buffer.writeBytes(jpeg)
    var headers = HTTPFields()
    headers[.contentType] = "image/jpeg"
    headers[.cacheControl] = "no-store"
    return Response(status: .ok, headers: headers, body: .init(byteBuffer: buffer))
}

private func notFound(_ message: String) -> Response {
    jsonResponse(["error": message], status: .notFound)
}

private func decodeBody<T: Decodable>(_ request: Request, as type: T.Type) async throws -> T {
    let buffer = try await request.body.collect(upTo: 1_000_000)
    return try PreviewJSON.decoder.decode(T.self, from: Data(buffer.readableBytesView))
}
