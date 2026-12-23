import SwiftUI
import LocalAuthentication

/// Typed actions from the host's catalog, grouped by risk; never a free
/// command box (DESIGN.md section 13).
struct ActionsView: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @State private var query = ""

    /// The host's groups, in this order; any other group shows under its own name at the end.
    static let groupTitles: [(String, String)] = [
        ("sessions", "Sessions"), ("screen", "Screen"), ("wsl", "WSL"), ("pc", "PC"), ("status", "Status"), ("power", "Power"),
    ]

    private var groups: [(String, String)] {
        let known = Set(Self.groupTitles.map(\.0))
        let extra = Set(store.actions.filter { !Self.shownElsewhere.contains($0.id) }.map(\.group)).subtracting(known).sorted().map { ($0, $0.capitalized) }
        let ordered = Self.groupTitles.filter { $0.0 != "power" } + extra
        return ordered + Self.groupTitles.filter { $0.0 == "power" }
    }

    /// Actions with their own control elsewhere (the session page's Reopen switch).
    static let shownElsewhere: Set<String> = ["session.reopen"]

    private var filtered: [ActionItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let all = store.actions.filter { !Self.shownElsewhere.contains($0.id) }
        guard !q.isEmpty else { return all }
        return all.filter { $0.label.lowercased().contains(q) || ($0.subtitle ?? "").lowercased().contains(q) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Actions").font(.pitTitleXL).foregroundStyle(Pit.ink).padding(.top, 8)
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(Pit.ink3)
                    TextField("Find an action", text: $query).font(.pitBody)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
                RoutinesSection()
                if store.actions.isEmpty {
                    Text("Actions show here once the PC's host sends its catalog.")
                        .font(.pitSubhead).foregroundStyle(Pit.ink2).padding(16).frame(maxWidth: .infinity, alignment: .leading).pitCard()
                }
                ForEach(groups, id: \.0) { key, title in
                    let items = filtered.filter { $0.group == key }
                    if !items.isEmpty {
                        SectionHeader(title: title)
                        if key == "power" {
                            VStack(spacing: 10) { ForEach(items) { HazardTile(action: $0) } }
                        } else {
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                                ForEach(items) { ActionTile(action: $0) }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, Pit.margin)
            .padding(.bottom, 120)
        }
        .scrollIndicators(.hidden)
        .background(Pit.canvas.ignoresSafeArea())
    }
}

struct RiskChip: View {
    let risk: ActionRisk
    var body: some View {
        HStack(spacing: 4) {
            if risk == .high { Image(systemName: "faceid") }
            Text(risk.chip)
        }
        .font(.pitCaption)
        .foregroundStyle(risk == .high ? Pit.redInk : Pit.ink2)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(risk == .high ? Pit.redWash : Pit.surface3, in: Capsule())
    }
}

struct ActionTile: View {
    @EnvironmentObject var router: PitRouter
    let action: ActionItem

    var body: some View {
        Button { router.run(action) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: action.symbol ?? "bolt").font(.title3)
                        .foregroundStyle(action.id == "text.send" ? Pit.onRed : Pit.ink)
                        .frame(width: 40, height: 40)
                        .background(action.id == "text.send" ? Pit.red : Pit.surface3, in: RoundedRectangle(cornerRadius: 12))
                    Spacer()
                    if action.risk != .low { RiskChip(risk: action.risk) }
                }
                Text(action.label).font(.pitTitle).foregroundStyle(Pit.ink).lineLimit(2)
                if let s = action.subtitle { Text(s).font(.pitFootnote).foregroundStyle(Pit.ink2).lineLimit(2) }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        }
        .buttonStyle(PressStyle(fill: Pit.surface1, radius: Pit.rContainer))
        .overlay(RoundedRectangle(cornerRadius: Pit.rContainer).strokeBorder(Pit.hairline))
        .accessibilityHint(action.risk == .low ? "" : "Asks to confirm first")
    }
}

/// Power actions: red hazard stripe along the top and the loss in the subtitle.
struct HazardTile: View {
    @EnvironmentObject var router: PitRouter
    let action: ActionItem

    var body: some View {
        Button { router.run(action) } label: {
            HStack(spacing: 14) {
                Image(systemName: action.symbol ?? "power").font(.title2).foregroundStyle(Pit.redInk).frame(width: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(action.label).font(.pitTitle).foregroundStyle(Pit.ink)
                    if let s = action.subtitle { Text(s).font(.pitFootnote).foregroundStyle(Pit.ink2) }
                }
                Spacer()
                RiskChip(risk: action.risk)
            }
            .padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 14)
            .frame(maxWidth: .infinity, minHeight: 76)
            .background(alignment: .top) {
                ZStack(alignment: .top) {
                    Pit.surface1
                    HazardStripe().frame(height: 8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Pit.red.opacity(0.5), lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }
}

struct HazardStripe: View {
    var body: some View {
        Canvas { ctx, size in
            var x: CGFloat = -size.height
            while x < size.width {
                var p = Path()
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                p.addLine(to: CGPoint(x: x + size.height + 6, y: 0))
                p.addLine(to: CGPoint(x: x + 6, y: size.height))
                ctx.fill(p, with: .color(Pit.red))
                x += 14
            }
        }
        .accessibilityHidden(true)
    }
}

/// Parameters (if any), consequences in plain sentences, then slide, then
/// Face ID for high risk. Shut down also needs its word typed. The Face ID
/// confirm unlocks the proof: when the host answers needsConfirm with its
/// nonce, the HMAC proof goes out with no second prompt.
struct ConfirmActionSheet: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @Environment(\.dismiss) private var dismiss
    let action: ActionItem
    @State private var typed = ""
    @State private var failed: String?
    @State private var values: [String: JSONValue] = [:]
    @State private var texts: [String: String] = [:]

    /// Params the user fills in (the typed shut-down word is not one).
    private var formParams: [PowerParam] {
        action.params.filter { !(action.typedConfirm != nil && $0.name == "word") && action.preset[$0.name] == nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: action.symbol ?? "bolt").font(.title2).foregroundStyle(action.risk == .low ? Pit.ink : Pit.redInk)
                        .frame(width: 48, height: 48).background(action.risk == .low ? Pit.surface3 : Pit.redWash, in: RoundedRectangle(cornerRadius: 14))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(action.label).font(.pitHeadline).foregroundStyle(Pit.ink)
                        if action.risk != .low { RiskChip(risk: action.risk) }
                    }
                }
                if action.risk != .low || action.consequence != nil {
                    Text(action.consequence ?? action.subtitle ?? "This runs on the PC now.")
                        .font(.pitBody).foregroundStyle(Pit.ink)
                }
                ForEach(formParams, id: \.name) { p in ParamField(param: p, values: $values, texts: $texts) }
                if let word = action.typedConfirm {
                    TextField("Type \"\(word)\" to continue", text: $typed)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
                }
                if let failed { Label(failed, systemImage: "exclamationmark.triangle").font(.pitFootnote).foregroundStyle(Pit.amberInk) }
                if action.risk == .low {
                    Button { confirm() } label: { Text("Run").frame(maxWidth: .infinity, minHeight: 52) }
                        .buttonStyle(RedButtonStyle())
                        .disabled(!ready)
                } else {
                    SlideToConfirm(title: "Slide to \(action.label.lowercased())", faceID: action.risk == .high) { confirm() }
                        .disabled(!ready)
                        .opacity(ready ? 1 : 0.4)
                }
                Button("Cancel") { dismiss() }
                    .font(.pitTitle).foregroundStyle(Pit.ink2)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(20)
        }
        .presentationDetents(formParams.isEmpty ? [.medium] : [.large])
        .presentationBackground(Pit.surface1)
    }

    /// The typed word matches, ignoring case and spaces (the host's word is "shutdown").
    private var typedOK: Bool {
        guard let word = action.typedConfirm else { return true }
        func norm(_ s: String) -> String { s.lowercased().filter { !$0.isWhitespace } }
        return norm(typed) == norm(word)
    }

    private var ready: Bool { typedOK && ParamField.missing(formParams, values).isEmpty }

    private var params: [String: JSONValue] {
        var p = values.merging(action.preset) { _, preset in preset }
        if let word = action.typedConfirm, action.params.contains(where: { $0.name == "word" }) { p["word"] = .string(word) }
        return p
    }

    private func confirm() {
        guard ready else { return }
        guard action.risk == .high else {
            store.run(action, params: params, confirmed: action.risk == .medium)
            router.toast = "\(action.label): sent"
            Haptics.success()
            dismiss()
            return
        }
        let id = UUID().uuidString
        Task {
            // Face ID first; the host's nonce comes back as needsConfirm and
            // the store answers it with the proof.
            if await store.authorize(id, reason: "Confirm \(action.label) on the PC") {
                store.run(action, params: params, confirmed: true, requestId: id)
                router.toast = "\(action.label): confirmed"
                Haptics.success()
                dismiss()
            } else {
                failed = "Face ID didn't confirm. Nothing was sent."
                Haptics.error()
            }
        }
    }
}

/// One catalog parameter as a form field.
struct ParamField: View {
    @EnvironmentObject var store: PitWallStore
    let param: PowerParam
    @Binding var values: [String: JSONValue]
    @Binding var texts: [String: String]

    static func missing(_ params: [PowerParam], _ values: [String: JSONValue]) -> [String] {
        params.filter { p in
            guard p.required else { return false }
            switch values[p.name] {
            case nil, .null?: return true
            case .string(let s)?: return s.isEmpty
            default: return false
            }
        }.map(\.name)
    }

    private var title: String {
        switch param.name {
        case "dir": return "Folder"
        case "account": return "Account"
        case "session": return "Session"
        case "app": return "App"
        case "sessionId": return "Session id"
        case "pid": return "Process id"
        case "start": return "Process start"
        case "n": return "How many"
        default: return param.name.prefix(1).uppercased() + param.name.dropFirst()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(param.required ? title : "\(title) (optional)").font(.pitCaption).foregroundStyle(Pit.ink2)
            field
        }
    }

    @ViewBuilder
    private var field: some View {
        switch param.type {
        case "bool":
            Toggle(title, isOn: Binding(get: { values[param.name]?.bool ?? false }, set: { values[param.name] = .bool($0) }))
                .tint(Pit.red).frame(minHeight: 44)
        case "enum":
            picker((param.options ?? []).map { ($0, $0.capitalized) })
        case "dirRef":
            picker(store.dirs.map { ($0.id, $0.label) })
        case "accountRef":
            picker(store.startAccounts.map { ($0.id, $0.label) })
        case "appRef":
            picker(store.apps.map { ($0.id, $0.label) })
        case "sessionRef":
            picker(store.sessions.compactMap { s in s.ref.map { ($0, s.name) } })
        case "int":
            TextField(rangeHint, text: Binding(get: { texts[param.name] ?? "" }, set: { t in
                texts[param.name] = t
                if let n = Int64(t), n >= (param.min ?? .min), n <= (param.max ?? .max) {
                    values[param.name] = .number(Double(n))
                } else { values[param.name] = nil }
            }))
            .keyboardType(.numberPad).font(.pitMono)
            .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
        default:
            TextField(title, text: Binding(get: { values[param.name]?.string ?? "" }, set: { t in
                let v = param.maxLen.map { String(t.prefix($0)) } ?? t
                values[param.name] = v.isEmpty ? nil : .string(v)
            }), axis: .vertical)
            .lineLimit(1...6)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .padding(14).background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var rangeHint: String {
        switch (param.min, param.max) {
        case let (lo?, hi?) where hi < 1_000_000_000: return "\(lo) to \(hi)"
        default: return title
        }
    }

    private func picker(_ options: [(String, String)]) -> some View {
        Menu {
            if !param.required { Button("None") { values[param.name] = nil } }
            ForEach(options, id: \.0) { id, label in Button(label) { values[param.name] = .string(id) } }
        } label: {
            HStack {
                Text(options.first { $0.0 == values[param.name]?.string }?.1 ?? (options.isEmpty ? "Nothing listed by the PC" : "Choose"))
                    .font(.pitBody).foregroundStyle(values[param.name] == nil ? Pit.ink3 : Pit.ink)
                Spacer()
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Pit.ink3)
            }
            .padding(.horizontal, 14).frame(minHeight: 48)
            .background(Pit.surface2, in: RoundedRectangle(cornerRadius: 12))
        }
        .disabled(options.isEmpty)
    }
}

/// The host asked for a proof the user hasn't given yet (for example a
/// request sent before Face ID). One tap runs Face ID and sends it.
struct PendingConfirmSheet: View {
    @EnvironmentObject var store: PitWallStore
    @Environment(\.dismiss) private var dismiss
    let pending: PendingConfirm

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Confirm \(pending.title)", systemImage: "faceid").font(.pitHeadline).foregroundStyle(Pit.ink)
            Text(pending.summary ?? "The PC asks you to confirm this with Face ID.").font(.pitBody).foregroundStyle(Pit.ink)
            Button {
                Task { await store.confirmPending(pending); dismiss() }
            } label: { Label("Confirm with Face ID", systemImage: "faceid").frame(maxWidth: .infinity, minHeight: 52) }
            .buttonStyle(RedButtonStyle())
            Button("Cancel") { store.pendingConfirm = nil; dismiss() }
                .font(.pitTitle).foregroundStyle(Pit.ink2).frame(maxWidth: .infinity, minHeight: 44)
        }
        .padding(20)
        .presentationDetents([.medium])
        .presentationBackground(Pit.surface1)
    }
}

/// Output of an action that returns lines (top processes, recent actions).
struct ActionResultSheet: View {
    let result: ActionResult
    let title: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.pitHeadline).foregroundStyle(Pit.ink).padding(.bottom, 8)
                ForEach(Array(result.lines.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.pitMono).foregroundStyle(Pit.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Pit.surface1)
    }
}

/// Face ID (device passcode as the fallback) against the confirm key's own
/// Keychain rule. The passed LAContext is kept for the request, and the proof
/// reads the key with it (ConfirmKeyStore), so there is no second prompt and
/// no proof without Face ID.
struct LocalAuthGate: ConfirmGate {
    func authenticate(reason: String, requestId: String) async -> Bool {
        guard let access = ConfirmKeyStore.accessControl() else { return false }
        let ctx = LAContext()
        let ok = await withCheckedContinuation { c in
            ctx.evaluateAccessControl(access, operation: .useItem, localizedReason: reason) { ok, _ in c.resume(returning: ok) }
        }
        if ok { ConfirmAuthorizations.put(requestId, ctx) }
        return ok
    }
}
