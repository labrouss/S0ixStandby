import Foundation
import IOKit

/// The S0ixStandby service's properties, read straight from the IORegistry
/// (no root needed).
struct KextSnapshot {
    var props: [String: Any] = [:]

    var loaded: Bool { !props.isEmpty }

    func string(_ key: String) -> String? { props[key] as? String }

    func number(_ key: String) -> Double? { (props[key] as? NSNumber)?.doubleValue }

    func dictionary(_ key: String) -> [String: Any]? { props[key] as? [String: Any] }

    func strings(_ key: String) -> [String] {
        (props[key] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// Integer value of a key in a dictionary property, e.g. "PC10" in
    /// "Last halt C-state percent".
    func percent(_ dict: String, _ key: String) -> Int? {
        (dictionary(dict)?[key] as? NSNumber)?.intValue
    }
}

enum KextReader {
    static let bundleID = "com.labrouss.S0ixStandby"

    static func properties(ofClass name: String) -> [String: Any] {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
        guard service != 0 else { return [:] }
        defer { IOObjectRelease(service) }
        var cf: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &cf, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = cf?.takeRetainedValue() as? [String: Any] else { return [:] }
        return dict
    }

    static func read() -> KextSnapshot {
        KextSnapshot(props: properties(ofClass: "S0ixStandby"))
    }

    /// IOPMrootDomain's Deep Idle keys.
    static func deepIdle() -> (supported: Bool, sleepType: Int?) {
        let root = properties(ofClass: "IOPMrootDomain")
        let supported = (root["IOPMDeepIdleSupported"] as? Bool) ?? false
        let type = (root["IOPMSystemSleepType"] as? NSNumber)?.intValue
        return (supported, type)
    }

    /// Version of the loaded kext, from kextstat (kmutil as a fallback).
    static func loadedVersion() -> String? {
        for (tool, args) in [("/usr/sbin/kextstat", ["-l", "-b", bundleID]),
                             ("/usr/bin/kmutil", ["showloaded", "--bundle-identifier", bundleID])] {
            guard FileManager.default.isExecutableFile(atPath: tool) else { continue }
            let out = Shell.run(tool, args, timeout: 15).output
            if let m = Shell.match(#"com\.labrouss\.S0ixStandby \(([^)]+)\)"#, in: out) {
                return m[1]
            }
        }
        return nil
    }
}
