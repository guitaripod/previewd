import Testing

@testable import PreviewDaemon

@Suite struct VersionTests {
    @Test func versionIsSet() {
        #expect(!PreviewDaemonInfo.version.isEmpty)
    }
}
