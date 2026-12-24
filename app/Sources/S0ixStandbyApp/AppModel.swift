import AppKit
import Foundation
import SwiftUI

/// Everything the views show, refreshed on demand, every 2 minutes and after
/// each wake. All reads are without root.
@MainActor
final class AppModel: ObservableObject {
    struct Setup {
        var kextVersion: String?
        var appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        var scriptsPath: String?
        var deepIdleSupported = false
        var sleepType: Int?
        var bootArgs = ""
        var nvramBootArgs = ""
        var wifiDriver: String?
        var cpuModel: Int?
        var dsmEnabled: Bool?
        var lpitStatus: String?
        var hpet: String?
        var powerButton: String?
        var blockerMap: String?
    }

    @Published private(set) var summary = SleepSummary()
    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var alreadySet: [String] = []
    @Published private(set) var suggestError: String?
    @Published private(set) var history: [SleepRecord] = HistoryStore.load()
    @Published private(set) var setup = Setup()
    /// Every property the kext publishes (Details pane).
    @Published private(set) var props: [String: Any] = [:]
    @Published private(set) var gpuHook = "not reported"
    /// A GPU restart in this boot, with WhateverXe's hang record saved.
    @Published private(set) var gpuHang: GpuHang?
    @Published private(set) var sinceBoot: SinceBoot?
    @Published private(set) var refreshing = false
    @Published private(set) var lastRefresh: Date?
    @Published var section: Pane? = .lastSleep
    @Published var report = ""
    @Published private(set) var makingReport = false
    /// Tests pane (Tests.swift): the running test, its status line, saved runs.
    @Published var activeTest: TestRun?
    @Published var testStatus: String?
    @Published var testRuns: [TestRun] = TestStore.load()

    /// The script's GitHub "latest release" lookup; off unless chosen in
    /// Setup check (the Toggle there binds the same defaults key).
    static let checkLatestKey = "checkLatestRelease"
    var checkLatestRelease: Bool { UserDefaults.standard.bool(forKey: Self.checkLatestKey) }

    private var timer: Timer?
    private var pending: PendingSleep?
    /// Keeps App Nap from delaying the record of a sleep.
    private var recordActivity: NSObjectProtocol?
    private var lastWake: Date?
    /// A wake whose sleep is recorded at the next refresh (two-step record:
    /// the row first, the battery "after" two minutes later).
    private var recordAtRefresh: Date?
    private var awaitingBatteryId: String?
    /// A pending sleep from before the app (or the machine) restarted: its
    /// battery figures go to the matching pmset-log row.
    private var orphan: PendingSleep? = PendingStore.load()

    init() {
        LoginItem.setDefaultOnce()
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // Read now, while the machine is still awake: the start of the
            // History record (SLP_S0 counter, battery).
            let k = KextReader.read()
            let b = Battery.read()
            let p = PendingSleep(start: Date(), totalResidencyUs: k.number("Total residency us"),
                                 battery: b?.percent, energyMWh: Battery.energyMWh(), onAC: b?.onAC ?? true)
            PendingStore.save(p)
            historyLog.info("willSleep: residency \(p.totalResidencyUs ?? -1) us, battery \(p.battery ?? -1) %")
            Task { @MainActor in self?.sleepStarting(p) }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            let woke = Date()
            historyLog.info("didWake")
            Task { @MainActor in
                self?.lastWake = woke
                self?.recordAtRefresh = woke
                if self?.recordActivity == nil {
                    self?.recordActivity = ProcessInfo.processInfo.beginActivity(
                        options: [.userInitiatedAllowingIdleSystemSleep], reason: "Recording the last sleep")
                }
            }
            // Give the kext a moment to publish the wake's figures; once
            // more a minute later, in case the first ran too early.
            for delay in [8.0, 60.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    Task { @MainActor in self?.refresh() }
                }
            }
            // The row appears with the first refresh after the wake; the
            // battery gauge refreshes about once a minute, so its "after"
            // values are filled in two minutes after the wake.
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                Task { @MainActor in
                    if self?.recordAtRefresh == woke { self?.recordSleep(woke: woke, darkWakeTimes: nil) }
                    self?.fillBattery()
                }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    /// The menu bar glyph for the last sleep, as a template image (macOS
    /// tints it for light and dark menu bars). nil = use menuSymbol.
    ///   MenuArmed   (filled moon)        SLP_S0 reached
    ///   MenuStandby (filled moon, dots)  PC10, no SLP_S0
    ///   MenuIdle    (outline moon)       no sleep measured yet
    ///   shallow keeps the warning triangle (menuSymbol)
    var menuImage: NSImage? {
        if gpuHang != nil { return nil }   // the warning symbol instead
        let name: String
        switch summary.level {
        case .deep: name = "MenuArmed"
        case .pc10: name = "MenuStandby"
        case .none: name = "MenuIdle"
        case .shallow: return nil
        }
        guard let img = NSImage(named: name) else { return nil }
        img.isTemplate = true
        img.size = NSSize(width: 18, height: 18)
        return img
    }

    var menuSymbol: String {
        if gpuHang != nil { return "exclamationmark.octagon" }
        switch summary.level {
        case .deep: return "moon.zzz.fill"
        case .pc10: return "moon.zzz"
        case .shallow: return "exclamationmark.triangle"
        case .none: return "moon"
        }
    }

    private var refreshStarted: Date?

    /// Refresh when the menu or window opens and the data is older than
    /// `maxAge` seconds.
    func refreshIfStale(maxAge: TimeInterval = 30) {
        guard let t = lastRefresh else { refresh(); return }
        if Date().timeIntervalSince(t) > maxAge { refresh() }
    }

    func refresh() {
        // A refresh that never came back (a script stuck across a sleep)
        // must not block every later one.
        if refreshing, let s = refreshStarted, Date().timeIntervalSince(s) < 180 { return }
        if refreshing { historyLog.error("refresh: previous one still running after 3 min, starting anew") }
        refreshing = true
        refreshStarted = Date()
        let network = checkLatestRelease
        Task.detached(priority: .utility) {
            let collected = AppModel.collect(network: network)
            await MainActor.run {
                self.apply(collected)
            }
        }
    }

    var lastRecord: SleepRecord? { history.last }

    private func sleepStarting(_ p: PendingSleep) {
        // Asleep again before the last sleep was recorded: record it now, with
        // the battery as it is (the next sleep starts from the same reading).
        if let w = lastWake, let old = pending, old.start < w { recordSleep(woke: w, darkWakeTimes: nil, battery: true) }
        else { fillBattery() }
        recordAtRefresh = nil
        pending = p
    }

    private func recordSleep(woke: Date, darkWakeTimes: [Date]?, battery: Bool = false) {
        recordAtRefresh = nil
        guard let p = pending, p.start < woke else {
            historyLog.info("record: no sleep noted before this wake (app started after it?)")
            return
        }
        pending = nil
        PendingStore.save(nil)
        if !battery { awaitingBatteryId = ISO8601DateFormatter().string(from: p.start) }
        // Off the main thread: without this refresh's dark wakes, finish()
        // runs pmset itself.
        Task.detached(priority: .utility) {
            var r = HistoryStore.finish(p, end: woke, darkWakeTimes: darkWakeTimes)
            if battery { HistoryStore.fillBattery(&r) }
            await MainActor.run {
                // Replaces a pmset-log entry for the same sleep, if one came first.
                self.history.removeAll { $0.fromLog == true && abs($0.start.timeIntervalSince(r.start)) < 90 }
                self.history.append(r)
                self.history.sort { $0.start < $1.start }
                HistoryStore.save(self.history)
                self.testRecorded(r)
                historyLog.info("recorded sleep of \(Int(r.hours * 60)) min, SLP_S0 \(r.slpS0Percent ?? -1) %")
            }
        }
    }

    /// Two minutes after the wake: the battery "after" values of the sleep
    /// recorded at the first refresh.
    private func fillBattery() {
        if let a = recordActivity { ProcessInfo.processInfo.endActivity(a); recordActivity = nil }
        guard let id = awaitingBatteryId, let i = history.firstIndex(where: { $0.id == id }) else { return }
        awaitingBatteryId = nil
        HistoryStore.fillBattery(&history[i])
        HistoryStore.save(history)
        testRecorded(history[i])
    }

    /// A sleep noted before a restart: give its battery figures to the row
    /// pmset's log provides for it. The "after" values only when the app is
    /// running again within 15 minutes of that wake.
    private func adoptOrphan() {
        guard let o = orphan else { return }
        if let i = history.firstIndex(where: { abs($0.start.timeIntervalSince(o.start)) < 90 }) {
            if history[i].fromLog == true {
                history[i].onAC = o.onAC
                history[i].batteryStart = o.battery
                history[i].energyStartMWh = o.energyMWh
                if Date().timeIntervalSince(history[i].end) < 900 { HistoryStore.fillBattery(&history[i]) }
                HistoryStore.save(history)
                historyLog.info("history: battery figures added to a sleep noted before a restart")
            }
            orphan = nil
            PendingStore.save(nil)
        } else if Date().timeIntervalSince(o.start) > 86400 {
            orphan = nil
            PendingStore.save(nil)
        }
    }

    func clearHistory() {
        history = []
        HistoryStore.save([])
    }

    func makeReport() {
        guard !makingReport else { return }
        makingReport = true
        Task.detached(priority: .utility) {
            let text = Scripts.report()
            await MainActor.run {
                self.report = text
                self.makingReport = false
            }
        }
    }

    func copyReport() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString("```\n\(report)\n```", forType: .string)
    }

    // MARK: - Collection (off the main thread)

    private struct Collected {
        var summary: SleepSummary
        var suggest: SuggestOutput?
        var suggestError: String?
        var props: [String: Any]
        var gpuHook: String
        var gpuHang: GpuHang?
        var setup: Setup
        var sinceBoot: SinceBoot?
        var logged: [SleepRecord]
        var darkWakeTimes: [Date]?
        /// When collect() began: a refresh that started before the wake
        /// doesn't record the sleep.
        var started: Date
    }

    nonisolated private static func collect(network: Bool) -> Collected {
        let started = Date()
        let k = KextReader.read()
        let summary = SleepSummary.from(k, tscFrequency: Shell.sysctlUInt64("machdep.tsc.frequency"))

        var setup = Setup()
        setup.kextVersion = KextReader.loadedVersion()
        setup.scriptsPath = Scripts.directory?.path
        let deep = KextReader.deepIdle()
        setup.deepIdleSupported = deep.supported
        setup.sleepType = deep.sleepType
        setup.bootArgs = Shell.sysctlString("kern.bootargs") ?? ""
        let nv = Shell.run("/usr/sbin/nvram", ["boot-args"], timeout: 10).output
        setup.nvramBootArgs = nv.split(separator: "\t", maxSplits: 1).dropFirst().first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        setup.wifiDriver = k.string("Wi-Fi driver")
        setup.cpuModel = k.number("CPU model").map { Int($0) }
        setup.dsmEnabled = k.props["DSM enabled"] as? Bool
        setup.lpitStatus = k.string("LPIT status")
        setup.hpet = k.string("HPET comparator fix")
        setup.powerButton = k.string("Power button")
        setup.blockerMap = k.string("SLP_S0 blocker report")

        let sg = Scripts.suggest(network: network)
        let pm = PmsetLog.read()
        return Collected(summary: summary,
                         suggest: sg.output,
                         suggestError: sg.error,
                         props: k.props,
                         gpuHook: DetailSections.whateverXeHook(),
                         gpuHang: GpuHang.check(),
                         setup: setup,
                         sinceBoot: pm.sinceBoot,
                         logged: pm.sleeps,
                         darkWakeTimes: pm.ok ? pm.darkWakeTimes : nil,
                         started: started)
    }

    private func apply(_ c: Collected) {
        summary = c.summary
        suggestions = c.suggest?.suggestions ?? []
        alreadySet = c.suggest?.alreadySet ?? []
        suggestError = c.suggestError
        props = c.props
        gpuHook = c.gpuHook
        gpuHang = c.gpuHang
        setup = c.setup
        sinceBoot = c.sinceBoot
        // The sleep that just ended: its row now, from this refresh's figures.
        if let w = recordAtRefresh, pending != nil, c.started >= w { recordSleep(woke: w, darkWakeTimes: c.darkWakeTimes) }
        let merged = HistoryStore.merge(history, with: c.logged)
        if merged.count != history.count {
            historyLog.info("history: added \(merged.count - self.history.count) sleep(s) from the pmset log")
            history = merged
            HistoryStore.save(history)
        }
        adoptOrphan()
        lastRefresh = Date()
        refreshing = false
        refreshStarted = nil
    }
}
