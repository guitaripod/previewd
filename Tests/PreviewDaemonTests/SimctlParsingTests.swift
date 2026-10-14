import Foundation
import Testing

@testable import PreviewDaemon

@Suite struct SimctlParsingTests {
    static let runtimesJSON = """
        {
          "runtimes": [
            {
              "bundlePath": "/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.0.simruntime",
              "buildversion": "24A100",
              "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0",
              "isAvailable": true,
              "name": "iOS 27.0",
              "platform": "iOS",
              "version": "27.0",
              "supportedDeviceTypes": [
                {
                  "name": "iPhone 17 Pro",
                  "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
                }
              ]
            },
            {
              "identifier": "com.apple.CoreSimulator.SimRuntime.tvOS-26-5",
              "isAvailable": false,
              "name": "tvOS 26.5",
              "version": "26.5",
              "unavailableError": "runtime profile not found"
            }
          ]
        }
        """

    static let devicesJSON = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
              {
                "udid": "1B2C3D4E-0000-4000-8000-000000000001",
                "name": "previewd iPhone",
                "state": "Booted",
                "isAvailable": true,
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
              },
              {
                "udid": "1B2C3D4E-0000-4000-8000-000000000002",
                "name": "Spare iPhone",
                "state": "Shutdown",
                "isAvailable": true,
                "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
              }
            ]
          }
        }
        """

    @Test func runtimesDecodeWithAvailabilityAndDeviceTypes() throws {
        let list = try JSONDecoder().decode(SimRuntimeList.self, from: Data(Self.runtimesJSON.utf8))
        #expect(list.runtimes.count == 2)
        let ios = try #require(list.runtimes.first)
        #expect(ios.identifier == "com.apple.CoreSimulator.SimRuntime.iOS-27-0")
        #expect(ios.name == "iOS 27.0")
        #expect(ios.version == "27.0")
        #expect(ios.usable)
        #expect(ios.supportedDeviceTypes == [
            SimRuntime.DeviceType(name: "iPhone 17 Pro", identifier: "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro")
        ])
    }

    @Test func unavailableRuntimeDecodesWithoutDeviceTypesAndIsNotUsable() throws {
        let list = try JSONDecoder().decode(SimRuntimeList.self, from: Data(Self.runtimesJSON.utf8))
        let tvOS = try #require(list.runtimes.last)
        #expect(tvOS.isAvailable == false)
        #expect(tvOS.usable == false)
        #expect(tvOS.supportedDeviceTypes == nil)
        #expect(tvOS.platform == nil)
    }

    @Test func devicesDecodeUnderTheirRuntimeIdentifier() throws {
        let list = try JSONDecoder().decode(SimDeviceList.self, from: Data(Self.devicesJSON.utf8))
        let devices = try #require(list.devices["com.apple.CoreSimulator.SimRuntime.iOS-27-0"])
        #expect(devices.count == 2)
        #expect(devices.first?.booted == true)
        #expect(devices.last?.booted == false)
        #expect(devices.last?.name == "Spare iPhone")
    }

    @Test func processIdentifierReadsTheNumberAfterTheBundle() {
        #expect(Simctl.processIdentifier(in: "dev.guitaripod.photonotes: 12345\n") == 12345)
    }

    @Test func processIdentifierSkipsLeadingNoise() {
        let output = "Launching dev.guitaripod.photonotes on previewd iPhone\nwarning: slow boot\ndev.guitaripod.photonotes: 4242\n"
        #expect(Simctl.processIdentifier(in: output) == 4242)
    }

    @Test func processIdentifierIsNilForGarbage() {
        #expect(Simctl.processIdentifier(in: "launch failed: no such device") == nil)
        #expect(Simctl.processIdentifier(in: "") == nil)
        #expect(Simctl.processIdentifier(in: "no colon anywhere") == nil)
    }

    @Test func iOSRuntimePlatformIsDerivedFromIdentifier() {
        let runtime = SimRuntime(
            identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", name: "iOS 27.0", platform: nil,
            version: "27.0", isAvailable: true, supportedDeviceTypes: nil)
        #expect(runtime.fact.platform == "iOS")
        #expect(runtime.fact.version == "27.0")
        #expect(runtime.fact.available)
    }

    @Test func tvOSRuntimePlatformIsDerivedFromIdentifier() {
        let runtime = SimRuntime(
            identifier: "com.apple.CoreSimulator.SimRuntime.tvOS-26-5", name: "tvOS 26.5", platform: nil,
            version: "26.5", isAvailable: true, supportedDeviceTypes: nil)
        #expect(runtime.fact.platform == "tvOS")
    }

    @Test func visionOSRuntimePlatformIsDerivedFromIdentifier() {
        let runtime = SimRuntime(
            identifier: "com.apple.CoreSimulator.SimRuntime.xrOS-2-0", name: "xrOS 2.0", platform: nil,
            version: "2.0", isAvailable: nil, supportedDeviceTypes: nil)
        #expect(runtime.fact.platform == "xrOS")
        #expect(runtime.fact.available)
    }

    @Test func explicitPlatformWinsOverTheIdentifier() {
        let runtime = SimRuntime(
            identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", name: "iOS 27.0", platform: "Custom",
            version: "27.0", isAvailable: false, supportedDeviceTypes: nil)
        #expect(runtime.fact.platform == "Custom")
        #expect(runtime.fact.available == false)
    }
}
