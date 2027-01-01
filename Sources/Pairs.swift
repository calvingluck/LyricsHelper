import AVFoundation
import Cocoa
import SwiftUI

/// "Mashup Finder" (DESIGN-mashup.md step 4): songs that go with the current one, found by
/// tools/pairs.py from the library's recipes and lyric topics. Pairs that fail a train-wreck check
/// are shown in red with the reason; the user's answers ("Clashes, hide it" / "Sounds fine") go to
/// pair-review.json and will tune the limits. ▶ plays a rough preview (PairMixer) on repeat.

struct Pair: Decodable, Identifiable, Equatable {
    struct Part: Decodable, Equatable { let label: String; let startBar, bars: Int; let start, end: Double; let singing: String? }
    let pid, name, artist, path: String
    let bpm: Double
    let key, camelot: String
    let loops, hooks: Int
    let timing: String?
    let topic: Int?
    let shared: [String]
    let fit: Int
    let speed, factor: Double
    let shift: Int
    let keyFit: Double
    let drift: Double?
    let reasons: [String]
    let one: Int
    let bed, vox: Part
    let mix: PairMixer.Mix
    var id: String { pid }
}

struct PairResult: Decodable {
    struct Song: Decodable {
        let pid, name, artist, path: String
        let bpm: Double?
        let key, camelot: String
        let steadiness: Double?
        let synced: Bool
        let words: [String]
        let beds, voxes: Int
    }
    let song: Song
    let role: String
    let analysed, passed, failed: Int
    let pairs: [Pair]
}

/// One answer, kept with what the checks had measured, so the limits can be tuned later.
struct PairReview: Codable {
    var answer: String              // "clash" or "fine"
    var reasons: [String]
    var keyFit: Double, drift: Double?, speed: Double, shift: Int, date: String
}

struct ScanState: Decodable {
    let pid: Int32, total: Int, done: Int, failed: Int
    let waiting: String?, finished: String?
    var running: Bool { finished == nil && kill(pid, 0) == 0 }
    static var dir: URL { Topics.support.appendingPathComponent("Mashup") }
    static func load() -> ScanState? {
        (try? Data(contentsOf: dir.appendingPathComponent("scan.json"))).flatMap { try? JSONDecoder().decode(ScanState.self, from: $0) }
    }
}

@MainActor
final class PairsModel: ObservableObject {
    enum Role: String, CaseIterable { case music, vocals }
    enum Sort: String, CaseIterable { case fit = "Fit", speed = "Speed change", key = "Key", topic = "Topic" }

    @Published var pid = ""
    @Published var title = ""
    @Published var artist = ""
    @Published var path = ""
    @Published var role = Role.music
    @Published var result: PairResult?
    @Published var running = false
    @Published var message = ""
    @Published var selected: String?
    @Published var playing: PairMixer.Part?
    @Published var rendering = false
    @Published var reviews: [String: PairReview] = [:]
    @Published var scan: ScanState?
    // filters
    @Published var maxSpeed = 6.0
    @Published var maxShift = 2
    @Published var vocalFree = false
    @Published var halfDouble = true
    @Published var showFailed = true
    @Published var showHidden = false
    @Published var sort = Sort.fit

    var playInMusic: (String, Double) -> Void = { _, _ in }
    var pauseMusic: () -> Void = {}
    var startScan: () -> Void = {}
    private let player = LoopPlayer()
    private var job = 0         // only the newest search or rendering may report back
    private var timer: Timer?

    private static var reviewURL: URL { Topics.support.appendingPathComponent("pair-review.json") }

    var current: Pair? { result?.pairs.first { $0.pid == selected } }

    /// Reviews belong to the pair in this direction: music song | singing song.
    func reviewKey(_ p: Pair) -> String { role == .music ? "\(pid)|\(p.pid)" : "\(p.pid)|\(pid)" }
    func answer(_ p: Pair) -> String? { reviews[reviewKey(p)]?.answer }

    var visible: [Pair] {
        guard let r = result else { return [] }
        let rows = r.pairs.filter { p in
            let a = answer(p)
            if a == "clash" { return showHidden }
            if !p.reasons.isEmpty && a != "fine" && !showFailed { return false }
            return abs(p.speed) <= maxSpeed && abs(p.shift) <= maxShift
                && (halfDouble || p.factor == 1) && (!vocalFree || p.bed.singing == "none")
        }
        func bad(_ p: Pair) -> Int { p.reasons.isEmpty || answer(p) == "fine" ? 0 : 1 }
        return rows.sorted { a, b in
            if bad(a) != bad(b) { return bad(a) < bad(b) }
            switch sort {
            case .fit: return a.fit > b.fit
            case .speed: return abs(a.speed) < abs(b.speed)
            case .key: return a.keyFit > b.keyFit
            case .topic: return (a.topic ?? -1) > (b.topic ?? -1)
            }
        }
    }
    var hiddenCount: Int { result?.pairs.filter { answer($0) == "clash" }.count ?? 0 }

    func open() {
        reviews = (try? Data(contentsOf: Self.reviewURL)).flatMap { try? JSONDecoder().decode([String: PairReview].self, from: $0) } ?? [:]
        scan = ScanState.load()
        timer?.invalidate()
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan = ScanState.load() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func closed() {
        stop()
        timer?.invalidate(); timer = nil
    }

    func review(_ p: Pair, _ answer: String?) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        var next = reviews
        next[reviewKey(p)] = answer.map {
            PairReview(answer: $0, reasons: p.reasons, keyFit: p.keyFit, drift: p.drift, speed: p.speed, shift: p.shift,
                       date: f.string(from: Date()))
        }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try e.encode(next).write(to: Self.reviewURL, options: .atomic)
            reviews = next
            if answer == "clash" { stop() }
        } catch { message = "Your answer couldn't be saved: \(error.localizedDescription)" }
    }

    // MARK: Search

    func search() {
        stop()
        selected = nil
        result = nil
        message = ""
        job += 1
        let mine = job
        guard !path.lowercased().hasSuffix(".m4p") else {
            running = false
            message = "This song is copy-protected (.m4p), so its file can't be analysed or mixed."
            return
        }
        let py = Topics.support.appendingPathComponent("demucs-venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: py.path),
              let script = Bundle.main.url(forResource: "pairs", withExtension: "py") else {
            running = false
            message = "The analysis tools aren't installed (see tools/requirements.txt)."
            return
        }
        running = true
        let args = ["-I", script.path, pid, "--role", role.rawValue, "--song", path, artist, title]
        Task.detached {
            let p = Process()
            p.executableURL = py
            p.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var data = Data()
            if (try? p.run()) != nil {
                data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
            }
            let d = JSONDecoder()
            d.keyDecodingStrategy = .convertFromSnakeCase
            let r = try? d.decode(PairResult.self, from: data)
            await MainActor.run {
                guard mine == self.job else { return }
                self.running = false
                self.result = r
                if let r {
                    if self.role == .vocals && r.song.voxes == 0 {
                        self.message = "This song has no synced lyrics with a verse or chorus of 4 bars or more, so there is no singing to place."
                    } else if self.role == .music && r.song.beds == 0 {
                        self.message = "No loop in this song passed the seam check, so it can't give the music."
                    }
                } else { self.message = "The search failed. The song's file may not be readable." }
            }
        }
    }

    // MARK: Preview

    func play(_ p: Pair, _ part: PairMixer.Part) {
        if playing == part, selected == p.pid { stop(); return }
        stop()
        selected = p.pid
        job += 1
        let mine = job
        let bed = URL(fileURLWithPath: role == .music ? path : p.path)
        let vox = URL(fileURLWithPath: role == .music ? p.path : path)
        rendering = true
        message = ""
        pauseMusic()
        Task.detached {
            let r = Result { try PairMixer.render(bed: bed, vox: vox, mix: p.mix, part: part) }
            await MainActor.run {
                guard mine == self.job else { return }
                self.rendering = false
                do {
                    try self.player.start(.init(tag: p.pid, buffer: r.get()))
                    self.playing = part
                } catch { self.message = "Couldn't play the preview: \(error.localizedDescription)" }
            }
        }
    }

    func stop() {
        if rendering { job += 1; rendering = false }
        if playing != nil { player.stop() }
        playing = nil
    }
}

// MARK: Views

struct PairsView: View {
    @ObservedObject var model: PairsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            filters
            Divider()
            if model.running {
                HStack { ProgressView().controlSize(.small); Text("Looking for pairs… (a song that isn't analysed yet takes about 10 seconds longer)") }
            }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.orange) }
            if model.result != nil { table }
            if let p = model.current { detail(p) }
            Spacer(minLength: 0)
            scanLine
        }
        .padding(16)
        .frame(minWidth: 1040, minHeight: 640)
        .onDisappear { model.closed() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Pairs for “\(model.title)”").font(.title2.bold()).lineLimit(1)
                Text(model.artist).foregroundStyle(.secondary)
            }
            Spacer()
            if let s = model.result?.song {
                if let bpm = s.bpm { Chip(String(format: "%.1f BPM", bpm), .blue) }
                Chip("\(s.key) · \(s.camelot)", .purple)
                if let st = s.steadiness, st > 2 { Chip(String(format: "Tempo wanders ±%.1f%%", st), .orange) }
                if !s.words.isEmpty { Chip(s.words.joined(separator: " · "), .purple).help("This song's most telling lyric words") }
            }
        }
    }

    private var filters: some View {
        HStack(spacing: 14) {
            Picker("", selection: Binding(get: { model.role }, set: { model.role = $0; model.search() })) {
                Text("This song's music + their singing").tag(PairsModel.Role.music)
                Text("This song's singing + their music").tag(PairsModel.Role.vocals)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 440)
            Picker("Speed", selection: $model.maxSpeed) {
                ForEach([2.0, 4, 6, 8, 10], id: \.self) { Text("≤ \(Int($0))%").tag($0) }
            }.frame(width: 120).help("How much faster or slower the singing may be played")
            Picker("Key shift", selection: $model.maxShift) {
                Text("none").tag(0); Text("±1").tag(1); Text("±2").tag(2)
            }.frame(width: 130).help("How many semitones the singing may be moved")
            Picker("Sort", selection: $model.sort) { ForEach(PairsModel.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.frame(width: 160)
            Menu("Show") {
                Toggle("Half and double time", isOn: $model.halfDouble)
                Toggle("Only loops without singing", isOn: $model.vocalFree)
                Toggle("Failed pairs (red)", isOn: $model.showFailed)
                Toggle("Hidden pairs (\(model.hiddenCount))", isOn: $model.showHidden)
            }.frame(width: 80)
        }
    }

    private enum W { static let bpm: CGFloat = 60, speed: CGFloat = 100, key: CGFloat = 150, topic: CGFloat = 120, words: CGFloat = 170, fit: CGFloat = 54 }

    private var table: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text("Song").frame(maxWidth: .infinity, alignment: .leading)
                Text("BPM").frame(width: W.bpm, alignment: .leading)
                Text("Speed change").frame(width: W.speed, alignment: .leading)
                Text("Key").frame(width: W.key, alignment: .leading)
                Text("Topic match").frame(width: W.topic, alignment: .leading)
                Text("Shared words").frame(width: W.words, alignment: .leading)
                Text("Fit").frame(width: W.fit)
            }.font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal, 6)
            let rows = model.visible
            if rows.isEmpty && !model.running {
                Text("No pairs with these settings. Allow a bigger speed change, try the other direction, or let more of the library be analysed.")
                    .foregroundStyle(.secondary).padding(6)
            }
            ScrollView { LazyVStack(spacing: 2) { ForEach(rows) { row($0) } } }
        }
    }

    private func color(_ p: Pair) -> Color {
        if model.answer(p) == "fine" && !p.reasons.isEmpty { return .orange }
        return p.reasons.isEmpty ? (p.fit >= 70 ? .green : .yellow) : .red
    }

    private func row(_ p: Pair) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).bold().lineLimit(1)
                HStack(spacing: 6) {
                    Text(p.artist).foregroundStyle(.secondary).lineLimit(1)
                    if model.answer(p) == "clash" { Text("hidden").foregroundStyle(.secondary) }
                    else if !p.reasons.isEmpty {
                        Text(model.answer(p) == "fine" ? "passed by ear" : p.reasons.joined(separator: " · ")).foregroundStyle(color(p)).lineLimit(1)
                    }
                }.font(.caption)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(String(format: "%.1f", p.bpm)).frame(width: W.bpm, alignment: .leading)
            Text((p.factor == 2 ? "½× " : p.factor == 0.5 ? "2× " : "") + String(format: "%+.1f%%", p.speed))
                .foregroundStyle(abs(p.speed) <= 3 ? .green : .orange).frame(width: W.speed, alignment: .leading)
                .help(p.factor == 1 ? "Speed change of the singing" : "The singing song counts at \(p.factor == 2 ? "half" : "double") the music's tempo; then this speed change")
            Text("\(p.camelot) · " + (p.reasons.contains("key clash") ? "clash" : p.shift == 0 ? "fits as it is" : String(format: "fits at %+d", p.shift)))
                .foregroundStyle(p.reasons.contains("key clash") ? .red : p.shift == 0 ? .green : .orange)
                .frame(width: W.key, alignment: .leading)
                .help(String(format: "Agreement of the notes sounding in both passages: %.2f (0.40 or more passes). Semitones are how far the singing is moved.", p.keyFit))
            HStack(spacing: 6) {
                if let t = p.topic {
                    ProgressView(value: Double(t), total: 100).tint(.purple).frame(width: 70)
                    Text("\(t)").font(.caption).foregroundStyle(.secondary)
                } else { Text("no lyrics").font(.caption).foregroundStyle(.secondary) }
            }.frame(width: W.topic, alignment: .leading).help("Closer in topic than this percentage of song pairs in your library")
            Text(p.shared.joined(separator: ", ")).foregroundStyle(.purple).lineLimit(1).frame(width: W.words, alignment: .leading)
            Text("\(p.fit)").bold().foregroundStyle(color(p)).frame(width: W.fit, height: 24)
                .background(RoundedRectangle(cornerRadius: 6).fill(color(p).opacity(0.15)))
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        .background(model.selected == p.pid ? Color.accentColor.opacity(0.18) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { if model.selected != p.pid { model.stop() }; model.selected = p.pid }
    }

    private func detail(_ p: Pair) -> some View {
        let music = model.role == .music ? model.title : p.name, singer = model.role == .music ? p.name : model.title
        let bedPID = model.role == .music ? model.pid : p.pid, voxPID = model.role == .music ? p.pid : model.pid
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("“\(singer)” over “\(music)”").font(.headline).lineLimit(1)
            Text("\(singer): \(p.vox.label), bars \(p.vox.startBar + 1)–\(p.vox.startBar + p.vox.bars)  ·  "
                 + "\(music): \(p.bed.label), bars \(p.bed.startBar + 1)–\(p.bed.startBar + p.bed.bars)"
                 + (p.bed.singing == "none" ? " (no singing)" : p.bed.singing == "yes" ? " (has singing)" : " (no synced lyrics: may have singing)")
                 + (p.drift.map { String(format: "  ·  beats within %.0f ms", $0) } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
            if p.timing == "off" || p.timing == "unclear" {
                Text("The singing song's lyric timing is \(p.timing!), so the passage may start in the wrong place.").font(.caption).foregroundStyle(.orange)
            }
            if p.one != 0 {
                Text("The drums line up better if the singing starts \(p.one) beat\(p.one == 1 ? "" : "s") later: listen for the ONE.")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                playButton(p, .both, "Together")
                playButton(p, .music, "Music only")
                playButton(p, .singing, "Singing only")
                if model.rendering { ProgressView().controlSize(.small) }
                Button("Music Song in Music") { model.stop(); model.playInMusic(bedPID, p.bed.start) }
                Button("Singing Song in Music") { model.stop(); model.playInMusic(voxPID, p.vox.start) }
                Spacer()
                if let a = model.answer(p) {
                    Text(a == "fine" ? "You said: sounds fine" : "You said: clashes").foregroundStyle(.secondary)
                    Button("Undo") { model.review(p, nil) }
                } else {
                    Button("Clashes, Hide It") { model.review(p, "clash") }
                    Button("Sounds Fine") { model.review(p, "fine") }
                }
            }
            Text("Rough preview with both full recordings, singing and instruments included. Judge the beats (one drummer or two?) and the notes (sour or not?), not how crowded it is.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func playButton(_ p: Pair, _ part: PairMixer.Part, _ name: String) -> some View {
        Button { model.play(p, part) } label: { Label(name, systemImage: model.playing == part ? "stop.fill" : "play.fill") }
    }

    private var scanLine: some View {
        HStack(spacing: 10) {
            if let r = model.result {
                Text("\(r.analysed) songs analysed · \(r.passed) pairs pass, \(r.failed) fail").foregroundStyle(.secondary)
            }
            Spacer()
            if let s = model.scan, s.running {
                Text("Analysing the library: \(s.done) of \(s.total)" + (s.waiting.map { " (waiting: \($0))" } ?? "")).foregroundStyle(.secondary)
                Button("Stop") {
                    FileManager.default.createFile(atPath: ScanState.dir.appendingPathComponent("scan.stop").path, contents: nil)
                }
            } else {
                Button("Analyse Library") { model.startScan() }
                    .help("Analyses new and changed songs in the background (2–3 seconds a song) and their lyric topics")
            }
            Button("Search Again") { model.search() }.disabled(model.running || model.pid.isEmpty)
        }.font(.caption)
    }
}

extension PairsView {
    /// Searches for real and draws the window, off screen, with the best pair selected (for checking).
    static func snapshot(pid: String, path: String, artist: String, title: String, out: URL, role: PairsModel.Role = .music) {
        let m = PairsModel()
        m.role = role
        m.pid = pid; m.path = path; m.artist = artist; m.title = title
        m.open()
        m.search()
        let w = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 1180, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        let v = NSHostingView(rootView: PairsView(model: m).background(Color(nsColor: .windowBackgroundColor)))
        w.appearance = NSAppearance(named: .darkAqua)
        w.contentView = v
        let end = Date().addingTimeInterval(60)
        while m.running && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        m.selected = m.visible.first?.pid
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        v.layoutSubtreeIfNeeded()
        print("rows:", m.visible.count, "message:", m.message)
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: out)
        }
    }
}

// MARK: Opening the window, analysing the library

extension AppDelegate {
    @objc func showPairs() {
        guard !model.trackID.isEmpty else {
            alert("No song playing", "Play a song in Music, then open Mashup Finder to see what goes with it.")
            return
        }
        let m = pairs
        m.pauseMusic = { [weak self] in self?.songMap.stopLoop(); self?.music.pause() }
        m.playInMusic = { [weak self] pid, t in if self?.music.play(persistentID: pid, at: t) != true { NSSound.beep() } }
        m.startScan = { [weak self] in self?.startMashupScan() }
        let changed = m.pid != model.trackID
        m.pid = model.trackID
        m.title = model.title
        m.artist = model.artist
        m.path = currentSongPath
        m.open()
        if pairsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Mashup Finder"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: PairsView(model: m))
            w.center()
            pairsWindow = w
        }
        if let w = pairsWindow { WorkWindows.show(w) }
        if changed || (m.result == nil && !m.running) { m.search() }
    }

    /// The library scan (tools/mashup_scan.py) and the lyric topics, both resumable and detached:
    /// they go on if the helper quits.
    func startMashupScan() {
        guard let script = Bundle.main.url(forResource: "mashup_scan", withExtension: "py"),
              let list = Bundle.main.url(forResource: "library", withExtension: "js"), let me = Bundle.main.executableURL else { NSSound.beep(); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        // the song list is refreshed only when Music is open (asking it would launch it)
        p.arguments = ["-c", """
            pgrep -xq Music && osascript -l JavaScript "$1" "$2/library.json"
            nice -n 10 "$3" --topics
            exec nice -n 10 caffeinate -i "$2/demucs-venv/bin/python" -I "$4"
            """, "scan", list.path, Topics.support.path, me.path, script.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); pairs.message = "Starting: the song list and lyric topics first (about a minute)…" }
        catch { alert("Couldn't start the analysis", error.localizedDescription) }
    }
}
