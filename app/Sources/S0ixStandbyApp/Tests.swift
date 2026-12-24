import AppKit
import Foundation
import SwiftUI

// MARK: - Model

/// One sleep of a test run: the History record plus what the kext reported
/// at that wake (the figures the issues ask for).
struct TestSleep: Codable, Hashable, Identifiable {
    var record: SleepRecord
    var pme: String?
    var blockers: [String] = []
    var ish: String?
    var id: String { record.id }
}

/// A sleep test: N RTC-woken sleeps of one length, with the boot-args and
/// kext version of that boot, so two runs (for example with and without a
/// flag, a reboot apart) can be compared.
struct TestRun: Codable, Hashable, Identifiable {
    var id: String
    var started: Date
    var ended: Date?
    var label: String
    var lengthSeconds: Int
    var count: Int
    var bootArgs: String
    var kextVersion: String?
    var sleeps: [TestSleep] = []
    var outcome: String?

    private func average(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    var slpS0: Double? { average(sleeps.compactMap { $0.record.slpS0Percent }) }
    var pc10: Double? { average(sleeps.compactMap { $0.record.pc10.map { Double($0) } }) }
    /// S0i3.0 share of the measured sleep, in %.
    var s0i3Share: Double? {
        average(sleeps.compactMap { s in
            guard let t = s.record.asleepSeconds, t > 0, let v = s.record.s0i3 else { return nil }
            return min(100, 100 * v / t)
        })
    }
    var watts: Double? { average(sleeps.compactMap { $0.record.averageWatts }) }
    var darkWakes: Int { sleeps.compactMap { $0.record.darkWakes }.reduce(0, +) }

    var title: String {
        let what = "\(count) × \(SleepSummary.duration(Double(lengthSeconds)))"
        return label.isEmpty ? what : "\(label) — \(what)"
    }
}

enum TestStore {
    static var url: URL { HistoryStore.url.deletingLastPathComponent().appendingPathComponent("tests.json") }

    static func load() -> [TestRun] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([TestRun].self, from: data)) ?? []
    }

    static func save(_ runs: [TestRun]) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? e.encode(Array(runs.suffix(30))) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static let stopFile = URL(fileURLWithPath: "/tmp/S0ixStandby-test.stop")
}

enum TestReport {
    static func pct(_ v: Double?) -> String { v.map { String(format: "%.1f %%", $0) } ?? "–" }

    static func row(_ i: Int, _ s: TestSleep) -> String {
        let r = s.record
        let length = SleepSummary.duration(r.asleepSeconds ?? r.hours * 3600)
        let s0i3: String = {
            guard let t = r.asleepSeconds, t > 0, let v = r.s0i3 else { return "–" }
            return String(format: "%.0f s (%.0f %%)", v, min(100, 100 * v / t))
        }()
        let pc10 = r.pc10.map { String($0) + " %" } ?? "–"
        let dark = r.darkWakes.map { String($0) } ?? "–"
        let wake = r.wake ?? "–", pme = s.pme ?? "–"
        return "| \(i) | \(length) | \(pct(r.slpS0Percent)) | \(pc10) | \(s0i3) | \(dark) | \(r.drainText) | \(wake) | \(pme) |"
    }

    /// A run as a GitHub comment (Markdown table), redacted.
    static func markdown(_ run: TestRun) -> String {
        var out = "**Sleep test: \(run.title)**, S0ixStandby \(run.kextVersion ?? "?"), "
            + "\(run.started.formatted(date: .abbreviated, time: .shortened))\n\n"
        out += "boot-args: `\(run.bootArgs)`\n\n"
        out += "| # | Length | SLP_S0 | PC10 | S0i3.0 | Dark wakes | Drain | Wake | PME at wake |\n"
        out += "|---|---|---|---|---|---|---|---|---|\n"
        for (i, s) in run.sleeps.enumerated() { out += row(i + 1, s) + "\n" }
        out += "\nAverage: SLP_S0 \(pct(run.slpS0)), S0i3.0 \(pct(run.s0i3Share)) of the sleep"
        if let w = run.watts { out += String(format: ", %.2f W", w) }
        out += ", \(run.darkWakes) dark wake(s)"
        if let last = run.sleeps.last, !last.blockers.isEmpty {
            out += "; still powered at the last halt: \(last.blockers.joined(separator: ", "))"
        }
        if let o = run.outcome { out += "\n\n_\(o)_" }
        return Redactor.redact(out) + "\n"
    }

    /// Two runs side by side, with the boot-args that differ.
    static func compare(_ a: TestRun, _ b: TestRun) -> String {
        let ta = Set(a.bootArgs.split(separator: " ").map(String.init))
        let tb = Set(b.bootArgs.split(separator: " ").map(String.init))
        var out = "**A/B: \(a.title) vs \(b.title)**\n\n"
        out += "| | A | B |\n|---|---|---|\n"
        out += "| SLP_S0 | \(pct(a.slpS0)) | \(pct(b.slpS0)) |\n"
        out += "| PC10 | \(pct(a.pc10)) | \(pct(b.pc10)) |\n"
        out += "| S0i3.0 share | \(pct(a.s0i3Share)) | \(pct(b.s0i3Share)) |\n"
        out += "| Power | \(a.watts.map { String(format: "%.2f W", $0) } ?? "–") | \(b.watts.map { String(format: "%.2f W", $0) } ?? "–") |\n"
        out += "| Dark wakes | \(a.darkWakes) | \(b.darkWakes) |\n"
        out += "| Sleeps | \(a.sleeps.count) | \(b.sleeps.count) |\n"
        out += "| Kext | \(a.kextVersion ?? "?") | \(b.kextVersion ?? "?") |\n"
        let onlyA = ta.subtracting(tb).sorted(), onlyB = tb.subtracting(ta).sorted()
        out += "\nOnly in A: \(onlyA.isEmpty ? "–" : onlyA.map { "`\($0)`" }.joined(separator: " "))"
        out += "  \nOnly in B: \(onlyB.isEmpty ? "–" : onlyB.map { "`\($0)`" }.joined(separator: " "))\n"
        return Redactor.redact(out)
    }
}

extension AppModel {
    var testRunning: Bool { activeTest != nil }

    /// Starts a test: waits for the ISH when -s0ixishpm is set and it isn't
    /// ready yet (a sleep before that isn't representative), then runs
    /// s0ix-sleeptest.sh with one administrator prompt. Each sleep is
    /// recorded by the usual History path and added to the run.
    func startTest(lengthSeconds: Int, count: Int, label: String) {
        guard activeTest == nil else { return }
        guard let dir = Scripts.directory,
              FileManager.default.fileExists(atPath: dir.appendingPathComponent("s0ix-sleeptest.sh").path) else {
            testStatus = "s0ix-sleeptest.sh wasn't found next to the other scripts."
            return
        }
        let script = dir.appendingPathComponent("s0ix-sleeptest.sh").path
        try? FileManager.default.removeItem(at: TestStore.stopFile)
        activeTest = TestRun(id: ISO8601DateFormatter().string(from: Date()), started: Date(), label: label,
                             lengthSeconds: lengthSeconds, count: count, bootArgs: setup.bootArgs,
                             kextVersion: setup.kextVersion)
        testStatus = "Checking…"
        Task {
            // ISH bring-up first, when it is pending.
            while self.activeTest != nil {
                let ish = await Task.detached { KextReader.read().string("ISH PCI PM") }.value
                guard let ish, ish.localizedCaseInsensitiveContains("pending") else { break }
                self.testStatus = "Waiting for the ISH (\"ISH PCI PM\": \(ish))"
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
            guard self.activeTest != nil else { return }
            self.activeTest?.started = Date()
            self.testStatus = "Running: sleep 1 of \(count). The Mac sleeps and wakes by itself; leave it alone."
            let source = "do shell script \"/bin/bash \" & quoted form of \"\(script)\" & \" \(count) \(lengthSeconds)\" with administrator privileges"
            let timeout = Double(count * (lengthSeconds + 150) + 600)
            let result = await Task.detached {
                Shell.run("/usr/bin/osascript", ["-e", source], timeout: timeout)
            }.value
            // The last sleep's row comes a few seconds after the wake, its
            // battery figures two minutes later.
            if result.status == 0 { self.testStatus = "Finishing: waiting for the last sleep's battery figures…" }
            try? await Task.sleep(nanoseconds: result.status == 0 ? 130_000_000_000 : 1_000_000_000)
            self.finishTest(result)
        }
    }

    func stopTest() {
        guard activeTest != nil else { return }
        FileManager.default.createFile(atPath: TestStore.stopFile.path, contents: nil)
        testStatus = "Stopping after the current sleep…"
    }

    private func finishTest(_ result: Shell.Result) {
        guard var run = activeTest else { return }
        run.ended = Date()
        let tail = result.output.split(separator: "\n").last.map(String.init) ?? ""
        switch result.status {
        case 0: run.outcome = nil
        case 4: run.outcome = "Stopped early."
        default:
            run.outcome = result.output.contains("-128") ? "Cancelled at the administrator prompt."
                : "The test script ended with status \(result.status): \(tail)"
        }
        activeTest = nil
        if !run.sleeps.isEmpty {
            testRuns.append(run)
            TestStore.save(testRuns)
        }
        testStatus = run.sleeps.isEmpty
            ? (run.outcome ?? "No sleep was recorded (did the Mac sleep?).")
            : "Done: \(run.sleeps.count) sleep(s) recorded." + (run.outcome.map { " " + $0 } ?? "")
    }

    /// Called when History records a sleep (and again with its battery
    /// figures): adds it to the running test, or updates it in a saved one.
    func testRecorded(_ r: SleepRecord) {
        if var run = activeTest, r.start >= run.started.addingTimeInterval(-5) {
            let k = KextReader.read()
            let entry = TestSleep(record: r, pme: k.string("PME status at wake"),
                                  blockers: k.strings("Last SLP_S0 blockers at halt"),
                                  ish: k.string("ISH PCI power state"))
            if let i = run.sleeps.firstIndex(where: { $0.id == r.id }) { run.sleeps[i].record = r }
            else { run.sleeps.append(entry) }
            activeTest = run
            if run.sleeps.count < run.count {
                testStatus = "Running: \(run.sleeps.count) of \(run.count) recorded, next sleep in about 90 s."
            }
            return
        }
        for i in testRuns.indices.reversed() {
            if let j = testRuns[i].sleeps.firstIndex(where: { $0.id == r.id }) {
                testRuns[i].sleeps[j].record = r
                TestStore.save(testRuns)
                return
            }
        }
    }

    func deleteTest(_ id: String) {
        testRuns.removeAll { $0.id == id }
        TestStore.save(testRuns)
    }

    func copy(_ text: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

// MARK: - Views

struct TestsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("testMinutes") private var minutes = 4
    @AppStorage("testCount") private var count = 1
    @State private var label = ""
    @State private var compareA: String?
    @State private var compareB: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tests").font(.largeTitle.bold())
            Text("Sleep tests the way the GitHub issues ask for them: RTC-woken sleeps of a fixed length, recorded with the kext's figures, saved with this boot's boot-args, and ready to paste as a reply.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Sleep test").font(.headline)
                    HStack(spacing: 24) {
                        Stepper("Length: \(minutes) min", value: $minutes, in: 1...30)
                        Stepper("Sleeps: \(count)", value: $count, in: 1...5)
                    }
                    TextField("Label (for example \"with -s0ixpcidump\")", text: $label)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 420)
                    checks
                    HStack {
                        if model.testRunning {
                            ProgressView().controlSize(.small)
                            Button("Stop after this sleep") { model.stopTest() }
                        } else {
                            Button("Start") { model.startTest(lengthSeconds: minutes * 60, count: count, label: label) }
                                .keyboardShortcut(.defaultAction)
                        }
                        if let s = model.testStatus {
                            Text(s).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Text("One administrator prompt per test (pmset's RTC wake needs root). Between sleeps the Mac stays awake about 90 s so each sleep is recorded. The same test from Terminal: sudo bash s0ix-sleeptest.sh \(count) \(minutes * 60)")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let run = model.activeTest, !run.sleeps.isEmpty {
                TestRunPanel(run: run, live: true)
            }

            if model.testRuns.count >= 2 { comparePanel }

            ForEach(model.testRuns.reversed()) { run in
                TestRunPanel(run: run, live: false)
            }
        }
    }

    /// What makes a result representative, checked before the start.
    private var checks: some View {
        let onAC = Battery.read()?.onAC ?? false
        let ish = model.props["ISH PCI PM"] as? String
        let ishPending = ish?.localizedCaseInsensitiveContains("pending") ?? false
        return VStack(alignment: .leading, spacing: 4) {
            Label(onAC ? "On AC: drain and power figures need battery" : "On battery",
                  systemImage: onAC ? "exclamationmark.triangle" : "checkmark.circle")
                .foregroundStyle(onAC ? Theme.warn : Theme.good)
            if ishPending {
                Label("ISH not ready yet: the test waits for it", systemImage: "clock")
                    .foregroundStyle(Theme.warn)
            }
            if model.setup.kextVersion == nil {
                Label("S0ixStandby isn't loaded", systemImage: "xmark.octagon").foregroundStyle(Theme.bad)
            }
        }
        .font(.callout)
    }

    private var comparePanel: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("Compare two runs").font(.headline)
                HStack {
                    Picker("A", selection: $compareA) {
                        Text("–").tag(String?.none)
                        ForEach(model.testRuns.reversed()) { Text(runName($0)).tag(String?.some($0.id)) }
                    }
                    Picker("B", selection: $compareB) {
                        Text("–").tag(String?.none)
                        ForEach(model.testRuns.reversed()) { Text(runName($0)).tag(String?.some($0.id)) }
                    }
                }
                if let a = model.testRuns.first(where: { $0.id == compareA }),
                   let b = model.testRuns.first(where: { $0.id == compareB }) {
                    let text = TestReport.compare(a, b)
                    Text(text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Button("Copy as GitHub reply") { model.copy(text + "\n" + TestReport.markdown(a) + "\n" + TestReport.markdown(b)) }
                } else {
                    Text("Pick two runs, for example the same test with and without a boot-arg (a reboot apart).")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func runName(_ r: TestRun) -> String {
        r.started.formatted(date: .abbreviated, time: .shortened) + "  " + r.title
    }
}

struct TestRunPanel: View {
    @EnvironmentObject private var model: AppModel
    let run: TestRun
    let live: Bool

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(live ? "Running: \(run.title)" : run.title).font(.headline)
                    Spacer()
                    Text(run.started.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        ForEach(["#", "Length", "SLP_S0", "PC10", "S0i3.0", "Dark wakes", "Drain", "Wake", "PME at wake"], id: \.self) {
                            Text($0).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(Array(run.sleeps.enumerated()), id: \.element.id) { i, s in
                        GridRow {
                            Text("\(i + 1)")
                            Text(SleepSummary.duration(s.record.asleepSeconds ?? s.record.hours * 3600))
                            Text(TestReport.pct(s.record.slpS0Percent))
                            Text(s.record.pc10.map { String($0) + " %" } ?? "–")
                            Text(s0i3(s.record))
                            Text(s.record.darkWakes.map { String($0) } ?? "–")
                            Text(s.record.drainText)
                            Text(s.record.wake ?? "–").lineLimit(1)
                            Text(pmeShort(s.pme)).lineLimit(1)
                        }
                        .font(.callout.monospacedDigit())
                    }
                }
                Text("Average: SLP_S0 \(TestReport.pct(run.slpS0)), S0i3.0 \(TestReport.pct(run.s0i3Share)) of the sleep"
                     + (run.watts.map { String(format: ", %.2f W", $0) } ?? "")
                     + ", \(run.darkWakes) dark wake(s)")
                    .font(.callout)
                Text("boot-args: \(run.bootArgs)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let o = run.outcome { Text(o).font(.caption).foregroundStyle(Theme.warn) }
                if !live {
                    HStack {
                        Button("Copy as GitHub reply") { model.copy(TestReport.markdown(run)) }
                        Button("Delete", role: .destructive) { model.deleteTest(run.id) }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func s0i3(_ r: SleepRecord) -> String {
        guard let t = r.asleepSeconds, t > 0, let v = r.s0i3 else { return "–" }
        return String(format: "%.0f %%", min(100, 100 * v / t))
    }

    private func pmeShort(_ p: String?) -> String {
        guard let p else { return "–" }
        return p.hasPrefix("none") ? "none" : p
    }
}
