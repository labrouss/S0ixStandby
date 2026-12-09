import Foundation

/// The last Deep Idle sleep, worked out from the kext's properties the same
/// way s0ix-status.sh does.
struct SleepSummary {
    enum Level {
        case none      // no sleep measured since boot (or no kext)
        case deep      // SLP_S0 reached
        case pc10      // package at PC10, no SLP_S0
        case shallow   // package not at PC10
    }

    var level: Level = .none
    var headline = "No sleep measured yet"
    var detail = ""
    var asleepSeconds: Double?
    var slpS0Percent: Double?
    var pc10: Int?
    var cc7: Int?
    var s0i2: Double?
    var s0i3: Double?
    var lpmEnable: Int?
    var wake: String?
    var display: String?
    var gpu: String?
    var stillOn: [String] = []
    var sleepCount: Int?
    /// Short device states at the sleep; nil when the kext doesn't manage it.
    var wifi: String?
    var audio: String?
    var ish: String?
    var hpet: String?

    /// S0i2.0 / S0i3.0 shares of the sleep, for the bar.
    var substateShares: (s0i2: Double, s0i3: Double)? {
        guard let total = asleepSeconds, total > 0, s0i2 != nil || s0i3 != nil else { return nil }
        return (min(1, (s0i2 ?? 0) / total), min(1, (s0i3 ?? 0) / total))
    }

    static func from(_ k: KextSnapshot, tscFrequency: UInt64?) -> SleepSummary {
        var s = SleepSummary()
        guard k.loaded else {
            s.headline = "S0ixStandby isn't loaded"
            s.detail = "Check the kext in config.plist, and that a PNP0D80 device exists."
            return s
        }
        s.sleepCount = k.number("Sleep count").map { Int($0) }

        let halt = k.dictionary("Last halt C-state percent") != nil ? "Last halt C-state percent" : "Last C-state percent"
        s.pc10 = k.percent(halt, "PC10")
        s.cc7 = k.percent(halt, "CC7 (boot core)")

        if let ticks = k.number("Last TSC ticks"), let f = tscFrequency, f > 0 {
            s.asleepSeconds = ticks / Double(f)
        }
        let residency = (k.number("Last residency us") ?? 0) / 1_000_000
        if let total = s.asleepSeconds, total > 0 {
            s.slpS0Percent = min(100, 100 * residency / total)
        }

        if let lpm = k.string("Last LPM substates") {
            s.s0i2 = Shell.match(#"S0i2\.0 ([0-9.]+)s"#, in: lpm).flatMap { Double($0[1]) }
            s.s0i3 = Shell.match(#"S0i3\.0 ([0-9.]+)s"#, in: lpm).flatMap { Double($0[1]) }
            s.lpmEnable = Shell.match(#"LPM_EN 0x([0-9a-fA-F]+)"#, in: lpm).flatMap { Int($0[1], radix: 16) }
        }

        s.wake = k.string("Last wake source")
        s.gpu = k.string("GPU state after sleep")
        s.stillOn = k.strings("Last SLP_S0 blockers at halt")
        if let w = k.string("Wi-Fi PCI power state") {
            s.wifi = w.contains("at sleep action D3") ? "D3" : (Shell.match(#"at sleep action (D[0-3])"#, in: w)?[1] ?? "?")
        }
        if let h = k.string("HDA PCI power state") {
            s.audio = h.contains("D3(") ? "D3" + (h.contains("PGCTL") ? ", gated" : "") : "on"
        }
        if let i = k.string("ISH PCI power state") {
            s.ish = i.contains("suspend ack") ? "suspended" : "not suspended"
        } else if let i = k.string("ISH PCI PM"), i.localizedCaseInsensitiveContains("pending") {
            s.ish = "not ready yet"
        }
        if let h = k.string("HPET comparator fix") {
            s.hpet = h.hasPrefix("on") ? "on" : (h.hasPrefix("off") ? "off" : "–")
        }
        if let d = k.string("Display power at sleep") {
            let dc9 = d.contains("DC9")
            let w1 = Shell.match(#"PWR_WELL_CTL1 (0x[0-9a-fA-F]+)"#, in: d)?[1] ?? "?"
            let w2 = Shell.match(#"CTL2 (0x[0-9a-fA-F]+)"#, in: d)?[1] ?? "?"
            let off = (Int(w1.dropFirst(2), radix: 16) ?? 1) == 0 && (Int(w2.dropFirst(2), radix: 16) ?? 1) == 0
            s.display = (dc9 ? "DC9" : "no DC9") + (off ? ", wells off" : ", wells on (\(w1), \(w2))")
        }

        guard s.pc10 != nil || s.asleepSeconds != nil else {
            s.headline = "No sleep measured yet"
            s.detail = "Sleep for a few minutes, then wake."
            return s
        }
        let length = s.asleepSeconds.map(Self.duration) ?? "?"
        if residency > 0 {
            s.level = .deep
            if let s3 = s.s0i3, s3 > 0 {
                s.headline = "Last sleep reached S0i3.0"
            } else if let s2 = s.s0i2, s2 > 0 {
                s.headline = "Last sleep reached S0i2.0"
            } else {
                s.headline = "Last sleep reached SLP_S0"
            }
        } else if (s.pc10 ?? 0) >= 90 {
            s.level = .pc10
            s.headline = "PC10, but no SLP_S0"
        } else {
            s.level = .shallow
            s.headline = "Package stayed shallow (PC10 \(s.pc10 ?? 0) %)"
        }
        s.detail = "\(length) in the last Deep Idle stretch"
        return s
    }

    static func duration(_ seconds: Double) -> String {
        if seconds >= 3600 { return String(format: "%.1f h", seconds / 3600) }
        if seconds >= 60 { return String(format: "%.1f min", seconds / 60) }
        return String(format: "%.0f s", seconds)
    }
}

/// Sleeps and dark wakes since boot, from pmset's log (as s0ix-status.sh).
struct SinceBoot {
    var sleeps = 0
    var darkWakes = 0
    var hoursAsleep = 0.0

    static func read() -> SinceBoot? {
        guard let boot = Shell.bootTime() else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let bootText = formatter.string(from: boot)

        let log = Shell.run("/usr/bin/pmset", ["-g", "log"], timeout: 30).output
        var r = SinceBoot()
        for line in log.split(separator: "\n") where line.count >= 19 {
            guard String(line.prefix(19)) >= bootText else { continue }
            if line.contains("Entering Sleep state") {
                r.sleeps += 1
                if let m = Shell.match(#"([0-9]+) secs *$"#, in: String(line)), let s = Double(m[1]) {
                    r.hoursAsleep += s / 3600
                }
            }
            if line.contains("DarkWake from") { r.darkWakes += 1 }
        }
        return r
    }
}
