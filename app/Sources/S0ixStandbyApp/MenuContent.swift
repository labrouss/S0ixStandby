import AppKit
import SwiftUI

/// The menu bar dropdown.
struct MenuContent: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("S0ixStandby").font(.headline)
                Spacer()
                Text(versionLine).font(.caption).foregroundStyle(.secondary)
            }

            if let h = model.gpuHang { GpuHangBanner(hang: h) }

            StatusCard(summary: model.summary, sinceBoot: model.sinceBoot)

            if model.summary.level != .none {
                VStack(spacing: 4) {
                    InfoRow(label: "Woke by", value: model.summary.wake)
                    InfoRow(label: "Display at sleep", value: model.summary.display)
                    InfoRow(label: "GPU", value: model.summary.gpu)
                }
            }

            if !model.suggestions.isEmpty {
                Divider()
                Text("WHAT TO TRY NEXT")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(model.suggestions.prefix(2)) { s in
                    SuggestionCard(suggestion: s, compact: true)
                }
                if model.suggestions.count > 2 {
                    Button("\(model.suggestions.count - 2) more…") { open(.suggestions) }
                        .buttonStyle(.link)
                }
            }

            Divider()
            VStack(alignment: .leading, spacing: 2) {
                menuButton("Open S0ixStandby…") { open(.lastSleep) }
                menuButton("Report for GitHub…") { open(.report) }
                menuButton(model.refreshing ? "Refreshing…" : "Refresh") { model.refresh() }
                menuButton("Quit S0ixStandby") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)   // full height, so the window fits it
        .onAppear { model.refreshIfStale() }
    }

    private var versionLine: String {
        if let k = model.setup.kextVersion { return "kext \(k)" }
        return model.summary.level == .none && !model.refreshing ? "kext not loaded" : ""
    }

    private func open(_ section: AppModel.Pane) {
        model.section = section
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func menuButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 3)
    }
}
