import AppKit
import Foundation
import IOKit
import SwiftUI

// MARK: - Catalog

/// One boot-arg from docs/BOOT-ARGS.md (shipped in the app), the single
/// source for what each flag does: the app adds only which ones apply here.
struct BootArg: Identifiable, Hashable {
    /// As written in the table: "-s0ixd3", "s0ixd3skip=LIST".
    let flag: String
    /// "-s0ixd3", "s0ixd3skip": what a boot-args token is matched against.
    let name: String
    let text: String
    var id: String { flag }
    var experimental: Bool { text.lowercased().contains("experimental") }

    /// A token of the boot-args sets this flag.
    func isSet(in tokens: [String]) -> Bool {
        if name.hasPrefix("-") { return tokens.contains(name) }
        return tokens.contains { $0.hasPrefix(name + "=") }
    }
}

enum BootArgCatalog {
    static var url: URL? {
        var candidates: [URL] = []
        if let res = Bundle.main.resourceURL { candidates.append(res.appendingPathComponent("BOOT-ARGS.md")) }
        candidates.append(URL(fileURLWithPath: "/Library/Application Support/S0ixStandby/BOOT-ARGS.md"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The table rows: "| `flag` | text |".
    static func load() -> [BootArg] {
        guard let u = url, let md = try? String(contentsOf: u, encoding: .utf8) else { return [] }
        var out: [BootArg] = []
        for line in md.split(separator: "\n") where line.hasPrefix("| `") {
            let cells = line.dropFirst(2).components(separatedBy: " | ")
            guard cells.count >= 2, let flag = cells[0].split(separator: "`").first.map(String.init) else { continue }
            var text = cells.dropFirst().joined(separator: " | ")
            if text.hasSuffix(" |") { text.removeLast(2) }
            let name = flag.split(separator: "=").first.map(String.init) ?? flag
            out.append(BootArg(flag: flag, name: name, text: linkIssues(text)))
        }
        return out
    }

    /// "#30" → a link to the issue (Markdown), where it isn't one already.
    static func linkIssues(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: #"(?<![\[\w/])#([0-9]{1,4})\b(?!\])"#) else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                           withTemplate: "[#$1](https://github.com/labrouss/S0ixStandby/issues/$1)")
    }
}

// MARK: - This machine

/// The PCI functions in the IORegistry (no root), for "relevant here".
struct PCIFunction {
    let vendor: UInt32
    let device: UInt32
    let classCode: UInt32   // 0xCCSSPP
    let location: String    // "bus:dev:fn" from pcidebug
}

enum PCIScan {
    static func functions() -> [PCIFunction] {
        var out: [PCIFunction] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &it) == KERN_SUCCESS else {
            return out
        }
        defer { IOObjectRelease(it) }
        var s = IOIteratorNext(it)
        while s != 0 {
            defer { IOObjectRelease(s); s = IOIteratorNext(it) }
            func u32(_ key: String) -> UInt32? {
                guard let d = IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Data, d.count >= 4 else { return nil }
                return d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            }
            let loc = IORegistryEntryCreateCFProperty(s, "pcidebug" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String ?? ""
            if let v = u32("vendor-id"), let d = u32("device-id") {
                out.append(PCIFunction(vendor: v & 0xFFFF, device: d & 0xFFFF,
                                       classCode: (u32("class-code") ?? 0) & 0xFFFFFF, location: loc))
            }
        }
        return out
    }
}

/// Whether a flag applies to this machine, from the PCI functions and what
/// the kext reports; nil when nothing here decides it (a general flag).
enum Relevance {
    struct Verdict {
        let relevant: Bool
        let why: String
    }

    static let tbtIDs: Set<UInt32> = [0x8A17, 0x8A0D, 0x9A1B, 0x9A1D, 0x9A1F, 0x9A21, 0x463E, 0x466D, 0xA73E, 0xA76D, 0x7EB2, 0x7EC2, 0x7EC3]
    static let ishIDs: Set<UInt32> = [0x9DFC, 0xA37C, 0x02FC, 0x06FC, 0x34FC, 0xA0FC, 0x43FC, 0x51FC, 0x54FC, 0x7AF8, 0x7A78]

    static func verdict(_ name: String, pci: [PCIFunction], props: [String: Any]) -> Verdict? {
        let intel = pci.filter { $0.vendor == 0x8086 }
        func has(_ p: (PCIFunction) -> Bool) -> Bool { pci.contains(where: p) }
        func prop(_ k: String) -> String? { props[k] as? String }
        switch name {
        case "-s0ixsataslumber", "-s0ixsatadevslp", "-s0ixsatad3":
            return has({ $0.classCode == 0x010601 })
                ? Verdict(relevant: true, why: "an AHCI (SATA) controller is present")
                : Verdict(relevant: false, why: "no AHCI (SATA) controller")
        case "-s0ixishpm":
            return intel.contains(where: { ishIDs.contains($0.device) })
                ? Verdict(relevant: true, why: "an Intel ISH is present")
                : Verdict(relevant: false, why: "no known Intel ISH")
        case "-s0ixtpmidle":
            guard let t = prop("TPM CRB") else { return nil }
            if t.contains("no CRB") || t.contains("start method 6") || t.contains("FIFO") {
                return Verdict(relevant: false, why: "the TPM has no CRB interface (FIFO/TIS or a discrete TPM)")
            }
            return Verdict(relevant: true, why: "the TPM uses a CRB (Intel PTT)")
        case "-s0ixrtsxpm":
            return has({ $0.vendor == 0x10EC && [0x522A, 0x524A, 0x525A].contains($0.device) })
                ? Verdict(relevant: true, why: "a Realtek RTS522A/524A/525A card reader is present")
                : Verdict(relevant: false, why: "no Realtek RTS522A/524A/525A card reader")
        case "-s0ixlans0ix", "-s0ixlanpm", "-s0ixlanphyreach":
            return intel.contains(where: { $0.classCode >> 8 == 0x0200 && $0.location.hasPrefix("0:31:6") })
                ? Verdict(relevant: true, why: "an Intel I219 LAN (00:1f.6) is present")
                : Verdict(relevant: false, why: "no Intel I219 LAN at 00:1f.6")
        case "-s0ixhdapm":
            return intel.contains(where: { $0.classCode >> 8 == 0x0403 || $0.location.hasPrefix("0:31:3") })
                ? Verdict(relevant: true, why: "Intel HD Audio is present") : nil
        case "-s0ixnosold3":
            if let s = prop("SOL PCI PM"), s.hasPrefix("no ") { return Verdict(relevant: false, why: "no AMT serial (SOL) function") }
            return nil
        case "-s0ixgpureset", "-s0ixnogpureset", "-s0ixgpuprobe":
            if let g = prop("GPU"), g.contains("not supported") { return Verdict(relevant: false, why: "no Gen11/Gen12 Intel iGPU") }
            return nil
        case "-s0ixtbtdiag", "-s0ixtbtpm", "-s0ixtcssrtd3":
            return intel.contains(where: { tbtIDs.contains($0.device) })
                ? Verdict(relevant: true, why: "an integrated Intel Thunderbolt controller is present")
                : Verdict(relevant: false, why: "no integrated Intel Thunderbolt controller")
        case "-s0ixecwake", "-s0ixecfilter":
            guard let ec = prop("EC GPE at last halt") else { return nil }
            if ec.contains("disabled by macOS") {
                return Verdict(relevant: true, why: "macOS leaves the EC GPE off during the halt: a lid or key handled by the EC can't wake (use both flags together)")
            }
            return Verdict(relevant: false, why: "the EC GPE is already enabled during the halt")
        case "s0ixhaltgpe", "s0ixlidpoll":
            // For a lid whose GPE macOS doesn't arm for Deep Idle.
            guard let lid = prop("Lid device") else { return nil }
            if lid.contains("_PRW none") {
                if let ec = prop("EC GPE at last halt"), ec.contains("disabled by macOS") {
                    return Verdict(relevant: true, why: "the lid has no _PRW; if the EC handles it, -s0ixecwake -s0ixecfilter is the simpler fix")
                }
                return Verdict(relevant: true, why: "the lid has no _PRW: macOS arms no wake GPE for it")
            }
            if let armed = prop("Wake GPEs armed during halt"),
               let g = lid.range(of: #"_PRW GPE 0x[0-9a-fA-F]+"#, options: .regularExpression) {
                let gpe = String(lid[g].dropFirst(9)).lowercased()
                if !armed.lowercased().contains("gpe " + gpe) {
                    return Verdict(relevant: true, why: "the lid's _PRW GPE \(gpe) isn't armed for the halt")
                }
                return Verdict(relevant: false, why: "the lid's GPE \(gpe) is already armed for Deep Idle")
            }
            return nil
        case "-s0ixwifipm":
            if let w = prop("Wi-Fi driver") { return Verdict(relevant: true, why: "Wi-Fi: \(w)") }
            return nil
        default:
            return nil
        }
    }

    /// The kext's own report for a flag, where it publishes one.
    static func stateKeys(_ name: String) -> [String] {
        switch name {
        case "-s0ixd3", "s0ixd3skip": return ["D3 devices", "D3 unbound devices"]
        case "-s0ixsataslumber": return ["SATA Slumber"]
        case "-s0ixsatadevslp": return ["SATA Slumber", "SATA DevSleep exit"]
        case "-s0ixsatad3": return ["SATA D3"]
        case "-s0ixtpmidle": return ["TPM CRB"]
        case "-s0ixlpssd3": return ["LPSS PCI PM", "LPSS PCI power state"]
        case "-s0ixrtsxpm": return ["RTS522A PM", "RTS524A PM", "RTS525A PM"]
        case "-s0ixwifipm": return ["Wi-Fi PCI PM", "Wi-Fi PCI power state"]
        case "-s0ixlans0ix", "-s0ixlanpm", "-s0ixlanphyreach": return ["LAN PCI PM", "LAN PCI power state"]
        case "-s0ixishpm": return ["ISH PCI PM", "ISH PCI power state"]
        case "-s0ixhdapm": return ["HDA PCI PM", "HDA PCI power state"]
        case "-s0ixnosold3": return ["SOL PCI PM"]
        case "-s0ixnohpetfix": return ["HPET comparator fix"]
        case "-s0ixecfilter", "s0ixecignore": return ["EC replay result"]
        case "s0ixltrignore": return ["LTR ignore", "LTR ignore last sleep"]
        case "-s0ixecwake": return ["EC wake", "EC GPE at last halt", "EC wakes"]
        case "s0ixtrace": return ["Sleep trace"]
        case "-s0ixacnortc": return ["AC RTC wake block"]
        case "-s0ixrefclk": return ["Display refclk workaround"]
        case "-s0ixpcidump": return ["PME status at wake"]
        case "-s0ixtbtdiag": return ["TBT", "TBT IOM", "TBT last sleep", "TCSS xHCI"]
        case "-s0ixtbtpm": return ["TBT", "TBT IOM", "TBT last sleep"]
        case "-s0ixtcssrtd3": return ["TCSS RTD3", "TCSS RTD3 last sleep"]
        case "-s0ixpmtdump": return ["PMT telemetry", "PMT last sleep"]
        case "-s0ixtccold": return ["TC-cold test"]
        case "s0ixhaltgpe": return ["Halt GPEs", "Halt GPEs last sleep", "Lid device"]
        case "s0ixlidpoll": return ["Lid poll", "Lid device"]
        default: return []
        }
    }
}

// MARK: - View

struct HelpView: View {
    @EnvironmentObject private var model: AppModel
    @State private var filter = Filter.relevant
    @State private var search = ""
    @State private var catalog: [BootArg] = []
    @State private var pci: [PCIFunction] = []

    enum Filter: String, CaseIterable, Identifiable {
        case relevant = "Relevant here"
        case set = "Set now"
        case all = "All"
        var id: String { rawValue }
    }

    private var tokens: [String] { model.setup.bootArgs.split(separator: " ").map(String.init) }

    private func suggested(_ a: BootArg) -> Bool {
        model.suggestions.contains { $0.paragraph.contains(a.name) }
    }

    private var rows: [BootArg] {
        catalog.filter { a in
            let q = search.trimmingCharacters(in: .whitespaces)
            if !q.isEmpty, !a.flag.localizedCaseInsensitiveContains(q), !a.text.localizedCaseInsensitiveContains(q) { return false }
            switch filter {
            case .all: return true
            case .set: return a.isSet(in: tokens)
            case .relevant:
                if a.isSet(in: tokens) || suggested(a) { return true }
                return Relevance.verdict(a.name, pci: pci, props: model.props)?.relevant ?? true
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Help").font(.largeTitle.bold())
            Text("Every boot-arg from BOOT-ARGS.md, checked against this machine: whether it's set, whether its hardware is here, what the kext reports for it, and whether What to try next suggests it. Boot-args go in OpenCore's config.plist (NVRAM → 7C436110-AB2A-4BBB-A880-FE41995C9F82 → boot-args).")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Picker("", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                Spacer()
                Button("Copy boot-args with suggestions") { model.copy(suggestedLine) }
                    .help("This boot's boot-args plus the flags What to try next suggests, as one line for config.plist")
            }

            if catalog.isEmpty {
                Text("BOOT-ARGS.md wasn't found in the app (it ships in Contents/Resources).")
                    .foregroundStyle(Theme.warn)
            }

            ForEach(rows) { a in
                BootArgRow(arg: a, isSet: a.isSet(in: tokens), suggested: suggested(a),
                           verdict: Relevance.verdict(a.name, pci: pci, props: model.props),
                           states: Relevance.stateKeys(a.name).compactMap { k in
                               (model.props[k] as? String).map { StateLine(key: k, value: $0) }
                           })
            }
            if !catalog.isEmpty && rows.isEmpty {
                Text("Nothing matches.").foregroundStyle(.secondary)
            }
        }
        .task {
            if catalog.isEmpty { catalog = BootArgCatalog.load() }
            pci = await Task.detached { PCIScan.functions() }.value
        }
    }

    /// This boot's boot-args plus the suggested flags that aren't set (their
    /// "-" form only: a flag with a value needs one chosen by hand).
    private var suggestedLine: String {
        var t = tokens
        for a in catalog where suggested(a) && !a.isSet(in: t) && a.name.hasPrefix("-") { t.append(a.name) }
        return t.joined(separator: " ")
    }
}

struct StateLine: Identifiable {
    let key: String
    let value: String
    var id: String { key }
}

struct BootArgRow: View {
    let arg: BootArg
    let isSet: Bool
    let suggested: Bool
    let verdict: Relevance.Verdict?
    let states: [StateLine]

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(arg.flag).font(.system(.body, design: .monospaced).weight(.semibold)).textSelection(.enabled)
                    if isSet { badge("set", Theme.good) }
                    if suggested && !isSet { badge("suggested", Theme.warn) }
                    if arg.experimental { badge("experimental", .secondary) }
                    if let v = verdict, !v.relevant { badge("not relevant here", .secondary) }
                    Spacer()
                }
                Text(markdown(arg.text)).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let v = verdict {
                    Label(v.why, systemImage: v.relevant ? "checkmark.circle" : "minus.circle")
                        .font(.caption).foregroundStyle(v.relevant ? Theme.good : .secondary)
                }
                ForEach(states) { line in
                    Text("\(line.key): \(line.value)").font(.caption.monospaced()).foregroundStyle(.secondary)
                        .textSelection(.enabled).lineLimit(3)
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func badge(_ s: String, _ c: Color) -> some View {
        Text(s).font(.caption.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
            .background(c.opacity(0.15), in: Capsule()).foregroundStyle(c)
    }

    private func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}
