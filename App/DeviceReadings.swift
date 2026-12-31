import RecorderCore
import UIKit

/// What the phone reports about itself: model, battery, temperature and the app's memory.
enum DeviceReadings {
    /// The model and iOS version, such as "iPhone16,2, iOS 27.2.1".
    @MainActor static var deviceName: String { "\(modelIdentifier), iOS \(UIDevice.current.systemVersion)" }

    /// The battery is only known while `isBatteryMonitoringEnabled` is on.
    static func sample(input: String, recording: Bool) -> Sample {
        let device = UIDevice.current
        let level = device.batteryLevel
        let thermal = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        return Sample(
            battery: level < 0 ? nil : (Double(level) * 100).rounded() / 100,
            charging: device.batteryState == .charging || device.batteryState == .full,
            memoryBytes: memoryFootprint(), thermal: thermal, input: input, recording: recording)
    }

    private static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static let modelIdentifier: String = {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()
}
