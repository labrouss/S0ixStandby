import AppKit
import SwiftUI

extension AppModel {
    enum Pane: String, CaseIterable, Identifiable {
        case lastSleep = "Last sleep"
        case suggestions = "What to try next"
        case setup = "Setup check"
        case report = "Report for GitHub"

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .lastSleep: return "moon.zzz"
            case .suggestions: return "lightbulb"
            case .setup: return "checklist"
            case .report: return "doc.text"
            }
        }
    }
}

struct MainWindow: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.section) {
                ForEach(AppModel.Pane.allCases) { s in
                Label {
                    HStack {
                        Text(s.rawValue)
                        if s == .suggestions, !model.suggestions.isEmpty {
                            Spacer()
                            Text("\(model.suggestions.count)").foregroundStyle(Theme.warn).fontWeight(.semibold)
                        }
                    }
                } icon: {
                    Image(systemName: s.symbol)
                }
                .tag(s)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            ScrollView {
                Group {
                    switch model.section ?? .lastSleep {
                    case .lastSleep: LastSleepView()
                    case .suggestions: SuggestionsView()
                    case .setup: SetupView()
                    case .report: ReportView()
                    }
                }
                .padding(24)
                .frame(maxWidth: 900, alignment: .leading)
            }
            .toolbar {
                ToolbarItem {
                    Button { model.refresh() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.refreshing)
                }
            }
        }
    }
}

struct LastSleepView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let s = model.summary
        VStack(alignment: .leading, spacing: 20) {
            Text("Last sleep").font(.largeTitle.bold())
            StatusCard(summary: s, sinceBoot: model.sinceBoot, large: true)

            if s.level != .none {
                GroupBox("Details") {
                    VStack(spacing: 6) {
                        InfoRow(label: "Woke by", value: s.wake)
                        InfoRow(label: "Display at sleep", value: s.display)
                        InfoRow(label: "GPU", value: s.gpu)
                        InfoRow(label: "S0i2.0 / S0i3.0", value: substates(s))
                        InfoRow(label: "Sleeps counted by the kext", value: s.sleepCount.map { String($0) })
                        InfoRow(label: "PCH blocks still on at the halt",
                                value: s.stillOn.isEmpty ? "none" : s.stillOn.joined(separator: ", "))
                    }
                    .padding(6)
                }
            }

            if !model.suggestions.isEmpty {
                Text("What to try next").font(.title3.bold())
                ForEach(model.suggestions) { SuggestionCard(suggestion: $0) }
            }
            if let t = model.lastRefresh {
                Text("Updated \(t.formatted(date: .omitted, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func substates(_ s: SleepSummary) -> String? {
        guard s.s0i2 != nil || s.s0i3 != nil else { return nil }
        var t = String(format: "%.1f s / %.1f s", s.s0i2 ?? 0, s.s0i3 ?? 0)
        if let en = s.lpmEnable { t += String(format: " (LPM_EN 0x%x)", en) }
        return t
    }
}

struct SuggestionsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What to try next").font(.largeTitle.bold())
            Text("Hints from what worked on other machines, not a verdict. Change one thing at a time, then sleep and check again.")
                .foregroundStyle(.secondary)
            if model.suggestions.isEmpty {
                Label("Nothing to suggest: CPU, package and SLP_S0 look fine.", systemImage: "checkmark.circle")
                    .foregroundStyle(Theme.good)
            } else {
                ForEach(model.suggestions) { SuggestionCard(suggestion: $0) }
            }
            if !model.alreadySet.isEmpty {
                GroupBox("Already set this boot (not suggested again)") {
                    Text(model.alreadySet.joined(separator: "  "))
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                }
            }
        }
    }
}

struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(AppModel.checkLatestKey) private var checkLatest = false

    var body: some View {
        let s = model.setup
        VStack(alignment: .leading, spacing: 16) {
            Text("Setup check").font(.largeTitle.bold())

            GroupBox("Versions") {
                VStack(spacing: 6) {
                    InfoRow(label: "Kext loaded", value: s.kextVersion ?? "not loaded")
                    InfoRow(label: "App", value: s.appVersion)
                    InfoRow(label: "Scripts", value: s.scriptsPath ?? "not found")
                    Toggle("Check GitHub for a newer release (one request to api.github.com at each refresh)",
                           isOn: $checkLatest)
                        .font(.callout)
                        .onChange(of: checkLatest) { _ in model.refresh() }
                }
                .padding(6)
            }

            GroupBox("Platform") {
                VStack(spacing: 6) {
                    InfoRow(label: "Deep Idle", value: s.deepIdleSupported
                            ? "supported (sleep type \(s.sleepType.map { String($0) } ?? "?"))" : "not supported")
                    InfoRow(label: "CPU model", value: s.cpuModel.map { String(format: "0x%X", $0) })
                    InfoRow(label: "SLP_S0 blocker map", value: s.blockerMap)
                    InfoRow(label: "LPS0 _DSM", value: s.dsmEnabled.map { $0 ? "enabled" : "off" })
                    InfoRow(label: "LPIT", value: s.lpitStatus)
                    InfoRow(label: "HPET comparator fix", value: s.hpet)
                    InfoRow(label: "Power button", value: s.powerButton)
                    InfoRow(label: "Wi-Fi driver", value: s.wifiDriver)
                }
                .padding(6)
            }

            GroupBox("Boot-args") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("This boot").font(.caption).foregroundStyle(.secondary)
                    Text(s.bootArgs.isEmpty ? "–" : s.bootArgs)
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Text("NVRAM (the next boot, unless OpenCore replaces them)").font(.caption).foregroundStyle(.secondary)
                    Text(s.nvramBootArgs.isEmpty ? "–" : s.nvramBootArgs)
                        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    if bootArgsDiffer(s) {
                        Label("They differ: a change isn't active until you reboot, or OpenCore will replace it.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.warn).font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }
        }
    }

    private func bootArgsDiffer(_ s: AppModel.Setup) -> Bool {
        guard !s.bootArgs.isEmpty, !s.nvramBootArgs.isEmpty else { return false }
        let a = Set(s.bootArgs.split(separator: " ").map { String($0) })
        let b = Set(s.nvramBootArgs.split(separator: " ").map { String($0) })
        return a != b
    }
}

struct ReportView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Report for GitHub").font(.largeTitle.bold())
            Text("Runs s0ix-status.sh and removes UUIDs, kernel addresses, your user and computer name and serial numbers. Read it before you post it. Run the script with sudo in Terminal for the kernel log lines too.")
                .foregroundStyle(.secondary)
            HStack {
                Button(model.makingReport ? "Collecting…" : "Make report") { model.makeReport() }
                    .disabled(model.makingReport)
                Button("Copy for GitHub") { model.copyReport() }
                    .disabled(model.report.isEmpty)
                if model.makingReport { ProgressView().controlSize(.small) }
            }
            TextEditor(text: $model.report)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 380)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)))
        }
    }
}
