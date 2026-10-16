import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import PreviewWire

/// The route that lets a client operate the app on the picture. It sits in a file of its own so
/// the main router only has to be told it exists.
public enum TouchRoutes {
    public static func install(on router: Router<PreviewRequestContext>, registry: SessionRegistry) {
        router.post("sessions/:id/touch") { request, context in
            guard let session = await registry.session(context.parameters.get("id") ?? "") else {
                return answer(["error": "no such session"], status: .notFound)
            }
            let body: TouchRequest
            do {
                let buffer = try await request.body.collect(upTo: 100_000)
                body = try PreviewJSON.decoder.decode(TouchRequest.self, from: Data(buffer.readableBytesView))
            } catch {
                return answer(["error": "The touch could not be read"], status: .badRequest)
            }
            do {
                try await session.touch(body)
                return Response(status: .noContent)
            } catch let error as TouchError {
                return answer(["error": error.words], status: status(for: error))
            } catch {
                return answer(["error": "\(error)"], status: .badGateway)
            }
        }
    }

    static func status(for error: TouchError) -> HTTPResponse.Status {
        switch error {
        case .notLive: return .conflict
        case .unavailable: return .notImplemented
        case .invalid: return .badRequest
        case .failed: return .badGateway
        }
    }

    private static func answer(_ value: [String: String], status: HTTPResponse.Status) -> Response {
        let data = (try? PreviewJSON.encoder.encode(value)) ?? Data("{}".utf8)
        var buffer = ByteBuffer()
        buffer.writeBytes(data)
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        headers[.cacheControl] = "no-store"
        return Response(status: status, headers: headers, body: .init(byteBuffer: buffer))
    }
}
