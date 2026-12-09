import Foundation

/// One user sleep (from the sleep to the full wake), recorded by the app.
/// macOS keeps no per-sleep SLP_S0 figures, so History only covers sleeps
/// taken while the app was running.
struct SleepRecord: Codable, Identifiable, Hashable {
    var id: String
    var start: Date
    var end: Date
    var onAC: Bool
    var darkWakes: Int?
    /// SLP_S0 over the whole sleep: the kext's "Total residency us" at the
    /// sleep and after the wake, so every Deep Idle stretch counts.
    var slpS0Percent: Double?
    /// From the kext's last Deep Idle stretch (after the last dark wake).
    var pc10: Int?
    var s0i2: Double?
    var s0i3: Double?
    var wake: String?
    /// Battery percent before the sleep and two minutes after the wake (the
    /// value on pmset's wake line is the one from before the sleep).
    var batteryStart: Double?
    var batteryEnd: Double?

    var hours: Double { end.timeIntervalSince(start) / 3600 }

    var deepest: String {
        if let s3 = s0i3, s3 > 0 { return "S0i3.0" }
        if let s2 = s0i2, s2 > 0 { return "S0i2.0" }
        if let p = slpS0Percent, p > 0 { return "SLP_S0" }
        if let pc = pc10, pc >= 90 { return "PC10" }
        return "shallow"
    }

    /// %/h, only on battery and for sleeps of an hour or more.
    var drainPerHour: Double? {
        guard !onAC, hours >= 1, let a = batteryStart, let b = batteryEnd, a >= b else { return nil }
        return (a - b) / hours
    }
}

/// What the app noted when the sleep began.
struct PendingSleep {
    var start: Date
    var totalResidencyUs: Double?
    var battery: Double?
    var onAC: Bool
}

enum Battery {
    /// (percent, on AC) from AppleSmartBattery; nil on a desktop.
    static func read() -> (percent: Double, onAC: Bool)? {
        let p = KextReader.properties(ofClass: "AppleSmartBattery")
        guard !p.isEmpty else { return nil }
        let ac = (p["ExternalConnected"] as? Bool) ?? false
        if let raw = (p["AppleRawCurrentCapacity"] as? NSNumber)?.doubleValue,
           let max = (p["AppleRawMaxCapacity"] as? NSNumber)?.doubleValue, max > 0 {
            return (100 * raw / max, ac)
        }
        if let cur = (p["CurrentCapacity"] as? NSNumber)?.doubleValue,
           let max = (p["MaxCapacity"] as? NSNumber)?.doubleValue, max > 0 {
            return (max <= 100 ? cur : 100 * cur / max, ac)
        }
        return nil
    }
}

enum HistoryStore {
    static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("S0ixStandby", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    static func load() -> [SleepRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([SleepRecord].self, from: data)) ?? []
    }

    static func save(_ records: [SleepRecord]) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(Array(records.suffix(500))) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Dark wakes between two times, from pmset's log.
    static func darkWakes(from start: Date, to end: Date) -> Int? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let a = f.string(from: start), b = f.string(from: end)
        let log = Shell.run("/usr/bin/pmset", ["-g", "log"], timeout: 30)
        guard log.status == 0 else { return nil }
        var n = 0
        for line in log.output.split(separator: "\n") where line.count >= 19 && line.contains("DarkWake from") {
            let t = String(line.prefix(19))
            if t >= a && t <= b { n += 1 }
        }
        return n
    }

    /// Builds the record of a sleep that just ended.
    static func finish(_ p: PendingSleep, end: Date) -> SleepRecord {
        let k = KextReader.read()
        let s = SleepSummary.from(k, tscFrequency: Shell.sysctlUInt64("machdep.tsc.frequency"))
        var r = SleepRecord(id: ISO8601DateFormatter().string(from: p.start), start: p.start, end: end,
                            onAC: p.onAC)
        r.darkWakes = darkWakes(from: p.start, to: end)
        if let before = p.totalResidencyUs, let after = k.number("Total residency us"), after >= before {
            let span = end.timeIntervalSince(p.start)
            if span > 0 { r.slpS0Percent = min(100, 100 * (after - before) / 1_000_000 / span) }
        }
        r.pc10 = s.pc10
        r.s0i2 = s.s0i2
        r.s0i3 = s.s0i3
        r.wake = s.wake
        r.batteryStart = p.battery
        r.batteryEnd = Battery.read()?.percent
        return r
    }
}
