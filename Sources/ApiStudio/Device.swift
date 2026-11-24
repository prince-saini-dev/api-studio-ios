import Foundation

enum Device {
    /// `ProcessInfo` and `utsname` rather than `UIDevice`, because `UIDevice` may only
    /// be used on the main thread and the SDK reads this from background queues.
    static func current(installId: String?) -> DeviceInfo {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var osVersion = "\(version.majorVersion).\(version.minorVersion)"
        if version.patchVersion > 0 { osVersion += ".\(version.patchVersion)" }
        return DeviceInfo(os: os, osVersion: osVersion, model: model, installId: installId)
    }

    static var os: String {
        #if os(iOS) || os(tvOS) || os(visionOS)
        return "ios"
        #elseif os(macOS)
        return "macos"
        #else
        return "ios"
        #endif
    }

    /// The hardware identifier, e.g. `iPhone15,2`. On a simulator, the simulated device's.
    static var model: String? {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { buffer -> String in
            let bytes = buffer.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return machine.isEmpty ? nil : machine
    }
}
