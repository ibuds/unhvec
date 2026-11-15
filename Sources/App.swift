import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated { !Converter.shared.running }
    }
}

@main
struct unhvecApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var conv = Converter.shared
    @AppStorage("menuBar") private var menuBar = true

    init() {
        UserDefaults.standard.register(defaults: [
            "quality": "same", "fixedMbps": 8.0, "outMode": "sub", "customDir": "",
            "suffix": "-h264", "replace": false, "keepDate": true, "notify": true,
            "menuBar": true, "quitDone": false, "encoder": "auto", "resolution": "orig",
            "audio": "aac", "skipH264": true, "skipDone": true, "crf": 22,
        ])
    }

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(conv)
        }
        .defaultSize(width: 760, height: 520)
        .windowResizability(.contentMinSize)

        MenuBarExtra(isInserted: Binding(get: { menuBar && conv.running }, set: { _ in })) {
            MenuPanel().environmentObject(conv)
        } label: {
            Text("unhvec \(Int(conv.overallProgress * 100))%")
        }
        .menuBarExtraStyle(.window)
    }
}

final class UIState: ObservableObject {
    @Published var showOptions = false
    @Published var showImporter = false
    @Published var targeted = false
    @Published var advanced = false
}

struct MenuPanel: View {
    @EnvironmentObject var conv: Converter
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let n = conv.items.count
            let d = conv.doneCount
            Text("Converting \(min(d + 1, n)) of \(n)").font(.headline)
            if let cur = conv.items.first(where: { if case .converting = $0.status { return true }; return false }) {
                Text(cur.url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            ProgressView(value: conv.overallProgress)
            HStack {
                Button("Open") { NSApp.activate(ignoringOtherApps: true); NSApp.windows.first?.makeKeyAndOrderFront(nil) }
                Button("Cancel") { conv.cancel() }
            }
        }
        .padding(14).frame(width: 240)
    }
}

struct ContentView: View {
    @EnvironmentObject var conv: Converter
    @AppStorage("quality") private var quality = "same"
    @AppStorage("outMode") private var outMode = "sub"
    @AppStorage("customDir") private var customDir = ""
    @StateObject private var ui = UIState()

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                if Tools.ffmpeg == nil { missingFFmpeg } else if let n = conv.notice { noticeBanner(n) } else if conv.finishedAll { summary }
                dropZone
                list
            }
            .padding(16)
            Divider()
            bottomBar
        }
        .frame(minWidth: 700, minHeight: 460)
        .toolbar {
            ToolbarItem { Button("Options…") { ui.showOptions = true } }
        }
        .sheet(isPresented: $ui.showOptions) { OptionsSheet() }
        .fileImporter(isPresented: $ui.showImporter, allowedContentTypes: [.movie, .folder], allowsMultipleSelection: true) { r in
            if case .success(let urls) = r { conv.add(urls) }
        }
        .onDrop(of: [.fileURL], isTargeted: $ui.targeted) { providers in
            var urls: [URL] = []
            let g = DispatchGroup()
            for p in providers {
                g.enter()
                _ = p.loadObject(ofClass: URL.self) { u, _ in
                    if let u { DispatchQueue.main.async { urls.append(u); g.leave() } } else { g.leave() }
                }
            }
            g.notify(queue: .main) { conv.add(urls) }
            return true
        }
    }

    private var missingFFmpeg: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("ffmpeg isn’t installed. Run this in Terminal, then reopen the app:")
            Text("brew install ffmpeg").font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Spacer()
        }
        .font(.system(size: 12)).padding(10)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    private func noticeBanner(_ n: String) -> some View {
        HStack {
            Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(.orange)
            Text(n)
            Spacer()
        }
        .font(.system(size: 12)).padding(10)
        .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
    }

    private var summary: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle").font(.system(size: 24)).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(conv.doneCount) video\(conv.doneCount == 1 ? "" : "s") converted").font(.system(size: 14, weight: .semibold))
                Text(conv.savedBytes > 0 ? "Saved \(fmtSize(conv.savedBytes))." : "All done.").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Show in Finder") {
                let urls = conv.items.compactMap { $0.outURL }
                if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
        }
        .padding(12)
        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
    }

    private var dropZone: some View {
        HStack(spacing: 14) {
            Image(systemName: "film").font(.system(size: 24)).foregroundStyle(.secondary)
            Text("Drop videos or a folder here").font(.system(size: 14, weight: .semibold))
            Spacer()
            Button("Choose files…") { ui.showImporter = true }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .foregroundStyle(ui.targeted ? Color.accentColor : Color.secondary.opacity(0.5))
        )
    }

    private var list: some View {
        List(selection: $conv.selection) {
            ForEach(conv.items) { it in
                Row(item: it)
                    .listRowInsets(EdgeInsets())
                    .tag(it.id)
                    .contextMenu {
                        Button("Remove from list") {
                            if !conv.selection.contains(it.id) { conv.selection = [it.id] }
                            conv.removeSelected()
                        }
                    }
            }
        }
        .listStyle(.plain)
        .onDeleteCommand { conv.removeSelected() }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { if conv.items.isEmpty { Text("Nothing here yet").foregroundStyle(.secondary) } }
    }

    private var outLabel: String {
        switch outMode {
        case "beside": return "Same folder"
        case "custom": return customDir.isEmpty ? "h264-out" : URL(fileURLWithPath: customDir).lastPathComponent
        default: return "h264-out"
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Text("Quality")
            Picker("Quality", selection: $quality) {
                Text("Same as original").tag("same")
                Text("Original +30%").tag("plus30")
                Text("Smaller file").tag("balanced")
                Text("Fixed bitrate").tag("fixed")
            }
            .labelsHidden().fixedSize()
            Text("Save to").padding(.leading, 6)
            Menu {
                Button("Folder “h264-out” next to original") { outMode = "sub" }
                Button("Same folder as original") { outMode = "beside" }
                Button("Choose folder…") { chooseFolder() }
            } label: { Label(outLabel, systemImage: "folder") }
            .fixedSize()
            Spacer()
            Text(conv.useHardware ? (Tools.isAppleSilicon ? "Apple Silicon" : "Hardware encoder") : "Software encoder")
                .font(.system(size: 12)).foregroundStyle(.green)
            if conv.running {
                Text("\(Int(conv.overallProgress * 100))%").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                if !conv.selection.isEmpty { Button("Remove \(conv.selection.count) selected") { conv.removeSelected() } }
                Button("Cancel") { conv.cancel() }
            } else {
                if !conv.selection.isEmpty { Button("Remove \(conv.selection.count) selected") { conv.removeSelected() } }
                if !conv.items.isEmpty { Button("Clear list") { conv.clear() } }
                Button("Convert") { conv.start() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(Tools.ffmpeg == nil)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16).frame(height: 56)
        .background(.bar)
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Choose"
        if p.runModal() == .OK, let u = p.url { customDir = u.path; outMode = "custom" }
    }
}

struct Row: View {
    let item: Item
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                subtitle
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(isActive ? Color.accentColor.opacity(0.08) : .clear)
    }

    private var isActive: Bool { if case .converting = item.status { return true }; return false }

    @ViewBuilder private var subtitle: some View {
        switch item.status {
        case .done(let i, let o): Text("\(fmtSize(i)) → \(fmtSize(o))").font(.system(size: 11)).foregroundStyle(.secondary)
        case .skipped(let m): Text(m).font(.system(size: 11)).foregroundStyle(.secondary)
        case .failed(let m): Text(m).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1)
        default: Text(item.detail).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var trailing: some View {
        switch item.status {
        case .waiting: badge("Waiting", .gray)
        case .converting(let p):
            HStack(spacing: 8) {
                ProgressView(value: p).frame(width: 110)
                Text("\(Int(p * 100))%").font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundStyle(Color.accentColor)
            }
        case .done: badge("Done", .green)
        case .skipped: badge("Skipped", .orange)
        case .failed: badge("Failed", .red)
        }
    }

    private func badge(_ t: String, _ c: Color) -> some View {
        Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(c)
            .padding(.horizontal, 9).padding(.vertical, 2)
            .background(c.opacity(0.16), in: Capsule())
    }
}

struct OptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("quality") private var quality = "same"
    @AppStorage("fixedMbps") private var fixedMbps = 8.0
    @AppStorage("suffix") private var suffix = "-h264"
    @AppStorage("replace") private var replace = false
    @AppStorage("keepDate") private var keepDate = true
    @AppStorage("notify") private var notify = true
    @AppStorage("menuBar") private var menuBar = true
    @AppStorage("quitDone") private var quitDone = false
    @AppStorage("skipH264") private var skipH264 = true
    @AppStorage("skipDone") private var skipDone = true
    @AppStorage("encoder") private var encoder = "auto"
    @AppStorage("resolution") private var resolution = "orig"
    @AppStorage("audio") private var audio = "aac"
    @AppStorage("crf") private var crf = 22
    @StateObject private var ui = UIState()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Options").font(.system(size: 16, weight: .semibold)).padding(.bottom, 12)
            ScrollView {
            VStack(alignment: .leading, spacing: 14) {
            group("Quality") {
                Picker("", selection: $quality) {
                    Text("Same as original — matches each file’s bitrate").tag("same")
                    Text("Original +30% — closer match for HEVC").tag("plus30")
                    Text("Smaller file").tag("balanced")
                    Text("Fixed").tag("fixed")
                }
                .pickerStyle(.radioGroup).labelsHidden()
                if quality == "fixed" {
                    row("Bitrate") { TextField("", value: $fixedMbps, format: .number).textFieldStyle(.roundedBorder).frame(width: 60); Text("Mbps") }
                }
            }
            group("Save") {
                row("Name ends with") { TextField("", text: $suffix).textFieldStyle(.roundedBorder) }
                Toggle("Replace originals (moves them to the Bin)", isOn: $replace)
                Toggle("Keep original creation date", isOn: $keepDate)
                Toggle("Skip files that are already H.264", isOn: $skipH264)
                Toggle("Skip files already converted (lets you resume)", isOn: $skipDone)
            }
            group("When it’s done") {
                Toggle("Show a notification", isOn: $notify)
                Toggle("Show progress in the menu bar", isOn: $menuBar)
                Toggle("Quit the app", isOn: $quitDone)
            }
            VStack(alignment: .leading, spacing: 6) {
                Button { ui.advanced.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: ui.advanced ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold))
                        Text("ADVANCED").font(.system(size: 11, weight: .semibold))
                    }.foregroundStyle(.secondary).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if ui.advanced {
                    boxed {
                        row("Encoder") { Picker("", selection: $encoder) {
                            Text("Automatic").tag("auto"); Text("Hardware").tag("hardware"); Text("Software").tag("software") }.labelsHidden().fixedSize() }
                        row("Size") { Picker("", selection: $resolution) {
                            Text("Original").tag("orig"); Text("1080p").tag("1080"); Text("720p").tag("720") }.labelsHidden().fixedSize() }
                        row("Audio") { Picker("", selection: $audio) {
                            Text("AAC 128k").tag("aac"); Text("Copy as is").tag("copy") }.labelsHidden().fixedSize() }
                        row("Software quality (CRF)") { Stepper("\(crf)", value: $crf, in: 16...30) }
                    }
                } else {
                    Text("Encoder, size, audio and speed. The defaults are fine for most people.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            }
            .padding(.trailing, 4)
            }
            HStack {
                Text("Saved automatically").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }.padding(.top, 12)
        }
        .font(.system(size: 13))
        .padding(22).frame(width: 500, height: ui.advanced ? 720 : 600)
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            boxed(c)
        }
    }

    private func boxed<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) { c() }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 10) { Text(label).frame(width: 150, alignment: .leading); c().frame(maxWidth: .infinity, alignment: .leading) }
    }
}
