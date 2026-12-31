import Testing
@testable import Undertone

@Suite struct DeviceReadingsTests {
    @Test func aSampleHasPlausibleValues() {
        let sample = DeviceReadings.sample(input: "MicrophoneBuiltIn", recording: true)
        // Zero would mean the reading failed. A test run uses far less than 4 GB.
        #expect(sample.memoryMB > 1 && sample.memoryMB < 4096)
        #expect(sample.battery.map { (0...1).contains($0) } ?? true)
        #expect(["nominal", "fair", "serious", "critical"].contains(sample.thermal))
        #expect(sample.input == "MicrophoneBuiltIn" && sample.recording)
    }

    @Test @MainActor func theDeviceIsNamedWithItsVersion() {
        #expect(DeviceReadings.deviceName.contains(", iOS "))
        #expect(!DeviceReadings.deviceName.hasPrefix(","))
    }
}
