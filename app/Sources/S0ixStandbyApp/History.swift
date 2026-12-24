import Foundation
import os

let historyLog = Logger(subsystem: "com.labrouss.S0ixStandbyApp", category: "history")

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
    /// Battery energy (raw capacity x voltage, mWh) at the same two moments:
    /// far finer than the percentage, so short sleeps get a usable figure.
    var energyStartMWh: Double?
    var energyEndMWh: Double?
    /// The kext's TSC length of the last Deep Idle stretch: the whole sleep
    /// when there was no dark wake (wall clock adds ~20 s of entry and exit).
    var asleepSeconds: Double?
    /// Taken from pmset's log (a sleep the app didn't see): no SLP_S0 or
    /// substate figures, no drain.
    var fromLog: Bool?

    var hours: Double { end.timeIntervalSince(start) / 3600 }

    var deepest: String {
        if let s3 = s0i3, s3 > 0 { return "S0i3.0" }
        if let s2 = s0i2, s2 > 0 { return "S0i2.0" }
        if let p = slpS0Percent, p > 0 { return "SLP_S0" }
        if let pc = pc10, pc >= 90 { return "PC10" }
        if pc10 == nil { return "–" }
        return "shallow"
    }

    /// %/h, only on battery and for sleeps of an hour or more.
    var drainPerHour: Double? {
        guard !onAC, hours >= 1, let a = batteryStart, let b = batteryEnd, a >= b else { return nil }
        return (a - b) / hours
    }

    /// Percent used, on battery (any length).
    var drainPercent: Double? {
        guard !onAC, let a = batteryStart, let b = batteryEnd, a >= b else { return nil }
        return a - b
    }

    /// Average battery power over the sleep in W, from the mWh readings.
    /// The "after" reading is two minutes after the wake, so for a few-minute
    /// sleep this includes some awake time and reads high.
    var averageWatts: Double? {
        guard !onAC, hours * 60 >= 3, let a = energyStartMWh, let b = energyEndMWh, a >= b else { return nil }
        return (a - b) / 1000 / hours
    }

    /// The Drain column: %/h from an hour, the percent used below that, and W.
    var drainText: String {
        if onAC { return "on AC" }
        var parts: [String] = []
        if let d = drainPerHour { parts.append(String(format: "%.2f %%/h", d)) }
        else if let p = drainPercent { parts.append(String(format: "\u{2212}%.1f %%", p)) }
        if let w = averageWatts { parts.append(String(format: "%.2f W", w)) }
        if parts.isEmpty { return fromLog == true ? "not seen by the app" : "–" }
        return parts.joined(separator: " · ")
    }
}

/// What the app noted when the sleep began. Saved to disk too, so a sleep
/// still gets its battery figures when the app or the machine restarts
/// before the record is written (a reboot right after a wake).
struct PendingSleep: Codable {
    var start: Date
    var totalResidencyUs: Double?
    var battery: Double?
    var energyMWh: Double?
    var onAC: Bool
}

enum PendingStore {
    static var url: URL { HistoryStore.url.deletingLastPathComponent().appendingPathComponent("pending.json") }

    static func save(_ p: PendingSleep?) {
        guard let p else { try? FileManager.default.removeItem(at: url); return }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(p) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> PendingSleep? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(PendingSleep.self, from: data)
    }
}

/// pmset's log: sleeps since boot (for the status line) and the user sleeps
/// of the last two weeks (to backfill History).
enum PmsetLog {
    struct Result {
        var sinceBoot: SinceBoot?
        var sleeps: [SleepRecord] = []
        /// Every dark wake in the window, for the record of a sleep that just
        /// ended (no second pmset run).
        var darkWakeTimes: [Date] = []
        var ok = false
    }

    static func read(days: Double = 14) -> Result {
        let out = Shell.run("/usr/bin/pmset", ["-g", "log"], timeout: 30)
        guard out.status == 0 else { return Result() }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let boot = Shell.bootTime()
        let since = Date().addingTimeInterval(-days * 86400)
        // pmset prints its whole log (weeks, many MB): skip old and unrelated
        // lines with plain string tests before the regex and date parsing.
        let sinceText: Substring = {
            let g = DateFormatter()
            g.locale = Locale(identifier: "en_US_POSIX")
            g.dateFormat = "yyyy-MM-dd HH:mm:ss"
            return Substring(g.string(from: since.addingTimeInterval(-86400)))   // a day of slack for time zones
        }()
        var sb = SinceBoot()
        var sleeps: [SleepRecord] = []
        var darkTimes: [Date] = []
        var current: SleepRecord?
        var dark = 0

        for raw in out.output.split(separator: "\n") {
            guard raw.count > 26, raw.prefix(19) >= sinceText,
                  raw.contains("Sleep") || raw.contains("Wake") else { continue }
            let line = String(raw)
            guard let m = Shell.match(#"^([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} [+-][0-9]{4})\s+(\S+)\s+(.*)$"#, in: line),
                  let t = f.date(from: m[1]) else { continue }
            let type = m[2], msg = m[3]

            if let b = boot, t >= b {
                if type == "Sleep" && msg.contains("Entering Sleep state") {
                    sb.sleeps += 1
                    if let s = Shell.match(#"([0-9]+) secs *$"#, in: msg), let v = Double(s[1]) { sb.hoursAsleep += v / 3600 }
                }
                if msg.contains("DarkWake from") { sb.darkWakes += 1 }
            }

            // One user sleep: from the first "Entering Sleep" after a full
            // wake to the next full wake; maintenance re-sleeps and dark
            // wakes in between belong to it.
            if type == "Sleep" && msg.contains("Entering Sleep state") {
                if current == nil {
                    current = SleepRecord(id: ISO8601DateFormatter().string(from: t), start: t, end: t,
                                          onAC: msg.contains("Using AC"))
                    current?.fromLog = true
                    dark = 0
                }
            } else if msg.contains("DarkWake from") {
                darkTimes.append(t)
                if current != nil { dark += 1 }
            } else if type == "Wake" && (msg.hasPrefix("Wake from") || msg.hasPrefix("DarkWake to FullWake")) {
                if var c = current {
                    c.end = t
                    c.darkWakes = dark
                    c.wake = Shell.match(#"due to ([^ ]+)"#, in: msg)?[1]
                    if c.start >= since && c.end > c.start { sleeps.append(c) }
                    current = nil
                }
            }
        }
        return Result(sinceBoot: boot == nil ? nil : sb, sleeps: sleeps, darkWakeTimes: darkTimes, ok: true)
    }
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

    /// Remaining energy in mWh (raw capacity x voltage); nil when the gauge
    /// doesn't report both.
    static func energyMWh() -> Double? {
        let p = KextReader.properties(ofClass: "AppleSmartBattery")
        guard let mah = (p["AppleRawCurrentCapacity"] as? NSNumber)?.doubleValue,
              let mv = (p["Voltage"] as? NSNumber)?.doubleValue, mah > 0, mv > 0 else { return nil }
        return mah * mv / 1000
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
        let records = (try? d.decode([SleepRecord].self, from: data)) ?? []
        // Earlier versions added a backfilled row per maintenance re-sleep:
        // drop those once (see merge).
        let cleaned = merge(records.filter { $0.fromLog != true }, with: records.filter { $0.fromLog == true })
        if cleaned.count != records.count {
            historyLog.info("history: dropped \(records.count - cleaned.count) overlapping backfilled row(s)")
            save(cleaned)
        }
        return cleaned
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

    /// Adds sleeps from pmset's log the app didn't record itself (a record
    /// within 90 s of the same start counts as the same sleep).
    /// A logged sleep that overlaps one already there (the app's own record,
    /// or an earlier logged one: a maintenance re-sleep inside the same user
    /// sleep) is the same sleep and is left out; the earliest start wins.
    static func merge(_ records: [SleepRecord], with logged: [SleepRecord]) -> [SleepRecord] {
        var out = records
        for l in logged.sorted(by: { $0.start < $1.start }) {
            let same = out.contains { r in
                abs(r.start.timeIntervalSince(l.start)) < 90 ||
                (l.start < r.end.addingTimeInterval(-30) && r.start < l.end.addingTimeInterval(-30))
            }
            if !same { out.append(l) }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Builds the record of a sleep that just ended.
    /// Battery "after" comes later (fillBattery), once the gauge caught up.
    static func finish(_ p: PendingSleep, end: Date, darkWakeTimes: [Date]?) -> SleepRecord {
        let k = KextReader.read()
        let s = SleepSummary.from(k, tscFrequency: Shell.sysctlUInt64("machdep.tsc.frequency"))
        var r = SleepRecord(id: ISO8601DateFormatter().string(from: p.start), start: p.start, end: end,
                            onAC: p.onAC)
        if let times = darkWakeTimes {
            r.darkWakes = times.filter { $0 >= p.start.addingTimeInterval(-1) && $0 <= end.addingTimeInterval(1) }.count
        } else {
            r.darkWakes = darkWakes(from: p.start, to: end)
        }
        r.asleepSeconds = s.asleepSeconds
        // Before 0.10.22 the kext published "Total residency us" only after the
        // first wake: none at the first sleep after a boot means 0.
        let before = p.totalResidencyUs ?? ((s.sleepCount ?? 0) <= 1 ? 0 : nil)
        if let before, let after = k.number("Total residency us"), after >= before {
            // One stretch (no dark wake): the TSC length, not the wall clock.
            var span = end.timeIntervalSince(p.start)
            if r.darkWakes == 0, let t = s.asleepSeconds, t > 0, t <= span + 5 { span = t }
            if span > 0 { r.slpS0Percent = min(100, 100 * (after - before) / 1_000_000 / span) }
        }
        r.pc10 = s.pc10
        r.s0i2 = s.s0i2
        r.s0i3 = s.s0i3
        r.wake = s.wake
        r.batteryStart = p.battery
        r.energyStartMWh = p.energyMWh
        return r
    }

    /// The battery "after" values, two minutes after the wake (the gauge
    /// refreshes about once a minute).
    static func fillBattery(_ r: inout SleepRecord) {
        r.batteryEnd = Battery.read()?.percent
        r.energyEndMWh = Battery.energyMWh()
    }
}
