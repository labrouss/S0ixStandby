import AppKit
import SwiftUI

/// PMT telemetry (-s0ixpmtdump): the counters read at the Deep Idle sleep
/// action and at wake. Saved sleeps use the same folder and JSON format as
/// macos/pmt-diff.py, so the app and the script can compare each other's.
struct PmtSnapshot: Codable, Equatable {
    struct Region: Codable, Equatable {
        var guid: UInt32
        var size: UInt32
        var sleep: String   // base64
        var wake: String
    }
    var name: String
    var saved: String
    var pc10: Int
    var pc8: Int
    var slp_s0_us: Int
    var tsc_ticks: UInt64
    var regions: [Region]

    var label: String {
        "\(name): PC10 \(pc10) %, PC8 \(pc8) %, SLP_S0 \(String(format: "%.1f", Double(slp_s0_us) / 1e6)) s, saved \(saved)"
    }

    static var dir: URL {
        HistoryStore.url.deletingLastPathComponent().appendingPathComponent("pmt", isDirectory: true)
    }

    /// The last sleep, from the kext's properties.
    static func from(_ props: [String: Any]) -> PmtSnapshot? {
        guard let arr = props["PMT last sleep data"] as? [[String: Any]], !arr.isEmpty else { return nil }
        let regions: [Region] = arr.compactMap { r in
            guard let s = r["At sleep"] as? Data, let w = r["At wake"] as? Data else { return nil }
            return Region(guid: (r["GUID"] as? NSNumber)?.uint32Value ?? 0,
                          size: (r["Size"] as? NSNumber)?.uint32Value ?? 0,
                          sleep: s.base64EncodedString(), wake: w.base64EncodedString())
        }
        let cs = props["Last C-state percent"] as? [String: Any]
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return PmtSnapshot(name: "last sleep", saved: f.string(from: Date()),
                           pc10: (cs?["PC10"] as? NSNumber)?.intValue ?? -1,
                           pc8: (cs?["PC8"] as? NSNumber)?.intValue ?? -1,
                           slp_s0_us: (props["Last residency us"] as? NSNumber)?.intValue ?? 0,
                           tsc_ticks: (props["Last TSC ticks"] as? NSNumber)?.uint64Value ?? 0,
                           regions: regions)
    }

    static func saved() -> [PmtSnapshot] {
        guard let names = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return names.filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }.compactMap {
            (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(PmtSnapshot.self, from: $0) }
        }
    }

    func save(as name: String) throws -> URL {
        var copy = self
        copy.name = name
        try FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let url = Self.dir.appendingPathComponent(name + ".json")
        try JSONEncoder().encode(copy).write(to: url, options: .atomic)
        return url
    }
}

enum PmtMath {
    static func qwords(_ b64: String) -> [UInt64] {
        guard let d = Data(base64Encoded: b64) else { return [] }
        return stride(from: 0, to: d.count - 7, by: 8).map { i in
            d[d.startIndex + i ..< d.startIndex + i + 8].enumerated().reduce(UInt64(0)) { $0 | (UInt64($1.element) << (8 * UInt64($1.offset))) }
        }
    }

    static func deltas(_ r: PmtSnapshot.Region) -> [UInt64] {
        let s = qwords(r.sleep), w = qwords(r.wake)
        return (0 ..< min(s.count, w.count)).map { w[$0] &- s[$0] }
    }

    struct Moved: Identifiable { let id: Int; let offset: Int; let delta: UInt64 }

    struct Diff: Identifiable {
        let id: Int
        let offset: Int
        let a: UInt64
        let b: UInt64
        let why: String
        let rank: (Int, Double)
    }

    /// Same rule as pmt-diff.py: moved in one sleep only first, then a rate
    /// (per TSC tick of the sleep) more than 4x apart.
    static func compare(_ ra: PmtSnapshot.Region, _ ta: UInt64, _ rb: PmtSnapshot.Region, _ tb: UInt64) -> [Diff] {
        let da = deltas(ra), db = deltas(rb)
        let fa = Double(max(ta, 1)), fb = Double(max(tb, 1))
        var out: [Diff] = []
        for i in 0 ..< min(da.count, db.count) where da[i] != db[i] {
            let x = da[i], y = db[i]
            if (x == 0) != (y == 0) {
                out.append(Diff(id: i, offset: i * 8, a: x, b: y, why: "moved in one only", rank: (0, -Double(x &+ y))))
                continue
            }
            let rx = Double(x) / fa, ry = Double(y) / fb
            let ratio = max(rx, ry) / max(min(rx, ry), 1e-30)
            if ratio > 4 {
                out.append(Diff(id: i, offset: i * 8, a: x, b: y, why: String(format: "rate ×%.1f", ratio), rank: (1, -ratio)))
            }
        }
        return out.sorted { $0.rank.0 != $1.rank.0 ? $0.rank.0 < $1.rank.0 : $0.rank.1 < $1.rank.1 }
    }
}

struct PmtView: View {
    @EnvironmentObject private var model: AppModel
    @State private var saved: [PmtSnapshot] = PmtSnapshot.saved()
    @State private var saveName = "pc10"
    @State private var message: String?
    @State private var compareA: String = ""
    @State private var compareB: String = "last sleep"

    private var last: PmtSnapshot? { PmtSnapshot.from(model.props) }

    private var choices: [PmtSnapshot] {
        (last.map { [$0] } ?? []) + saved
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("PMT telemetry").font(.largeTitle.bold())
            Text("Intel's hardware telemetry counters, read at the Deep Idle sleep action and again at wake (-s0ixpmtdump, read only). Save a good sleep (PC10) and a bad one (PC8), then compare: counters that move in only one of them point at the unit that holds the package.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            GroupBox("Status") {
                VStack(alignment: .leading, spacing: 6) {
                    InfoRow(label: "Telemetry", value: model.props["PMT telemetry"] as? String ?? "off: add -s0ixpmtdump to the boot-args")
                    InfoRow(label: "Last sleep", value: model.props["PMT last sleep"] as? String)
                }.padding(4)
            }

            if let l = last {
                GroupBox("Last sleep") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l.label).font(.callout)
                        ForEach(Array(l.regions.enumerated()), id: \.offset) { _, r in
                            movedList(r)
                        }
                        HStack {
                            TextField("Name", text: $saveName).textFieldStyle(.roundedBorder).frame(width: 160)
                            Button("Save this sleep") { save(l) }.disabled(saveName.isEmpty)
                            if let m = message { Text(m).font(.caption).foregroundStyle(.secondary) }
                        }
                    }.padding(4)
                }
            }

            GroupBox("Compare two sleeps") {
                VStack(alignment: .leading, spacing: 8) {
                    if choices.count < 2 {
                        Text("Save at least one sleep, then compare it with the last sleep or another saved one.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Picker("A", selection: $compareA) {
                                ForEach(choices, id: \.name) { Text($0.name).tag($0.name) }
                            }.frame(width: 220)
                            Picker("B", selection: $compareB) {
                                ForEach(choices, id: \.name) { Text($0.name).tag($0.name) }
                            }.frame(width: 220)
                            Button("Copy") { copy(comparisonText()) }
                        }
                        comparison()
                    }
                }.padding(4)
            }
            Text("Saved in \(PmtSnapshot.dir.path); the same files as macos/pmt-diff.py. Offsets are byte offsets in the region; Intel describes them per GUID in github.com/intel/Intel-PMT.")
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .onAppear {
            saved = PmtSnapshot.saved()
            if compareA.isEmpty { compareA = saved.first?.name ?? "" }
        }
    }

    private func movedList(_ r: PmtSnapshot.Region) -> some View {
        let d = PmtMath.deltas(r)
        let moved = d.enumerated().filter { $0.element != 0 }
            .map { PmtMath.Moved(id: $0.offset, offset: $0.offset * 8, delta: $0.element) }
            .sorted { $0.delta > $1.delta }
        return VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "GUID 0x%08x (%u bytes): %d of %d counters moved", r.guid, r.size, moved.count, d.count))
                .font(.callout.bold())
            ForEach(Array(moved.prefix(20))) { m in
                Text(String(format: "+0x%04x   delta %llu", m.offset, m.delta))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            if moved.count > 20 { Text("… \(moved.count - 20) more").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func snap(_ name: String) -> PmtSnapshot? { choices.first { $0.name == name } }

    private struct RegionDiff: Identifiable { let id: UInt32; let rows: [PmtMath.Diff] }

    private func diffs() -> [RegionDiff] {
        guard let a = snap(compareA), let b = snap(compareB), compareA != compareB else { return [] }
        return a.regions.compactMap { ra in
            guard let rb = b.regions.first(where: { $0.guid == ra.guid }) else { return nil }
            return RegionDiff(id: ra.guid, rows: PmtMath.compare(ra, a.tsc_ticks, rb, b.tsc_ticks))
        }
    }

    @ViewBuilder private func comparison() -> some View {
        if let a = snap(compareA), let b = snap(compareB), compareA != compareB {
            Text("A = \(a.label)").font(.caption)
            Text("B = \(b.label)").font(.caption)
            ForEach(diffs()) { rd in
                Text(String(format: "GUID 0x%08x: %d counters differ", rd.id, rd.rows.count)).font(.callout.bold())
                ForEach(Array(rd.rows.prefix(40))) { r in
                    Text(String(format: "+0x%04x   A %-20llu B %-20llu %@", r.offset, r.a, r.b, r.why))
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        } else {
            Text("Pick two different sleeps.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func comparisonText() -> String {
        guard let a = snap(compareA), let b = snap(compareB) else { return "" }
        var lines = ["A = \(a.label)", "B = \(b.label)"]
        for rd in diffs() {
            lines.append(String(format: "GUID 0x%08x: %d counters differ", rd.id, rd.rows.count))
            for r in rd.rows.prefix(80) {
                lines.append(String(format: "  +0x%04x  A %-20llu B %-20llu %@", r.offset, r.a, r.b, r.why))
            }
        }
        return lines.joined(separator: "\n")
    }

    private func save(_ l: PmtSnapshot) {
        do {
            let url = try l.save(as: saveName)
            message = "Saved as \(url.lastPathComponent)"
            saved = PmtSnapshot.saved()
            if compareA.isEmpty || compareA == "last sleep" { compareA = saveName }
        } catch {
            message = "Not saved: \(error.localizedDescription)"
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
