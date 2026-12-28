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
    /// Older ffmpeg versions can't turn HDR into standard color without extra libraries.
    static let canToneMap: Bool = {
        guard let ffmpeg else { return false }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-h", "filter=scale"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let help = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return help.contains("out_transfer") && help.contains("perceptual")
    }()
    #if arch(arm64)
    static let isAppleSilicon = true
    #else
    static let isAppleSilicon = false
    #endif
}

func codecName(_ c: String) -> String {
    c == "hevc" ? "H.265" : c == "h264" ? "H.264" : c.uppercased()
}

/// The endings that can be added to a file's name, such as "-h264" and "-1080p-30fps".
func formatEnding(_ codec: String) -> String { codec == "hevc" ? "-h265" : "-h264" }
func sizeEnding(_ size: Int?, fps: Int?) -> String {
    (size.map { "-\($0)p" } ?? "") + (fps.map { "-\($0)fps" } ?? "")
}

let outFolderName = "converted"
/// Not searched when a folder is added, so finished copies aren't converted again. Includes the older names.
let outFolderNames: Set<String> = [outFolderName, "h264-out", "h265-out"]

/// The settings that decide whether a file needs work, and what its row says will happen.
struct OutputSettings {
    var codec = "h264"
    var resolution = "orig"
    var fps = "orig"
    var skipSame = true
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
    var pixFmt = ""
    var transfer = ""
    var width = 0
    var height = 0
    var fps = 0.0
    var duration = 0.0
    var bitrate = 0.0
    var inSize: Int64 = 0
    var probed = false
    var outURL: URL?
    var outTarget: Int?
    var outFPS: Int?
    var outCodec = ""

    /// More than 8 bits per color, which HDR needs.
    var isHighBitDepth: Bool { ["10le", "12le", "16le"].contains { pixFmt.hasSuffix($0) } }

    /// HLG (phones) or PQ (HDR10)
    var isHDR: Bool { transfer == "arib-std-b67" || transfer == "smpte2084" }

    /// H.264 players mostly ignore HDR and show it with wrong colors, so it gets standard color.
    func toneMaps(to out: String) -> Bool { isHDR && out == "h264" && Tools.canToneMap }

    /// The "1080" in 1080p. Using the shorter side makes it right for portrait and rotated videos too.
    var shortSide: Int { min(width, height) }

    /// The size to shrink to, or nil to keep the original size. Never enlarges.
    func target(_ resolution: String) -> Int? {
        guard let t = Int(resolution), shortSide > t else { return nil }
        return t
    }

    /// The frame rate to lower to, or nil to keep the original. Never raises it. The 5% slack is
    /// for phone videos, whose "30 fps" often averages slightly more.
    func targetFPS(_ setting: String) -> Int? {
        guard let t = Int(setting), fps > Double(t) * 1.05 else { return nil }
        return t
    }

    func willSkip(_ s: OutputSettings) -> Bool {
        s.skipSame && codec == s.codec && target(s.resolution) == nil && targetFPS(s.fps) == nil
    }

    func detail(_ s: OutputSettings) -> String {
        let out = s.codec
        if !probed { return "Reading…" }
        if codec.isEmpty { return "Couldn’t read this file" }
        var parts = [codec == out ? codecName(codec) : "\(codecName(codec)) → \(codecName(out))"]
        if shortSide > 0 { parts.append("\(shortSide)p" + (target(s.resolution).map { " → \($0)p" } ?? "")) }
        if let t = targetFPS(s.fps) { parts.append("\(Int(fps.rounded())) → \(t) fps") }
        if toneMaps(to: out), !willSkip(s) { parts.append("HDR → SDR") }
        if duration > 0 { parts.append(fmtTime(duration)) }
        if willSkip(s) { parts.append("already \(codecName(out)), will be skipped") }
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

struct ProbeResult { var codec = ""; var pixFmt = ""; var transfer = ""; var w = 0; var h = 0; var fps = 0.0; var dur = 0.0; var br = 0.0 }

func probe(_ url: URL) -> ProbeResult? {
    guard let fp = Tools.ffprobe else { return nil }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: fp)
    p.arguments = ["-v", "error", "-select_streams", "v:0", "-show_entries",
                   "stream=codec_name,pix_fmt,color_transfer,width,height,avg_frame_rate,bit_rate:format=duration,bit_rate",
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
        r.pixFmt = s["pix_fmt"] as? String ?? ""
        r.transfer = s["color_transfer"] as? String ?? ""
        r.w = s["width"] as? Int ?? 0
        r.h = s["height"] as? Int ?? 0
        let rate = (s["avg_frame_rate"] as? String ?? "").split(separator: "/").compactMap { Double($0) }
        if rate.count == 2, rate[1] > 0 { r.fps = rate[0] / rate[1] }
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
    private var replaceOriginals = false
    private var activity: NSObjectProtocol?
    private let d = UserDefaults.standard

    private var resolution: String { d.string(forKey: "resolution") ?? "orig" }
    private var fps: String { d.string(forKey: "fps") ?? "orig" }
    private var settings: OutputSettings {
        OutputSettings(codec: outCodec, resolution: resolution, fps: fps, skipSame: d.bool(forKey: "skipH264"))
    }
    private var container: String { d.string(forKey: "container") == "mov" ? "mov" : "mp4" }
    private var outCodec: String { d.string(forKey: "codec") == "hevc" ? "hevc" : "h264" }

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
                    for case let f as URL in en where videoExts.contains(f.pathExtension.lowercased()) && !outFolderNames.contains(f.deletingLastPathComponent().lastPathComponent) {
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
            items[i].codec = r.codec; items[i].pixFmt = r.pixFmt; items[i].transfer = r.transfer; items[i].width = r.w; items[i].height = r.h; items[i].fps = r.fps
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

    /// Skipped files may need work after the output settings change, so let their rows show the new plan.
    func requeueSkipped() {
        guard !running else { return }
        for i in items.indices { if case .skipped = items[i].status { items[i].status = .waiting } }
    }

    // MARK: running

    func start() {
        guard !running, Tools.ffmpeg != nil else { return }
        for i in items.indices {
            switch items[i].status {
            case .failed, .skipped: items[i].status = .waiting
            case .done:
                // Convert again if different output settings were picked since, and the original is still there.
                let it = items[i]
                if it.target(resolution) != it.outTarget || it.targetFPS(fps) != it.outFPS || it.outURL?.pathExtension != container || it.outCodec != outCodec,
                   !it.willSkip(settings),
                   FileManager.default.fileExists(atPath: it.url.path) { items[i].status = .waiting }
            default: break
            }
        }
        guard waitingCount > 0 else { return }
        running = true
        cancelled = false
        replaceOriginals = d.bool(forKey: "replace")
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
        if item.willSkip(settings) {
            let name = codecName(outCodec)
            set(id, .skipped(resolution == "orig" && fps == "orig" ? "Already \(name), left as is" : "Already \(name) within the chosen size and frame rate, left as is"))
            return
        }

        let fm0 = FileManager.default
        let dir = outDir(item)
        try? fm0.removeItem(atPath: dir.appendingPathComponent(baseName(item) + ".\(container)").path + ".part")
        if d.bool(forKey: "skipDone"), await hasFinishedCopy(item, in: dir) { set(id, .skipped("Already converted")); return }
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
        let target = item.target(resolution)
        let targetFPS = item.targetFPS(fps)
        let codec = outCodec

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
        if replaceOriginals { try? fm.trashItem(at: item.url, resultingItemURL: nil) }
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].outURL = out
            items[i].outTarget = target
            items[i].outFPS = targetFPS
            items[i].outCodec = codec
            items[i].status = .done(inSize: item.inSize, outSize: outSize)
        }
    }

    // MARK: ffmpeg setup

    func baseName(_ it: Item) -> String {
        it.url.deletingPathExtension().lastPathComponent
            + (d.bool(forKey: "nameFormat") ? formatEnding(outCodec) : "")
            + (d.bool(forKey: "nameSize") ? sizeEnding(it.target(resolution), fps: it.targetFPS(fps)) : "")
    }

    /// Looks through "clip.mp4", "clip 2.mp4" and so on for a copy made with the current settings.
    /// The name alone isn't enough, since it may leave out the format or size.
    private func hasFinishedCopy(_ it: Item, in dir: URL) async -> Bool {
        let base = baseName(it), ext = container, codec = outCodec
        let short = it.target(resolution) ?? it.shortSide
        let rate = it.targetFPS(fps).map(Double.init) ?? it.fps
        return await Task.detached {
            var n = 1
            while true {
                let u = dir.appendingPathComponent(n == 1 ? "\(base).\(ext)" : "\(base) \(n).\(ext)")
                guard FileManager.default.fileExists(atPath: u.path) else { return false }
                n += 1
                if u.path.lowercased() == it.url.path.lowercased() { continue }
                if let m = probe(u), m.dur > 0, m.codec == codec,
                   abs(m.dur - it.duration) <= max(1.5, it.duration * 0.02),
                   abs(min(m.w, m.h) - short) <= 1,
                   rate == 0 || abs(m.fps - rate) <= rate * 0.1 { return true }
            }
        }.value
    }

    func outDir(_ it: Item) -> URL {
        let parent = it.url.deletingLastPathComponent()
        switch d.string(forKey: "outMode") ?? "sub" {
        case "beside": return parent
        case "custom":
            if let c = d.string(forKey: "customDir"), !c.isEmpty { return URL(fileURLWithPath: c) }
        default: break
        }
        return parent.appendingPathComponent(outFolderName)
    }

    func outputURL(_ it: Item) -> URL {
        let fm = FileManager.default
        let base = baseName(it)
        let dir = outDir(it)
        var u = dir.appendingPathComponent(base + ".\(container)")
        var n = 2
        while fm.fileExists(atPath: u.path) || fm.fileExists(atPath: u.path + ".part") || u == it.url {
            u = dir.appendingPathComponent("\(base) \(n).\(container)"); n += 1
        }
        return u
    }

    func buildArgs(_ it: Item, output: URL) -> [String] {
        let hw = useHardware
        let q = d.string(forKey: "quality") ?? "same"
        let target = it.target(resolution)
        // Fewer pixels need fewer bits, so matching the original's bitrate means matching it per pixel.
        // Dropping frames saves less than that, since the ones left differ more from each other.
        let targetFPS = it.targetFPS(fps)
        let shrink = (target.map { pow(Double($0) / Double(it.shortSide), 2) } ?? 1)
            * (targetFPS.map { sqrt(Double($0) / it.fps) } ?? 1)
        var rate: Double? = nil
        switch q {
        case "same": rate = it.bitrate > 0 ? it.bitrate * shrink : nil
        case "plus30": rate = it.bitrate > 0 ? it.bitrate * 1.3 * shrink : nil
        case "fixed": rate = max(1, d.double(forKey: "fixedMbps")) * 1_000_000
        default: rate = nil
        }
        var a = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error"]
        if hw { a += ["-hwaccel", "videotoolbox"] }
        a += ["-i", it.url.path, "-map", "0:v:0", "-map", "0:a?", "-map_metadata", "0"]
        var filters: [String] = []
        if let f = targetFPS {
            // 59.94 fps video goes to 29.97, not 30, so every second frame is dropped evenly.
            let ntsc = abs(it.fps * 1.001 - (it.fps * 1.001).rounded()) < 0.005 && abs(it.fps - it.fps.rounded()) > 0.01
            filters.append(ntsc ? "fps=\(f)000/1001" : "fps=\(f)")
        }
        var scale: [String] = []
        if let t = target { scale += ["w='if(gt(iw,ih),-2,\(t))'", "h='if(gt(iw,ih),\(t),-2)'"] }
        if it.toneMaps(to: outCodec) {
            scale += ["out_color_matrix=bt709", "out_primaries=bt709", "out_transfer=bt709", "out_range=tv", "intent=perceptual"]
        }
        if !scale.isEmpty { filters.append("scale=" + scale.joined(separator: ":")) }
        if !filters.isEmpty { a += ["-vf", filters.joined(separator: ",")] }
        let crf = d.integer(forKey: "crf") == 0 ? 22 : d.integer(forKey: "crf")
        let hevc = outCodec == "hevc"
        // H.265 keeps 10-bit color (and so HDR). H.264 stays 8-bit so it plays everywhere.
        let tenBit = hevc && it.isHighBitDepth
        if hevc, hw {
            a += ["-c:v", "hevc_videotoolbox", "-profile:v", tenBit ? "main10" : "main"]
            a += rate != nil ? ["-b:v", String(Int(rate!))] : ["-q:v", "65"]
        } else if hevc {
            // x265 looks about the same as x264 at a CRF 5 higher.
            a += ["-c:v", "libx265", "-preset", "medium", "-x265-params", "log-level=error"]
            a += rate != nil ? ["-b:v", String(Int(rate!))] : ["-crf", String(crf + 5)]
        } else if hw {
            a += ["-c:v", "h264_videotoolbox", "-profile:v", "high"]
            a += rate != nil ? ["-b:v", String(Int(rate!))] : ["-q:v", "65"]
        } else {
            a += ["-c:v", "libx264", "-preset", "medium"]
            a += rate != nil ? ["-b:v", String(Int(rate!))] : ["-crf", String(crf)]
        }
        a += ["-pix_fmt", tenBit ? (hw ? "p010le" : "yuv420p10le") : "yuv420p", "-tag:v", hevc ? "hvc1" : "avc1"]
        if (d.string(forKey: "audio") ?? "aac") == "copy" { a += ["-c:a", "copy"] } else { a += ["-c:a", "aac", "-b:a", "128k"] }
        a += ["-movflags", "+faststart", "-f", container, "-progress", "pipe:1", "-nostats", output.path]
        return a
    }
}
