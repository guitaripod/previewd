import Foundation
import PreviewWire
import Testing

@testable import PreviewDaemon

@Suite struct BuilderParsingTests {
    static let buildSettingsOutput = """
        [
          {
            "action": "build",
            "target": "SharedKit",
            "buildSettings": {
              "WRAPPER_EXTENSION": "framework",
              "TARGET_BUILD_DIR": "/Users/me/DerivedData/App/Build/Products/Debug-iphonesimulator",
              "FULL_PRODUCT_NAME": "SharedKit.framework",
              "PRODUCT_BUNDLE_IDENTIFIER": "dev.guitaripod.sharedkit",
              "PRODUCT_NAME": "SharedKit"
            }
          },
          {
            "action": "build",
            "target": "PhotoNotes",
            "buildSettings": {
              "WRAPPER_EXTENSION": "app",
              "TARGET_BUILD_DIR": "/Users/me/DerivedData/App/Build/Products/Debug-iphonesimulator",
              "FULL_PRODUCT_NAME": "PhotoNotes.app",
              "PRODUCT_BUNDLE_IDENTIFIER": "dev.guitaripod.photonotes",
              "PRODUCT_NAME": "PhotoNotes"
            }
          }
        ]
        """

    static let noAppOutput = """
        [
          {
            "action": "build",
            "target": "SharedKit",
            "buildSettings": {
              "WRAPPER_EXTENSION": "framework",
              "TARGET_BUILD_DIR": "/tmp/products",
              "FULL_PRODUCT_NAME": "SharedKit.framework",
              "PRODUCT_BUNDLE_IDENTIFIER": "dev.guitaripod.sharedkit",
              "PRODUCT_NAME": "SharedKit"
            }
          }
        ]
        """

    @Test func schemesReadFromProjectSection() throws {
        let data = Data(#"{"project":{"name":"X","schemes":["A","B"]}}"#.utf8)
        #expect(try XcodeBuilder.schemes(from: data) == ["A", "B"])
    }

    @Test func schemesReadFromWorkspaceSection() throws {
        let data = Data(#"{"workspace":{"name":"X","schemes":["C"]}}"#.utf8)
        #expect(try XcodeBuilder.schemes(from: data) == ["C"])
    }

    @Test func schemesSkipWarningTextBeforeTheJSON() throws {
        let data = Data("warning: the cache is stale\n{\"project\":{\"name\":\"X\",\"schemes\":[\"A\"]}}".utf8)
        #expect(try XcodeBuilder.schemes(from: data) == ["A"])
    }

    @Test func schemesAreEmptyWhenNeitherSectionIsPresent() throws {
        let data = Data(#"{"other":{"schemes":["A"]}}"#.utf8)
        #expect(try XcodeBuilder.schemes(from: data).isEmpty)
    }

    @Test func productSkipsFrameworkTargetAndReadsTheApp() throws {
        let product = try XcodeBuilder.product(from: Data(Self.buildSettingsOutput.utf8))
        #expect(product == BuildProduct(
            appPath: "/Users/me/DerivedData/App/Build/Products/Debug-iphonesimulator/PhotoNotes.app",
            bundleID: "dev.guitaripod.photonotes",
            name: "PhotoNotes"))
    }

    @Test func productSkipsNoiseLinesBeforeTheArray() throws {
        let noise = Data("note: resolving packages\nnote: indexing done\n".utf8)
        let data = noise + Data(Self.buildSettingsOutput.utf8)
        let product = try XcodeBuilder.product(from: data)
        #expect(product.bundleID == "dev.guitaripod.photonotes")
        #expect(product.appPath.hasSuffix("/PhotoNotes.app"))
    }

    @Test func productThrowsWhenTheSchemeBuildsNoApp() {
        var thrown: BuildError?
        do {
            _ = try XcodeBuilder.product(from: Data(Self.noAppOutput.utf8))
        } catch let error as BuildError {
            thrown = error
        } catch {}
        #expect(thrown == .unreadable("this scheme builds no app"))
    }

    @Test func shortHashIsStableAndDiffersForDifferentInput() {
        let first = XcodeBuilder.shortHash("/Users/me/App/App.xcodeproj")
        #expect(first == XcodeBuilder.shortHash("/Users/me/App/App.xcodeproj"))
        #expect(first != XcodeBuilder.shortHash("/Users/me/Other/App.xcodeproj"))
        #expect(!first.isEmpty)
        #expect(first.count <= 8)
    }

    @Test func lastWordsKeepsTheLastThreeNonEmptyLines() {
        let text = "one\n\n  two  \nthree\n\nfour\n"
        #expect(XcodeBuilder.lastWords(of: text) == "two three four")
    }

    @Test func lastWordsOfShortTextKeepsEverything() {
        #expect(XcodeBuilder.lastWords(of: "only line\n") == "only line")
        #expect(XcodeBuilder.lastWords(of: "") == "")
    }

    private func makeTempRoot() throws -> String {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("previewd-resolve-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    @Test func xcodeprojPathResolvesDirectly() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let container = (root as NSString).appendingPathComponent("App.xcodeproj")
        let builder = XcodeBuilder(cache: (root as NSString).appendingPathComponent("cache"))
        let resolved = try builder.resolve(ProjectRef(path: container))
        #expect(resolved == ResolvedProject(container: container, directory: root, generator: nil, name: "App"))
        #expect(resolved.flag == "-project")
    }

    @Test func directoryWithProjectYmlResolvesAsGenerated() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let folder = (root as NSString).appendingPathComponent("PhotoNotes")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        _ = FileManager.default.createFile(atPath: (folder as NSString).appendingPathComponent("project.yml"), contents: Data("name: PhotoNotes\n".utf8))
        let builder = XcodeBuilder(cache: (root as NSString).appendingPathComponent("cache"))
        let resolved = try builder.resolve(ProjectRef(path: folder))
        #expect(resolved == ResolvedProject(
            container: (folder as NSString).appendingPathComponent("PhotoNotes.xcodeproj"),
            directory: folder,
            generator: (folder as NSString).appendingPathComponent("project.yml"),
            name: "PhotoNotes"))
        #expect(resolved.flag == "-project")
    }

    @Test func emptyDirectoryThrowsNoProject() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let builder = XcodeBuilder(cache: (root as NSString).appendingPathComponent("cache"))
        var thrown: BuildError?
        do {
            _ = try builder.resolve(ProjectRef(path: root))
        } catch let error as BuildError {
            thrown = error
        } catch {}
        #expect(thrown == .noProject(root))
    }
}
