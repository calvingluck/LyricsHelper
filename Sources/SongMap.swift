import AVFoundation
import Cocoa
import SwiftUI

/// "Song Map" (Mashup Finder, DESIGN-mashup.md step 3): one song's bars, sections (from the
/// synced lyrics), lyric lines, loudness and suggested loops, drawn from its rebuild file
/// ("recipe", Mashup/recipes/<pid>.json) made by tools/songmap.py.
/// - Clicking the map plays the song in Music from that point.
/// - ▶ on a loop plays it on repeat from the song's file (AVAudioEngine, sample-exact), pausing
///   Music first. Copy-protected (.m4p) songs can't be analysed or looped.
/// - Choosing another loop while one plays queues it: the current loop goes on to its next good
///   transition point (Recipe.transitions) and the new one takes over there.
/// Lyric text is read from the song's own .lrc; the recipe holds only times.

// MARK: Recipe (written by tools/songmap.py)

struct Recipe: Decodable {
    struct Source: Decodable { let pid: String; let path: String; let artist: String; let name: String }
    struct Checks: Decodable { let tempoCheck: String?; let downbeatCheck: String? }
    struct Line: Decodable { let t: Double; let end: Double; let `repeat`: Bool; let group: Int?; let fromBar: Double?; let bar: Int? }
    struct Lyrics: Decodable { let path: String?; let timing: String?; let lines: [Line] }
    struct Section: Decodable { let name: String; let startBar: Int; let endBar: Int }
    struct Loop: Decodable, Identifiable {
        let tag: String; let startBar: Int; let bars: Int; let start: Double; let end: Double
        let seam: Double; let loudness: String; let lines: Int; let crossing: Int
        let repeatGroups: [Int]; let use: String; let section: String; let score: Double
        var id: String { tag }
    }
    struct Loudness: Decodable { let step: Double; let values: [Double] }
    let source: Source
    let duration: Double
    let bpm: Double?
    let meter: Int?
    let beatsPerBar: Int?
    let steadiness: Double?
    let key: String
    let camelot: String
    let keyConfidence: Double
    let checks: Checks
    let bars: [Double]
    let lyrics: Lyrics
    let sections: [Section]
    let loops: [Loop]
    let loudness: Loudness
    let made: String

    static var dir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LyricsHelper/Mashup/recipes")
    }
    static func load(pid: String) -> Recipe? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent(pid + ".json")) else { return nil }
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try? d.decode(Recipe.self, from: data)
    }

    func time(ofBar b: Int) -> Double { b < bars.count ? bars[b] : duration }

    /// Bars (counted from the loop's start) where another loop can take over: every 4th bar, unless
    /// a sung line crosses it (it may start a beat early or end a beat late, as in songmap.py), and
    /// always the loop's end, where it would jump anyway.
    func transitions(in loop: Loop) -> [Int] {
        let beat = (loop.end - loop.start) / Double(max(1, loop.bars * (beatsPerBar ?? 4)))
        return stride(from: 4, to: loop.bars, by: 4).filter { b in
            let t = time(ofBar: loop.startBar + b)
            return !lyrics.lines.contains { $0.t < t - beat && $0.end > t + beat }
        } + [loop.bars]
    }
}

// MARK: Model

@MainActor
final class SongMapModel: ObservableObject {
    @Published var pid = ""
    @Published var title = ""
    @Published var artist = ""
    @Published var songPath = ""
    @Published var recipe: Recipe?
    @Published var lineTexts: [String] = []      // aligned with recipe.lyrics.lines
    @Published var running = false
    @Published var progress = ""
    @Published var message = ""
    @Published var selected: String?             // loop tag
    @Published var looping: String?              // loop tag playing on repeat
    @Published var queued: String?               // loop tag that takes over at the next transition
    @Published var queuedAfterBar = 0            // ... after this bar of the song
    var analyze: () -> Void = {}
    var playInMusic: (Double) -> Void = { _ in }
    var pauseMusic: () -> Void = {}

    private let player = LoopPlayer()
    private var watch: Timer?

    var selectedLoop: Recipe.Loop? { recipe?.loops.first { $0.tag == selected } }

    func load() {
        recipe = Recipe.load(pid: pid)
        lineTexts = []
        guard let r = recipe, let p = r.lyrics.path, let text = try? String(contentsOfFile: p, encoding: .utf8) else { return }
        // The recipe keeps sung lines only (offset applied); match them to the .lrc by time.
        let parsed = LRC.parse(text)
        let sung = parsed.lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        lineTexts = r.lyrics.lines.map { ln in
            sung.min(by: { abs($0.time - parsed.offset - ln.t) < abs($1.time - parsed.offset - ln.t) })?.text ?? ""
        }
    }

    /// The ▶ / ■ button: stops the playing loop, un-queues a waiting one, else plays or queues.
    func toggleLoop(_ loop: Recipe.Loop) {
        if looping == loop.tag { stopLoop(); return }
        if queued == loop.tag { cancelQueued(); return }
        selected = loop.tag
        guard let voice = readLoop(loop) else { return }
        if looping != nil { queueLoop(loop, voice); return }
        pauseMusic()
        do {
            try player.start(voice)
            looping = loop.tag
        } catch {
            message = "Couldn't play the loop: \(error.localizedDescription)"
        }
    }

    /// A click on a loop's row: selects it and, while another loop plays, queues it.
    func choose(_ loop: Recipe.Loop) {
        selected = loop.tag
        guard looping != nil, queued != loop.tag else { return }
        if looping == loop.tag { cancelQueued() }       // back to the playing one: stay on it
        else if let voice = readLoop(loop) { queueLoop(loop, voice) }
    }

    private func readLoop(_ loop: Recipe.Loop) -> LoopPlayer.Voice? {
        do {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: songPath))
            let sr = file.processingFormat.sampleRate
            let start = AVAudioFramePosition(loop.start * sr)
            let count = AVAudioFrameCount(max(0, (loop.end - loop.start) * sr))
            guard count > 0, start + AVAudioFramePosition(count) <= file.length,
                  let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                message = "That loop runs past the end of the file."
                return nil
            }
            file.framePosition = start
            try file.read(into: buf, frameCount: count)
            guard buf.frameLength > 0 else { message = "That loop couldn't be read."; return nil }
            message = ""
            return .init(tag: loop.tag, buffer: buf)
        } catch {
            message = "Couldn't play the loop: \(error.localizedDescription)"
            return nil
        }
    }

    private func queueLoop(_ loop: Recipe.Loop, _ voice: LoopPlayer.Voice) {
        syncWithPlayer()        // a switch may have just happened
        guard let r = recipe, let cur = r.loops.first(where: { $0.tag == looping }) else { return }
        guard cur.tag != loop.tag else { return }
        let sr = voice.buffer.format.sampleRate
        let bars = r.transitions(in: cur)
        let points = bars.map { Int((r.time(ofBar: cur.startBar + $0) - cur.start) * sr) }
        guard let point = player.queue(voice, at: points, lead: Int(0.1 * sr)) else { return }
        queued = loop.tag
        queuedAfterBar = cur.startBar + (points.firstIndex(of: point).map { bars[$0] } ?? cur.bars)
        watch?.invalidate()
        let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWithPlayer() }
        }
        RunLoop.main.add(t, forMode: .common)
        watch = t
    }

    /// Notices that the queued loop has taken over.
    private func syncWithPlayer() {
        guard let q = queued, player.currentTag == q else { return }
        looping = q
        queued = nil
        watch?.invalidate(); watch = nil
        player.prune()
    }

    private func cancelQueued() {
        player.cancelQueued()
        syncWithPlayer()        // too late to cancel: it already took over
        queued = nil
        watch?.invalidate(); watch = nil
    }

    func stopLoop() {
        watch?.invalidate(); watch = nil
        player.stop()
        looping = nil
        queued = nil
    }
}

// MARK: Views

private enum MapColor {
    static func section(_ name: String) -> Color {
        if name.hasPrefix("Chorus") { return Color(red: 0.78, green: 0.31, blue: 0.55) }
        if name.hasPrefix("Verse") { return Color(red: 0.24, green: 0.43, blue: 0.67) }
        if name == "Break" { return Color(red: 0.27, green: 0.59, blue: 0.43) }
        return Color(white: 0.4)
    }
    static func use(_ u: String) -> Color {
        switch u {
        case "music bed": return .green
        case "vocal hook": return .pink
        case "not recommended": return .orange
        default: return .blue
        }
    }
}

struct SongMapView: View {
    @ObservedObject var model: SongMapModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let r = model.recipe {
                MapCanvas(recipe: r, selected: model.selected, play: model.playInMusic)
                    .frame(height: 250)
                Divider()
                loopTable(r)
                if let loop = model.selectedLoop { linesPanel(r, loop) }
            } else if model.running {
                ProgressView(model.progress.isEmpty ? "Analysing…" : model.progress)
            } else {
                Text("This song hasn't been analysed yet. Analysis takes about 5–10 seconds and stays on this Mac.")
                    .foregroundStyle(.secondary)
                Button("Analyse This Song") { model.analyze() }
            }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.orange) }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(minWidth: 900, minHeight: 600)
        .onDisappear { model.stopLoop() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title.isEmpty ? "No song" : model.title).font(.title2.bold())
                Text(model.artist).foregroundStyle(.secondary)
            }
            Spacer()
            if let r = model.recipe {
                HStack(spacing: 6) {
                    if let bpm = r.bpm { Chip(String(format: "%.1f BPM", bpm), .blue) }
                    if let b = r.beatsPerBar { Chip("\(b) beats per bar", .blue) }
                    if let s = r.steadiness {
                        Chip(String(format: "Steady ±%.1f%%", s), s > 2 ? .orange : .green)
                            .help(s > 2 ? "The tempo varies more than 2%: not offered as a music bed for mixing." : "Steady tempo.")
                    }
                    Chip("\(r.key) · \(r.camelot)", .purple)
                        .help(r.keyConfidence < 0.05 ? "Key uncertain: the second choice was nearly as likely." : "Key")
                    if r.checks.downbeatCheck?.hasPrefix("shifted") == true || r.checks.tempoCheck == "disagree" {
                        Chip("Listen to check beats", .orange)
                            .help("The classic cross-check disagreed with Beat This! (tempo: \(r.checks.tempoCheck ?? "?"), downbeats: \(r.checks.downbeatCheck ?? "?")). Beat This! was right in every ear test so far.")
                    }
                    timingChip(r)
                    Button { model.analyze() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Analyse again").disabled(model.running)
                }
            }
        }
    }

    @ViewBuilder private func timingChip(_ r: Recipe) -> some View {
        switch r.lyrics.timing {
        case nil: Chip("No synced lyrics", .orange).help("Sections and vocal checks need a .lrc file.")
        case "ok"?, "fixed"?: Chip("Lyrics timing checked ✓", .teal)
        case "off"?: Chip("Lyrics timing off", .orange).help("The timing check found the .lrc off, so sections and vocal checks may be wrong. Fix it in Timing Check Results, then analyse again.")
        default: Chip("Lyrics timing not checked", .gray)
        }
    }

    private func loopTable(_ r: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Loop suggestions").font(.headline)
                Text("▶ plays a loop on repeat · click another loop to switch at the next phrase · click the map to play the song from there in Music")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if r.loops.isEmpty {
                Text("No loops passed the seam check in this song.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(r.loops) { loop in loopRow(r, loop) }
                }
            }.frame(maxHeight: 220)
        }
    }

    private func loopRow(_ r: Recipe, _ loop: Recipe.Loop) -> some View {
        let secs = loop.end - loop.start
        let vocals: String = loop.lines == 0 ? "None"
            : loop.crossing > 0 ? "A line crosses the cut"
            : "\(loop.lines) line\(loop.lines == 1 ? "" : "s")\(loop.repeatGroups.isEmpty ? "" : " (repeated)")"
        return HStack(spacing: 10) {
            Button { model.toggleLoop(loop) } label: {
                Image(systemName: model.looping == loop.tag ? "stop.fill" : model.queued == loop.tag ? "clock.fill" : "play.fill")
                    .frame(width: 16)
            }.buttonStyle(.borderless)
                .help(model.looping == loop.tag ? "Stop" : model.queued == loop.tag ? "Don't switch to this loop" : "Play on repeat")
            Text(loop.tag).bold().foregroundStyle(MapColor.use(loop.use)).frame(width: 18)
            Text("Bars \(loop.startBar + 1)–\(loop.startBar + loop.bars)").frame(width: 100, alignment: .leading)
            Text("\(loop.bars) bars · \(Int(secs.rounded())) s").frame(width: 100, alignment: .leading)
            Text(loop.section).frame(width: 80, alignment: .leading)
            Text(vocals).foregroundStyle(loop.crossing > 0 ? .orange : loop.lines == 0 ? .green : .pink)
                .frame(width: 170, alignment: .leading)
            Text(String(format: "Seam %.2f", loop.seam)).foregroundStyle(loop.seam >= 0.8 ? .green : .primary)
                .frame(width: 80, alignment: .leading)
                .help("How much the bar after the loop sounds like its first bar (chords, rhythm, level): high = the jump back is smooth.")
            Text(loop.loudness).frame(width: 60, alignment: .leading)
            Chip(loop.use.capitalizedFirst, MapColor.use(loop.use))
            if model.queued == loop.tag {
                Text("Next, after bar \(model.queuedAfterBar)").font(.caption.bold()).foregroundStyle(Color.accentColor)
            }
            Spacer()
        }
        .padding(.vertical, 3).padding(.horizontal, 6)
        .background(model.selected == loop.tag ? Color.accentColor.opacity(0.18) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { model.choose(loop) }
    }

    private func linesPanel(_ r: Recipe, _ loop: Recipe.Loop) -> some View {
        let idx = r.lyrics.lines.indices.filter { r.lyrics.lines[$0].t < loop.end && r.lyrics.lines[$0].end > loop.start }
        return VStack(alignment: .leading, spacing: 3) {
            Text("Loop \(loop.tag): \(idx.isEmpty ? "no singing" : "lyric lines")").font(.headline)
            ForEach(idx, id: \.self) { i in
                let ln = r.lyrics.lines[i]
                HStack(spacing: 10) {
                    Text(mmss(ln.t)).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                    Text(i < model.lineTexts.count ? model.lineTexts[i] : "").foregroundStyle(ln.repeat ? .pink : .primary)
                    Text(barNote(ln)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func barNote(_ ln: Recipe.Line) -> String {
        guard let d = ln.fromBar else { return "" }
        if abs(d) < 0.15 { return "starts on the bar ✓" }
        return d < 0 ? String(format: "pick-up, %.2f s before the bar", -d) : String(format: "%.2f s after the bar", d)
    }
}

private func mmss(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

struct Chip: View {
    let text: String, color: Color
    init(_ text: String, _ color: Color) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.caption.bold()).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.15)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(color.opacity(0.7)))
    }
}

/// The lanes: sections, lyric lines, loudness, bars, loops; a click plays the song from there.
struct MapCanvas: View {
    let recipe: Recipe
    let selected: String?
    let play: (Double) -> Void
    private let labelWidth: CGFloat = 80

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width - labelWidth
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in draw(ctx, width: w) }
                VStack(alignment: .leading, spacing: 0) {
                    lane("Sections", 0); lane("Lyrics", 40); lane("Loudness", 80); lane("Bars", 150); lane("Loops", 200)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { p in
                guard p.x > labelWidth else { return }
                play(Double((p.x - labelWidth) / w) * recipe.duration)
            }
        }
    }

    private func lane(_ name: String, _ y: CGFloat) -> some View {
        Text(name).font(.caption.bold()).foregroundStyle(.secondary).position(x: 34, y: y + 14)
            .frame(width: 0, height: 0)
    }

    private func draw(_ ctx: GraphicsContext, width w: CGFloat) {
        let r = recipe
        func x(_ t: Double) -> CGFloat { labelWidth + CGFloat(t / max(r.duration, 1)) * w }
        // sections
        for s in r.sections {
            let a = x(r.time(ofBar: s.startBar)), b = x(r.time(ofBar: s.endBar))
            let rect = CGRect(x: a + 1, y: 2, width: max(1, b - a - 2), height: 26)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(MapColor.section(s.name)))
            if b - a > 40 {
                ctx.draw(Text(s.name).font(.caption.bold()).foregroundColor(.white), at: CGPoint(x: (a + b) / 2, y: 15))
            }
        }
        // lyric lines
        for ln in r.lyrics.lines {
            let rect = CGRect(x: x(ln.t), y: 44, width: max(2, x(ln.end) - x(ln.t) - 1), height: 20)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 3),
                     with: .color(ln.repeat ? Color(red: 1, green: 0.22, blue: 0.37) : Color(red: 0.24, green: 0.43, blue: 0.67)))
        }
        // loudness
        let mid: CGFloat = 112
        var path = Path()
        for (i, v) in r.loudness.values.enumerated() {
            let px = x(Double(i) * r.loudness.step), h = CGFloat(v) * 26
            path.move(to: CGPoint(x: px, y: mid - h)); path.addLine(to: CGPoint(x: px, y: mid + h))
        }
        ctx.stroke(path, with: .color(.gray.opacity(0.8)), lineWidth: 1)
        // bars: tick every bar, taller every 4, number every 16
        for (i, t) in r.bars.enumerated() {
            let px = x(t)
            let h: CGFloat = i % 16 == 0 ? 18 : i % 4 == 0 ? 10 : 4
            ctx.stroke(Path { p in p.move(to: CGPoint(x: px, y: 150)); p.addLine(to: CGPoint(x: px, y: 150 + h)) },
                       with: .color(i % 4 == 0 ? .secondary : .gray.opacity(0.4)), lineWidth: 1)
            if i % 16 == 0 {
                ctx.draw(Text("bar \(i + 1)").font(.system(size: 9)).foregroundColor(.secondary),
                         at: CGPoint(x: px + 2, y: 176), anchor: .leading)
            }
        }
        // time labels every 30 s
        var t = 0.0
        while t < r.duration {
            ctx.draw(Text(mmss(t).replacingOccurrences(of: ".0", with: "")).font(.system(size: 9)).foregroundColor(.secondary),
                     at: CGPoint(x: x(t), y: 190))
            t += 30
        }
        // loops
        for l in r.loops {
            let a = x(l.start), b = x(l.end)
            let rect = CGRect(x: a + 1, y: 204, width: max(4, b - a - 2), height: 24)
            let c = MapColor.use(l.use)
            ctx.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(c.opacity(l.tag == selected ? 0.55 : 0.25)))
            ctx.stroke(Path(roundedRect: rect, cornerRadius: 4), with: .color(c), lineWidth: l.tag == selected ? 2.5 : 1.2)
            ctx.draw(Text(l.tag).font(.caption.bold()).foregroundColor(.primary), at: CGPoint(x: (a + b) / 2, y: 216))
        }
    }
}

// MARK: Opening the window, running the analysis

extension AppDelegate {
    @objc func showSongMap() {
        guard !model.trackID.isEmpty else {
            alert("No song playing", "Play a song in Music, then open its Song Map.")
            return
        }
        let m = songMap
        if m.pid != model.trackID { m.stopLoop(); m.selected = nil; m.message = "" }
        m.pid = model.trackID
        m.title = model.title
        m.artist = model.artist
        m.songPath = currentSongPath
        m.load()
        m.analyze = { [weak self] in self?.runSongMap() }
        m.pauseMusic = { [weak self] in self?.pairs.stop(); self?.music.pause() }
        m.playInMusic = { [weak self, weak m] t in
            guard let self, let m else { return }
            m.stopLoop()
            if self.model.trackID == m.pid { _ = self.music.jump(to: t) }
            else if !self.music.play(persistentID: m.pid, at: t) { NSSound.beep() }
        }
        if songMapWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Song Map"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SongMapView(model: m))
            w.center()
            songMapWindow = w
        }
        if let w = songMapWindow { WorkWindows.show(w) }
        if m.recipe == nil && !m.running && !currentSongPath.lowercased().hasSuffix(".m4p") { runSongMap() }
        if currentSongPath.lowercased().hasSuffix(".m4p") {
            m.message = "This song is copy-protected (.m4p), so its file can't be analysed."
        }
    }

    func runSongMap() {
        let m = songMap
        guard !m.songPath.isEmpty, FileManager.default.fileExists(atPath: m.songPath) else {
            m.message = "The song's file wasn't found."; return
        }
        guard !m.songPath.lowercased().hasSuffix(".m4p") else {
            m.message = "This song is copy-protected (.m4p), so its file can't be analysed."; return
        }
        let py = Self.supportDir.appendingPathComponent("demucs-venv/bin/python")
        guard FileManager.default.isExecutableFile(atPath: py.path),
              let script = Bundle.main.url(forResource: "songmap", withExtension: "py") else {
            m.message = "The analysis tools aren't installed (see tools/requirements.txt)."; return
        }
        m.stopLoop()
        let p = Process()
        p.executableURL = py
        p.arguments = ["-I", script.path, m.pid, m.songPath, m.artist, m.title, "--force"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let names = ["beats": "Finding beats…", "key": "Finding the key…", "sections and loops": "Finding sections and loops…"]
        out.fileHandleForReading.readabilityHandler = { [weak m] h in
            let text = String(decoding: h.availableData, as: UTF8.self)
            guard let last = text.split(separator: "\n").last.map(String.init) else { return }
            DispatchQueue.main.async { m?.progress = names[last] ?? m?.progress ?? "" }
        }
        let pid = m.pid
        p.terminationHandler = { [weak m] proc in
            out.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let m, m.pid == pid else { return }
                m.running = false
                m.progress = ""
                m.load()
                if proc.terminationStatus != 0 { m.message = "The analysis failed. The song's file may not be readable." }
            }
        }
        do {
            try p.run()
            m.running = true
            m.message = ""
            m.progress = "Starting…"
        } catch {
            m.message = "Couldn't start the analysis: \(error.localizedDescription)"
        }
    }
}
