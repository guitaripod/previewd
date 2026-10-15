import Foundation
import Testing

@testable import PreviewWire

@Suite struct WireTests {
    @Test func statusRoundTrips() throws {
        let status = PreviewStatus(
            version: "0.1.0", host: HostFacts(name: "mac", os: "macOS 27.2", arch: "arm64"),
            xcode: XcodeFacts(version: "27.1", build: "27A9275", path: "/Applications/Xcode.app"),
            runtimes: [], streaming: StreamingFacts(encodings: ["mjpeg"], maximumFramesPerSecond: 60, touch: false, tool: nil))
        let data = try PreviewJSON.encoder.encode(status)
        let back = try PreviewJSON.decoder.decode(PreviewStatus.self, from: data)
        #expect(back == status)
    }
}

@Suite struct ViewWireTests {
    @Test func historyInfoRoundTrips() throws {
        let info = HistoryInfo(id: 3, at: Date(timeIntervalSince1970: 1_700_000_000), title: "Shown in 1.8 s", path: .rebuilt, trigger: "edit", bytes: 4096)
        let back = try PreviewJSON.decoder.decode(HistoryInfo.self, from: PreviewJSON.encoder.encode(info))
        #expect(back == info)
    }

    @Test func variantJobDecodesWhatTheHostSends() throws {
        let json = #"{"state":"running","done":1,"total":4,"results":[{"label":"Dark","ok":true,"bytes":51234}]}"#
        let job = try PreviewJSON.decoder.decode(VariantJob.self, from: Data(json.utf8))
        #expect(job.state == .running)
        #expect(job.results == [VariantResult(label: "Dark", ok: true, bytes: 51234)])
        #expect(job.job == nil)
    }

    @Test func diffReportKeepsItsShape() throws {
        let report = DiffReport(width: 604, height: 1312, changed: 0.02, regions: [DiffRegion(x: 8, y: 16, width: 100, height: 40, changed: 0.5)], sameSize: true)
        let data = try PreviewJSON.encoder.encode(report)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["width", "height", "changed", "regions", "sameSize"])
        #expect(try PreviewJSON.decoder.decode(DiffReport.self, from: data) == report)
    }
}
