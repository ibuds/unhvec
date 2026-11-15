import SwiftUI
import UserNotifications

let videoExts: Set<String> = ["mov", "mp4", "m4v"]

enum Tools {
    static let ffmpeg = find("ffmpeg")
    static let ffprobe = find("ffprobe")
    static func find(_ name: String) -> String? {
        for d in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            let p = "\(d)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
    #if arch(arm64)
    static let isAppleSilicon = true
    #else
    static let isAppleSilicon = false
    #endif
}

enum Status {
    case waiting
    case converting(Double)
    case done(inSize: Int64, outSize: Int64)
    case skipped(String)
    case failed(String)
}

struct Item: Identifiable {
    let id = UUID()
    let url: URL
    var status: Status = .waiting
    var codec = ""
    var width = 0
    var height = 0
    var duration = 0.0
    var bitrate = 0.0
    var inSize: Int64 = 0
    var probed = false
    var outURL: URL?

    var detail: String {
        if !probed { return "Reading…" }
        if codec.isEmpty { return "Couldn’t read this file" }
        var parts = [codec == "hevc" ? "HEVC" : codec == "h264" ? "H.264" : codec.uppercased()]
        if height >= 2000 { parts.append("4K") } else if height > 0 { parts.append("\(height)p") }
        if duration > 0 { parts.append(fmtTime(duration)) }
        return parts.joined(separator: " · ")
    }
}

func fmtTime(_ s: Double) -> String {
    let t = Int(s)
    return "\(t / 60):" + String(format: "%02d", t % 60)
}

func fmtSize(_ b: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var s = ""
    func append(_ t: String) {
        lock.lock(); s += t; if s.count > 4000 { s = String(s.suffix(2000)) }; lock.unlock()
    }
    var value: String { lock.lock(); defer { lock.unlock() }; return s }
}

struct ProbeResult { var codec = ""; var w = 0; var h = 0; var dur = 0.0; var br = 0.0 }

func probe(_ url: URL) -> ProbeResult? {
    guard let fp = Tools.ffprobe else { return nil }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: fp)
    p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries",
                   "stream=codec_name,width,height,bit_rate:format=duration,bit_rate",
                   "-of", "json", url.path]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    var r = ProbeResult()
    if let s = (j["streams"] as? [[String: Any]])?.first {
        r.codec = s["codec_name"] as? String ?? ""
        r.w = s["width"] as? Int ?? 0
        r.h = s["height"] as? Int ?? 0
        r.br = Double(s["bit_rate"] as? String ?? "") ?? 0
    }
    if let f = j["format"] as? [String: Any] {
        r.dur = Double(f["duration"] as? String ?? "") ?? 0
        if r.br == 0 { r.br = (Double(f["bit_rate"] as? String ?? "") ?? 0) * 0.94 }
    }
    return r
}

@MainActor
final class Converter: ObservableObject {
    static let shared = Converter()
    @Published var items: [Item] = []
    @Published var running = false
    @Published var notice: String?
    @Published var selection = Set<UUID>()
    private var procs: [UUID: Process] = [:]
    private var cancelled = false
    private var activity: NSObjectProtocol?
    private let d = UserDefaults.standard

    var useHardware: Bool {
        switch d.string(forKey: "encoder") ?? "auto" {
        case "hardware": return true
        case "software": return false
        default: return Tools.isAppleSilicon
        }
    }

    var overallProgress: Double {
        let total = items.filter { if case .skipped = $0.status { return false }; return true }
        guard !total.isEmpty else { return 0 }
        let sum = total.reduce(0.0) { acc, it in
            switch it.status {
            case .done: return acc + 1
            case .converting(let p): return acc + p
            default: return acc
            }
        }
        return sum / Double(total.count)
    }

    var doneCount: Int { items.filter { if case .done = $0.status { return true }; return false }.count }
    var waitingCount: Int { items.filter { if case .waiting = $0.status { return true }; return false }.count }
    var savedBytes: Int64 {
        items.reduce(0) { acc, it in
            if case .done(let i, let o) = it.status { return acc + (i - o) }
            return acc
        }
    }
    var finishedAll: Bool { !running && doneCount > 0 && waitingCount == 0 }

    // MARK: adding files

    func add(_ urls: [URL]) {
        var found: [URL] = []
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let en = fm.enumerator(at: u, includingPropertiesForKeys: nil,
                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    for case let f as URL in en where videoExts.contains(f.pathExtension.lowercased()) && f.deletingLastPathComponent().lastPathComponent != "h264-out" {
                        found.append(f)
                    }
                }
            } else if videoExts.contains(u.pathExtension.lowercased()) {
                found.append(u)
            }
        }
        let existing = Set(items.map { $0.url })
        for u in found.sorted(by: { $0.path < $1.path }) where !existing.contains(u) {
            var it = Item(url: u)
            it.inSize = (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0
            items.append(it)
            let id = it.id
            Task.detached(priority: .userInitiated) {
                let r = probe(u)
                await MainActor.run { Converter.shared.setProbe(id, r) }
            }
        }
    }

    private func setProbe(_ id: UUID, _ r: ProbeResult?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].probed = true
        if let r {
            items[i].codec = r.codec; items[i].width = r.w; items[i].height = r.h
            items[i].duration = r.dur; items[i].bitrate = r.br
        }
    }

    func clear() {
        guard !running else { return }
        items.removeAll()
    }

    func removeSelected() {
        items.removeAll { it in
            if case .converting = it.status { return false }
            return selection.contains(it.id)
        }
        selection.removeAll()
    }

    func removeFinished() {
        items.removeAll { if case .waiting = $0.status { return false }; if case .converting = $0.status { return false }; return true }
    }

    // MARK: running

    func start() {
        guard !running, Tools.ffmpeg != nil else { return }
        for i in items.indices {
            switch items[i].status {
            case .failed, .skipped: items[i].status = .waiting
            default: break
            }
        }
        guard waitingCount > 0 else { return }
        running = true
        cancelled = false
        notice = nil
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting video")
        if d.bool(forKey: "notify") {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        let workers = useHardware ? 2 : 1
        Task {
            await withTaskGroup(of: Void.self) { g in
                for _ in 0..<workers { g.addTask { await Converter.shared.worker() } }
            }
            Converter.shared.finish()
        }
    }

    func cancel() {
        cancelled = true
        for p in procs.values { p.terminate() }
    }

    private func claimNext() -> UUID? {
        guard !cancelled, notice == nil, let i = items.firstIndex(where: { if case .waiting = $0.status { return true }; return false }) else { return nil }
        items[i].status = .converting(0)
        return items[i].id
    }

    private func worker() async {
        while let id = claimNext() { await process(id) }
    }

    private func finish() {
        running = false
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        for i in items.indices { if case .converting = items[i].status { items[i].status = .waiting } }
        if !cancelled && doneCount > 0 {
            if d.bool(forKey: "notify") {
                let c = UNMutableNotificationContent()
                c.title = "\(doneCount) video\(doneCount == 1 ? "" : "s") converted"
                c.body = savedBytes > 0 ? "Saved \(fmtSize(savedBytes))." : "All done."
                c.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
            }
            if d.bool(forKey: "quitDone") { NSApp.terminate(nil) }
        }
    }

    private func set(_ id: UUID, _ s: Status) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].status = s }
    }

    private func setProgress(_ id: UUID, _ p: Double) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if case .converting(let old) = items[i].status, p - old < 0.01 { return }
        items[i].status = .converting(min(p, 0.99))
    }

    private func process(_ id: UUID) async {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[idx]
        if !item.probed {
            let u = item.url
            let r = await Task.detached { probe(u) }.value
            setProbe(id, r)
            item = items.first(where: { $0.id == id }) ?? item
        }
        if item.codec.isEmpty { set(id, .failed("Couldn’t read this file.")); return }
        if d.bool(forKey: "skipH264"), item.codec == "h264" { set(id, .skipped("Already H.264, left as is")); return }

        let fm0 = FileManager.default
        let dir = outDir(item)
        let plain = dir.appendingPathComponent(baseName(item) + ".mp4")
        try? fm0.removeItem(atPath: plain.path + ".part")
        if d.bool(forKey: "skipDone"), fm0.fileExists(atPath: plain.path) {
            let u = plain
            let od = await Task.detached { probe(u)?.dur ?? 0 }.value
            if od > 0, abs(od - item.duration) <= max(1.5, item.duration * 0.02) {
                set(id, .skipped("Already converted")); return
            }
        }
        try? fm0.createDirectory(at: dir, withIntermediateDirectories: true)
        var fs = statfs()
        if statfs(dir.path, &fs) == 0,
           Int64(fs.f_bavail) * Int64(fs.f_bsize) < item.inSize + 300_000_000 {
            notice = "Not enough free disk space. Free some up and press Convert to continue."
            set(id, .waiting)
            return
        }
        let out = outputURL(item)
        let part = URL(fileURLWithPath: out.path + ".part")
        let args = buildArgs(item, output: part)
        let dur = item.duration

        let tail = Box()
        let status: Int32 = await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: Tools.ffmpeg!)
            p.arguments = args
            let o = Pipe(), e = Pipe()
            p.standardOutput = o
            p.standardError = e
            p.standardInput = FileHandle.nullDevice
            o.fileHandleForReading.readabilityHandler = { h in
                let data = h.availableData
                guard !data.isEmpty, let s = String(data: data, encoding: .utf8), dur > 0 else { return }
                for line in s.split(separator: "\n") where line.hasPrefix("out_time_us=") {
                    if let us = Double(line.dropFirst(12)) {
                        let frac = us / 1_000_000 / dur
                        Task { @MainActor in Converter.shared.setProgress(id, frac) }
                    }
                }
            }
            e.fileHandleForReading.readabilityHandler = { h in
                let data = h.availableData
                if !data.isEmpty, let s = String(data: data, encoding: .utf8) { tail.append(s) }
            }
            p.terminationHandler = { pr in
                o.fileHandleForReading.readabilityHandler = nil
                e.fileHandleForReading.readabilityHandler = nil
                cont.resume(returning: pr.terminationStatus)
            }
            do { try p.run(); procs[id] = p } catch { cont.resume(returning: -1) }
        }
        procs[id] = nil

        let fm = FileManager.default
        if cancelled { try? fm.removeItem(at: part); set(id, .waiting); return }
        guard status == 0 else {
            try? fm.removeItem(at: part)
            let last = tail.value.split(separator: "\n").last.map(String.init) ?? ""
            if last.contains("No space left") { notice = "The disk is full. Free some space up and press Convert to continue."; set(id, .waiting); return }
            set(id, .failed(last.isEmpty ? "Couldn’t convert this file." : String(last.prefix(120))))
            return
        }
        do {
            try fm.moveItem(at: part, to: out)
        } catch {
            try? fm.removeItem(at: part)
            set(id, .failed("Couldn’t save the converted file.")); return
        }
        if d.bool(forKey: "keepDate"),
           let attrs = try? fm.attributesOfItem(atPath: item.url.path) {
            var keep: [FileAttributeKey: Any] = [:]
            if let c = attrs[.creationDate] { keep[.creationDate] = c }
            if let m = attrs[.modificationDate] { keep[.modificationDate] = m }
            try? fm.setAttributes(keep, ofItemAtPath: out.path)
        }
        let outSize = (try? fm.attributesOfItem(atPath: out.path)[.size] as? Int64) ?? 0
        if d.bool(forKey: "replace") { try? fm.trashItem(at: item.url, resultingItemURL: nil) }
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].outURL = out
            items[i].status = .done(inSize: item.inSize, outSize: outSize)
        }
    }

    // MARK: ffmpeg setup

    func baseName(_ it: Item) -> String {
        it.url.deletingPathExtension().lastPathComponent + (d.string(forKey: "suffix") ?? "-h264")
    }

    func outDir(_ it: Item) -> URL {
        let parent = it.url.deletingLastPathComponent()
        switch d.string(forKey: "outMode") ?? "sub" {
        case "beside": return parent
        case "custom":
            if let c = d.string(forKey: "customDir"), !c.isEmpty { return URL(fileURLWithPath: c) }
        default: break
        }
        return parent.appendingPathComponent("h264-out")
    }

    func outputURL(_ it: Item) -> URL {
        let fm = FileManager.default
        let base = baseName(it)
        let dir = outDir(it)
        var u = dir.appendingPathComponent(base + ".mp4")
        var n = 2
        while fm.fileExists(atPath: u.path) || fm.fileExists(atPath: u.path + ".part") || u == it.url {
            u = dir.appendingPathComponent("\(base) \(n).mp4"); n += 1
        }
        return u
    }

    func buildArgs(_ it: Item, output: URL) -> [String] {
        let hw = useHardware
        let q = d.string(forKey: "quality") ?? "same"
        var rate: Double? = nil
        switch q {
        case "same": rate = it.bitrate > 0 ? it.bitrate : nil
        case "plus30": rate = it.bitrate > 0 ? it.bitrate * 1.3 : nil
        case "fixed": rate = max(1, d.double(forKey: "fixedMbps")) * 1_000_000
        default: rate = nil
        }
        var a = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error"]
        if hw { a += ["-hwaccel", "videotoolbox"] }
        a += ["-i", it.url.path, "-map", "0:v:0", "-map", "0:a?", "-map_metadata", "0"]
        let res = d.string(forKey: "resolution") ?? "orig"
        if res != "orig", let h = Int(res), it.height > h { a += ["-vf", "scale=-2:\(h)"] }
        if hw {
            a += ["-c:v", "h264_videotoolbox", "-profile:v", "high"]
            a += rate != nil ? ["-b:v", String(Int(rate!))] : ["-q:v", "65"]
        } else {
            a += ["-c:v", "libx264", "-preset", "medium"]
            a += rate != nil ? ["-b:v", String(Int(rate!))] : ["-crf", String(d.integer(forKey: "crf") == 0 ? 22 : d.integer(forKey: "crf"))]
        }
        a += ["-pix_fmt", "yuv420p", "-tag:v", "avc1"]
        if (d.string(forKey: "audio") ?? "aac") == "copy" { a += ["-c:a", "copy"] } else { a += ["-c:a", "aac", "-b:a", "128k"] }
        a += ["-movflags", "+faststart", "-f", "mp4", "-progress", "pipe:1", "-nostats", output.path]
        return a
    }
}
