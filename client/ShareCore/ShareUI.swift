import SwiftUI
import UIKit
import UniformTypeIdentifiers

// The Share Extension's screen. Lives in ShareCore so the app can show it
// with made-up items in DEBUG screenshots (-pitShareDemo YES).

/// One shared thing, copied to a temporary file (or kept as text).
struct SharedThing: Identifiable {
    let id = UUID()
    var file: URL?
    var name: String
    var text: String?
}

@MainActor
final class ShareModel: ObservableObject {
    @Published var things: [SharedThing] = []
    @Published var loading = true
    @Published var target: OutboxTarget = .pc
    @Published var error: String?
    let outbox = Outbox.shared
    let snapshot: SessionSnapshot?
    var finish: () -> Void = {}
    var cancel: () -> Void = {}

    init(snapshot: SessionSnapshot? = Outbox.shared?.loadSnapshot()) {
        self.snapshot = snapshot
    }

    func load(_ providers: [NSItemProvider]) async {
        for p in providers {
            if let t = await Self.read(p) { things.append(t) }
        }
        loading = false
        if things.isEmpty { error = "Nothing here can be sent" }
    }

    /// Files and pictures as files (their original format); links and text as text.
    nonisolated static func read(_ p: NSItemProvider) async -> SharedThing? {
        let fileTypes: [UTType] = [.movie, .image, .pdf, .data, .item]
        if !p.hasItemConformingToTypeIdentifier(UTType.url.identifier) || p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            for t in fileTypes where p.hasItemConformingToTypeIdentifier(t.identifier) {
                if let url = await copyFile(p, t) {
                    return SharedThing(file: url, name: url.lastPathComponent)
                }
            }
        }
        if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
            return SharedThing(name: url.host() ?? "Link", text: url.absoluteString)
        }
        if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let s = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
            return SharedThing(name: "Text", text: s)
        }
        return nil
    }

    nonisolated private static func copyFile(_ p: NSItemProvider, _ type: UTType) async -> URL? {
        await withCheckedContinuation { k in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                guard let url else { return k.resume(returning: nil) }
                // The provider deletes its file when this returns: copy it now.
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                let name = p.suggestedName.map { n in (n as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty ? n + "." + url.pathExtension : n }
                    ?? url.lastPathComponent
                let dest = dir.appendingPathComponent(Outbox.safeName(name))
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: dest)
                    k.resume(returning: dest)
                } catch {
                    k.resume(returning: nil)
                }
            }
        }
    }

    func send() {
        guard let outbox else {
            error = "Open CWB Remote once, then share again"
            return
        }
        do {
            for t in things { try outbox.add(file: t.file, name: t.name, text: t.text, target: target) }
            for t in things { if let f = t.file { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) } }
            finish()
        } catch {
            self.error = "Couldn't save it for sending: \(error.localizedDescription)"
        }
    }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.loading { ProgressView() }
                    ForEach(model.things) { t in
                        Label(t.name, systemImage: t.file == nil ? "text.quote" : "doc").lineLimit(1).truncationMode(.middle)
                    }
                } header: { Text(model.things.count == 1 ? "Sending" : "Sending \(model.things.count) items") }
                Section("To") {
                    row(.pc, "PC Downloads folder", "desktopcomputer")
                    row(.newSession, "New Claude session", "plus.circle")
                    ForEach(model.snapshot?.sessions ?? []) { s in
                        row(.session(id: s.id, name: s.name), s.name, "asterisk", note: s.status == "waiting" ? "waiting on a prompt" : nil)
                    }
                }
                if let e = model.error { Section { Text(e).foregroundStyle(.red) } }
                Section {
                    Text("CWB Remote sends it as soon as it's open and connected to the PC.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Send to PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancel() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { model.send() }.disabled(model.loading || model.things.isEmpty).bold()
                }
            }
        }
        .tint(Color(red: 0.91, green: 0.01, blue: 0.15))
    }

    private func row(_ t: OutboxTarget, _ title: String, _ symbol: String, note: String? = nil) -> some View {
        Button { model.target = t } label: {
            HStack {
                Label(title, systemImage: symbol).foregroundStyle(.primary)
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if model.target == t { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .frame(minHeight: 44)
        }
    }
}
