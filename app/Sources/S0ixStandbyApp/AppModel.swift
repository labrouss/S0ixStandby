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
    @Published private(set) var setup = Setup()
    @Published private(set) var sinceBoot: SinceBoot?
    @Published private(set) var refreshing = false
    @Published private(set) var lastRefresh: Date?
    @Published var section: Pane? = .lastSleep
    @Published var report = ""
    @Published private(set) var makingReport = false

    /// The script's GitHub "latest release" lookup; off unless chosen in
    /// Setup check (the Toggle there binds the same defaults key).
    static let checkLatestKey = "checkLatestRelease"
    var checkLatestRelease: Bool { UserDefaults.standard.bool(forKey: Self.checkLatestKey) }

    private var timer: Timer?

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // Give the kext a moment to publish the wake's figures.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                Task { @MainActor in self?.refresh() }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    var menuSymbol: String {
        switch summary.level {
        case .deep: return "moon.zzz.fill"
        case .pc10: return "moon.zzz"
        case .shallow: return "exclamationmark.triangle"
        case .none: return "moon"
        }
    }

    func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let network = checkLatestRelease
        Task.detached(priority: .utility) {
            let collected = AppModel.collect(network: network)
            await MainActor.run {
                self.apply(collected)
            }
        }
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
        var setup: Setup
        var sinceBoot: SinceBoot?
    }

    nonisolated private static func collect(network: Bool) -> Collected {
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

        return Collected(summary: summary,
                         suggest: Scripts.suggest(network: network),
                         setup: setup,
                         sinceBoot: SinceBoot.read())
    }

    private func apply(_ c: Collected) {
        summary = c.summary
        suggestions = c.suggest?.suggestions ?? []
        alreadySet = c.suggest?.alreadySet ?? []
        setup = c.setup
        sinceBoot = c.sinceBoot
        lastRefresh = Date()
        refreshing = false
    }
}
