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
            "nameFormat": true, "nameSize": true, "replace": false, "keepDate": true, "notify": true,
            "menuBar": true, "quitDone": false, "encoder": "auto", "resolution": "orig",
            "audio": "aac", "skipH264": true, "skipDone": true, "crf": 22,
            "container": "mp4", "codec": "h264", "fps": "orig",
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
            HStack {
                Image(systemName: "film").accessibilityLabel("unhvec")
                Text("\(Int(conv.overallProgress * 100))%")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

final class UIState: ObservableObject {
    @Published var showOptions = false
    @Published var showImporter = false
    @Published var targeted = false
    @Published var confirmReplace = false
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
    @AppStorage("fixedMbps") private var fixedMbps = 8.0
    @AppStorage("outMode") private var outMode = "sub"
    @AppStorage("customDir") private var customDir = ""
    @AppStorage("resolution") private var resolution = "orig"
    @AppStorage("fps") private var fps = "orig"
    @AppStorage("codec") private var codec = "h264"
    @AppStorage("container") private var container = "mp4"
    @AppStorage("skipH264") private var skipH264 = true
    @AppStorage("replace") private var replace = false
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
        .onChange(of: resolution) { conv.requeueSkipped() }
        .onChange(of: fps) { conv.requeueSkipped() }
        .onChange(of: codec) { conv.requeueSkipped() }
        .confirmationDialog("Replace originals with reduced copies?", isPresented: $ui.confirmReplace) {
            Button("Replace originals", role: .destructive) { conv.start() }
        } message: {
            Text("Videos above the chosen size or frame rate will be reduced and their originals moved to the Bin. To keep them, turn off “Replace originals” in Options.")
        }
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
                Row(item: it, settings: OutputSettings(codec: codec, resolution: resolution, fps: fps, skipSame: skipH264))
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
        case "custom": return customDir.isEmpty ? outFolderName : URL(fileURLWithPath: customDir).lastPathComponent
        default: return outFolderName
        }
    }

    /// A size is worth offering if it would shrink something (or we don't know yet).
    private func canShrink(to size: String) -> Bool {
        conv.items.isEmpty || conv.items.contains { !$0.probed || $0.target(size) != nil }
    }

    private func canLower(to rate: String) -> Bool {
        conv.items.isEmpty || conv.items.contains { !$0.probed || $0.targetFPS(rate) != nil }
    }

    /// Includes the saved value in case it was typed in an older version.
    private var bitrates: [Double] { Set([2, 4, 6, 8, 12, 16, 25, 50, 100, fixedMbps]).sorted() }

    private var outputBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Output").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Format")
                    HStack(spacing: 8) {
                        Picker("Format", selection: $codec) {
                            Text("H.264").tag("h264")
                            Text("H.265").tag("hevc")
                        }
                        .labelsHidden().fixedSize()
                        Picker("File type", selection: $container) {
                            Text(".mp4").tag("mp4")
                            Text(".mov").tag("mov")
                        }
                        .labelsHidden().fixedSize()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Quality")
                    HStack(spacing: 4) {
                        Picker("Quality", selection: $quality) {
                            Text("Same as original").tag("same")
                            Text("Original +30%").tag("plus30")
                            Text("Smaller file").tag("balanced")
                            Text("Fixed bitrate").tag("fixed")
                        }
                        .labelsHidden().fixedSize()
                        if quality == "fixed" {
                            Picker("Bitrate", selection: $fixedMbps) {
                                ForEach(bitrates, id: \.self) { Text("\($0.formatted()) Mbps").tag($0) }
                            }
                            .labelsHidden().fixedSize()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Size")
                    HStack(spacing: 8) {
                    Menu(resolution == "orig" ? "Original" : "\(resolution)p") {
                        ForEach(["orig", "2160", "1080", "720"], id: \.self) { size in
                            Toggle(size == "orig" ? "Original" : "\(size)p",
                                   isOn: Binding(get: { resolution == size }, set: { _ in resolution = size }))
                                .disabled(size != "orig" && !canShrink(to: size))
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Size")
                    Menu(fps == "orig" ? "Original fps" : "\(fps) fps") {
                        ForEach(["orig", "60", "30", "24"], id: \.self) { rate in
                            Toggle(rate == "orig" ? "Original fps" : "\(rate) fps",
                                   isOn: Binding(get: { fps == rate }, set: { _ in fps = rate }))
                                .disabled(rate != "orig" && !canLower(to: rate))
                        }
                    }
                    .fixedSize()
                    .accessibilityLabel("Frame rate")
                    }
                    Text("Save to")
                    Menu {
                        Button("Folder “\(outFolderName)” next to original") { outMode = "sub" }
                        Button("Same folder as original") { outMode = "beside" }
                        Button("Choose folder…") { chooseFolder() }
                    } label: { Label(outLabel.count > 24 ? outLabel.prefix(23) + "…" : outLabel, systemImage: "folder") }
                    .fixedSize()
                }
            }
            .padding(12)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
        }
        .disabled(conv.running)
    }

    private var bottomBar: some View {
        VStack(spacing: 12) {
            outputBox
            actions
        }
        .font(.system(size: 13))
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.bar)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if !conv.running, !conv.items.isEmpty { Button("Clear list") { conv.clear() } }
            Spacer()
            if conv.running {
                Text("\(Int(conv.overallProgress * 100))%").font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                if !conv.selection.isEmpty { Button("Remove \(conv.selection.count) selected") { conv.removeSelected() } }
                Button("Cancel") { conv.cancel() }
            } else {
                if !conv.selection.isEmpty { Button("Remove \(conv.selection.count) selected") { conv.removeSelected() } }
                Button("Convert") {
                    if replace, resolution != "orig" || fps != "orig", !conv.items.isEmpty { ui.confirmReplace = true } else { conv.start() }
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(Tools.ffmpeg == nil)
            }
        }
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
    let settings: OutputSettings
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
        default: Text(item.detail(settings)).font(.system(size: 11)).foregroundStyle(.secondary)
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

/// Only what isn't already in the main window's Output box.
struct OptionsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("nameFormat") private var nameFormat = true
    @AppStorage("nameSize") private var nameSize = true
    @AppStorage("codec") private var codec = "h264"
    @AppStorage("resolution") private var resolution = "orig"
    @AppStorage("fps") private var fps = "orig"
    @AppStorage("replace") private var replace = false
    @AppStorage("keepDate") private var keepDate = true
    @AppStorage("notify") private var notify = true
    @AppStorage("menuBar") private var menuBar = true
    @AppStorage("quitDone") private var quitDone = false
    @AppStorage("skipH264") private var skipH264 = true
    @AppStorage("skipDone") private var skipDone = true
    @AppStorage("encoder") private var encoder = "auto"
    @AppStorage("audio") private var audio = "aac"
    @AppStorage("crf") private var crf = 22

    private var sizeTitle: String {
        let ending = sizeEnding(Int(resolution), fps: Int(fps))
        return ending.isEmpty ? "Name ends with the new size, if resized" : "Name ends with \(ending)"
    }

    private var usesSoftware: Bool { encoder == "software" || (encoder == "auto" && !Tools.isAppleSilicon) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Files") {
                    Toggle("Name ends with \(formatEnding(codec))", isOn: $nameFormat)
                    Toggle(sizeTitle, isOn: $nameSize)
                    Toggle("Keep original creation date", isOn: $keepDate)
                    Toggle("Replace originals (moves them to the Bin)", isOn: $replace)
                }
                Section("Skip") {
                    Toggle("Files that already match the output settings", isOn: $skipH264)
                    Toggle("Files already converted (lets you resume)", isOn: $skipDone)
                }
                Section("Encoding") {
                    Picker("Audio", selection: $audio) {
                        Text("AAC 128k").tag("aac")
                        Text("Copy as is").tag("copy")
                    }
                    Picker("Encoder", selection: $encoder) {
                        Text("Automatic").tag("auto")
                        Text("Hardware (faster)").tag("hardware")
                        Text("Software (smaller files)").tag("software")
                    }
                    if usesSoftware {
                        Stepper("“Smaller file” quality (CRF, lower is better): \(crf)", value: $crf, in: 16...30)
                    }
                }
                Section("Progress") {
                    Toggle("Show progress in the menu bar", isOn: $menuBar)
                    Toggle("Notify me when it’s done", isOn: $notify)
                    Toggle("Quit the app when it’s done", isOn: $quitDone)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Text("Saved automatically").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 480, height: usesSoftware ? 742 : 702)
    }
}
