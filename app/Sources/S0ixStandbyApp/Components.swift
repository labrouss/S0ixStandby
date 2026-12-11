import AppKit
import SwiftUI

struct StatusCard: View {
    let summary: SleepSummary
    let sinceBoot: SinceBoot?
    var large = false

    var body: some View {
        let tint = Theme.color(for: summary.level)
        VStack(alignment: .leading, spacing: large ? 12 : 10) {
            HStack(spacing: 8) {
                Circle().fill(tint).frame(width: 10, height: 10)
                Text(summary.headline).font(large ? Font.title2.bold() : Font.headline)
            }
            // Detail and the since-boot line each on their own line, wrapping
            // rather than truncating (fixedSize: the menu window sizes itself
            // from the ideal height, which a wrapped line must be part of).
            ForEach(subtitleLines, id: \.self) { line in
                Text(line).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if summary.level != .none {
                HStack(spacing: 8) {
                    MetricTile(label: "SLP_S0", value: summary.slpS0Percent.map { String(format: "%.1f %%", $0) } ?? "–", large: large)
                    MetricTile(label: "Package PC10", value: summary.pc10.map { "\($0) %" } ?? "–", large: large)
                    MetricTile(label: "Core CC7", value: summary.cc7.map { "\($0) %" } ?? "–", large: large)
                }
                if let shares = summary.substateShares {
                    SubstateBar(s0i2: shares.s0i2, s0i3: shares.s0i3)
                }
            }
        }
        .padding(large ? 16 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(tint.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.35)))
    }

    private var subtitleLines: [String] {
        var parts: [String] = []
        if !summary.detail.isEmpty { parts.append(summary.detail) }
        if let b = sinceBoot, b.sleeps > 0 {
            parts.append("Since boot: \(b.sleeps) sleeps, \(b.darkWakes) dark wakes, \(String(format: "%.1f", b.hoursAsleep)) h")
        }
        return parts
    }
}

struct MetricTile: View {
    let label: String
    let value: String
    var large = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(large ? Font.title.bold() : Font.title3.bold()).monospacedDigit()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }
}

struct SubstateBar: View {
    let s0i2: Double
    let s0i3: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Rectangle().fill(Theme.s0i2).frame(width: geo.size.width * s0i2)
                    Rectangle().fill(Theme.s0i3).frame(width: geo.size.width * s0i3)
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 10)
            .background(Color.secondary.opacity(0.2))
            .clipShape(Capsule())
            HStack {
                Text("S0i2.0 \(Int((s0i2 * 100).rounded())) %")
                Spacer()
                Text("S0i3.0 \(Int((s0i3 * 100).rounded())) %")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct InfoRow: View {
    let label: String
    let value: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value ?? "–").multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.callout)
    }
}

struct SuggestionCard: View {
    let suggestion: Suggestion
    var compact = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lightbulb")
                .foregroundStyle(Theme.warn)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(suggestion.title).font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if !suggestion.body.isEmpty {
                    Text(suggestion.body)
                        .font(compact ? Font.caption : Font.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(compact ? 3 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.warn.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.warn.opacity(0.30)))
    }
}

/// Shown after a GPU restart in this boot.
struct GpuHangBanner: View {
    let hang: GpuHang

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("GPU restart at \(hang.time.formatted(date: .omitted, time: .shortened))",
                  systemImage: "exclamationmark.octagon")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Theme.bad)
            Text("Don't sleep the machine in this state; reboot when convenient.")
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if let path = hang.savedRecord {
                HStack {
                    Text("Hang record saved for WhateverXe #203.").font(.caption).foregroundStyle(.secondary)
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
            if let n = hang.note {
                Text(n).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bad.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.bad.opacity(0.35)))
    }
}
