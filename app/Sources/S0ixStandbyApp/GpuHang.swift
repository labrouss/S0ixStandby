import Foundation

/// A GPU restart in this boot (a .gpuRestart report written after boot),
/// and WhateverXe's first-hang record saved for it. The record lives in the
/// IORegistry and is gone after a reboot, so the app saves it at once with
/// macos/wex-csb-failure.sh (no root needed; kernel addresses masked).
struct GpuHang: Equatable {
    var time: Date
    var report: String
    /// Where the hang record was saved, if it was.
    var savedRecord: String?
    var note: String?

    static let reportDirs = ["/Library/Logs/DiagnosticReports",
                             NSHomeDirectory() + "/Library/Logs/DiagnosticReports"]

    static var saveDir: URL { HistoryStore.url.deletingLastPathComponent() }

    /// The newest .gpuRestart written since boot, with its record saved.
    static func check() -> GpuHang? {
        guard let boot = Shell.bootTime() else { return nil }
        let fm = FileManager.default
        var newest: (Date, String)?
        for dir in reportDirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for n in names where n.hasSuffix(".gpuRestart") {
                let path = dir + "/" + n
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let t = attrs[.modificationDate] as? Date, t >= boot else { continue }
                if newest == nil || t > newest!.0 { newest = (t, n) }
            }
        }
        guard let found = newest else { return nil }
        let time = found.0, report = found.1

        var hang = GpuHang(time: time, report: report)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let file = saveDir.appendingPathComponent("gpu-hang-\(f.string(from: time)).txt")
        if fm.fileExists(atPath: file.path) {
            hang.savedRecord = file.path
            return hang
        }
        guard let dir = Scripts.directory else {
            hang.note = "The scripts weren't found, so the hang record wasn't saved."
            return hang
        }
        // Everything (WEX_QWORDS=all): the saved file is for the WhateverXe developers.
        let r = Shell.run("/bin/bash", [dir.appendingPathComponent("wex-csb-failure.sh").path],
                          environment: ["WEX_QWORDS": "all"], timeout: 60)
        let text = "GPU restart report: \(report) (\(time))\n\n" + r.output
        try? fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
        do {
            try text.write(to: file, atomically: true, encoding: .utf8)
            hang.savedRecord = file.path
            historyLog.info("GPU restart \(report, privacy: .public): hang record saved")
        } catch {
            hang.note = "The hang record couldn't be saved: \(error.localizedDescription)"
        }
        if !r.output.contains("TGLCSBFailure0: present") {
            hang.note = "WhateverXe published no hang record (TGLCSBFailure0) for this restart; the report is still useful."
        }
        return hang
    }
}
