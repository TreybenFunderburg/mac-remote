import SwiftUI
import UIKit

/// App icon, account names, input and notifications.
struct SettingsView: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var model: ScreenModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("notifyWaits") private var notifyWaits = true
    @State private var renaming: AgentAccount?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    SectionHeader(title: "App icon")
                    IconPicker()
                    SectionHeader(title: "Screen")
                    VStack(alignment: .leading, spacing: 10) {
                        PitSegmented(options: InputMode.allCases.map { ($0, $0.title) }, selection: $model.inputMode)
                        Text(model.inputMode == .pointer
                             ? "Pointer: the finger moves the cursor like a laptop trackpad. Tap clicks where the cursor is."
                             : "Touch: the cursor jumps under the finger. Tap clicks there.")
                            .font(.pitFootnote).foregroundStyle(Pit.ink2)
                    }
                    .padding(14).pitCard()
                    SectionHeader(title: "Away")
                    NavigationLink {
                        AwayContent(initial: .trip)
                            .navigationTitle("Away")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "airplane.departure").foregroundStyle(Pit.ink2).frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Power, before trip, alerts").font(.pitTitle).foregroundStyle(Pit.ink)
                                Text("Wake and restart the PC, the checklist before leaving, push settings.")
                                    .font(.pitFootnote).foregroundStyle(Pit.ink2)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(Pit.ink3)
                        }
                        .padding(14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pitCard()
                    SectionHeader(title: "Notifications")
                    Toggle(isOn: $notifyWaits) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("When a session needs you").font(.pitTitle).foregroundStyle(Pit.ink)
                            Text("1 Yes, 2 Always and 3 No on the notification. Each needs Face ID or the passcode.")
                                .font(.pitFootnote).foregroundStyle(Pit.ink2)
                        }
                    }
                    .tint(Pit.red)
                    .padding(14).pitCard()
                    .onChange(of: notifyWaits) { _, on in if on { PitNotifier.shared.requestPermission() } }
                    SectionHeader(title: "Account names")
                    VStack(spacing: 0) {
                        ForEach(store.accounts) { a in
                            Button { renaming = a } label: {
                                HStack {
                                    Image(systemName: a.tool.symbol).foregroundStyle(Pit.ink3).frame(width: 22)
                                    Text(store.label(a)).font(.pitTitle).foregroundStyle(Pit.ink)
                                        .lineLimit(2).truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(AccountLabels.defaultLabel(tool: a.tool, index: a.index))
                                        .font(.pitFootnote).foregroundStyle(Pit.ink3).fixedSize()
                                    Image(systemName: "pencil").font(.caption).foregroundStyle(Pit.ink3)
                                }
                                .padding(.horizontal, 14).padding(.vertical, 4).frame(minHeight: 48)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            if a.id != store.accounts.last?.id { Divider().overlay(Pit.hairline) }
                        }
                        if store.accounts.isEmpty {
                            Text("Accounts show here once the PC lists them.").font(.pitSubhead).foregroundStyle(Pit.ink2).padding(14)
                        }
                    }
                    .pitCard()
                }
                .padding(20)
            }
            .background(Pit.surface1.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .sheet(item: $renaming) { RenameSheet(account: $0) }
        .presentationBackground(Pit.surface1)
    }
}

/// A (default), E and F. Alternate icons are set with setAlternateIconName;
/// the previews are copies in the asset catalog (icons can't be read back).
struct IconPicker: View {
    struct Choice: Identifiable {
        let id: String
        let alternate: String?
        let title: String
        let preview: String
    }

    static let choices = [
        Choice(id: "monitor", alternate: nil, title: "Monitor", preview: "IconPreview-Monitor"),
        Choice(id: "terminal", alternate: "AppIcon-Terminal", title: "Terminal", preview: "IconPreview-Terminal"),
        Choice(id: "radar", alternate: "AppIcon-Radar", title: "Radar", preview: "IconPreview-Radar"),
    ]

    @State private var current: String? = UIApplication.shared.alternateIconName
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ForEach(Self.choices) { c in
                    Button { pick(c) } label: {
                        VStack(spacing: 8) {
                            Image(c.preview).resizable().scaledToFit()
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(current == c.alternate ? Pit.red : Pit.hairline2, lineWidth: current == c.alternate ? 2.5 : 1))
                            Text(c.title).font(.pitCaption).foregroundStyle(current == c.alternate ? Pit.ink : Pit.ink2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 110)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(c.title) icon")
                    .accessibilityAddTraits(current == c.alternate ? .isSelected : [])
                }
            }
            if let error { Text(error).font(.pitFootnote).foregroundStyle(Pit.amberInk) }
        }
        .padding(14).pitCard()
    }

    private func pick(_ c: Choice) {
        guard UIApplication.shared.supportsAlternateIcons, current != c.alternate else { return }
        UIApplication.shared.setAlternateIconName(c.alternate) { err in
            Task { @MainActor in
                if let err { error = err.localizedDescription } else { current = c.alternate; error = nil }
            }
        }
    }
}
