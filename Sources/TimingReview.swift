import Cocoa
import SwiftUI

/// "Timing Check Results": the background worker's timing check (report only) of existing
/// .lrc files, listed for the user to act on. Only songs found off (≥ 0.4 s) or unclear are
/// shown, worst first. Nothing changes without a click:
/// - Accept shifts (and, if start and end disagree, stretches) the file through LRCShifter,
///   like an automatic sync: the original is kept and Undo restores it exactly.
/// - Ignore hides the row for good. Choices are kept in timing-review.json (the worker's
///   status.json is only read, never written, so the two can't overwrite each other).

struct TimingCheck: Identifiable {
    enum State { case pending, accepted, ignored, stale, failed }
    var id: String { pid }
    let pid: String
    let artist: String, name: String
    let lrc: URL, song: String
    let start: Double?, end: Double?           // heard − lyrics (s): positive = lyrics too early
    let startLRC: Double?, endLRC: Double?     // where in the .lrc each was measured
    let checked: Date?
    let verdict: String                        // off / unclear
    var state = State.pending
    var message = ""
    // From the re-check (tools/recheck.py), when there is one:
    var middle: Double? = nil, middleLRC: Double? = nil
    var rechecked = false
    var recheckVerdict = ""                    // off (constant) / off (drifts) / other version / unclear
    var lrcLast = 0.0, duration = 0.0, placed = 0.0
    var retimeFile: URL? = nil                 // re-timed lyrics ready to apply
    var retimeSHA = ""                         // …made from the .lrc with this sha256
    var live = false
    var startText = "", middleText = "", endText = ""   // the lyric line each reading was taken on

    enum Group: Int, CaseIterable { case shift, retime, listen, unclear }
    var group: Group {
        if verdict == "unclear" { return .unclear }
        if shiftOK { return .shift }
        return retimeFile != nil ? .retime : .listen
    }

    /// Why a plain Shift isn't offered (empty when it is).
    var crammed = ""                           // set when the file's lines are squeezed into a few seconds
    var listenReason: String {
        if !crammed.isEmpty { return crammed }
        if recheckVerdict == "other version" {
            return "Lyrics run to \(SuggestView.clock(lrcLast)) but this recording is \(SuggestView.clock(duration)): timed to a longer version."
        }
        if live { return "Live recording: the timing varies through the song." }
        if recheckVerdict == "off (drifts)" { return "The timing varies through the song (start, middle and end disagree)." }
        if start == nil || end == nil { return "Only one end of the song could be measured." }
        return ""
    }
    var shiftOK: Bool { listenReason.isEmpty && mapping != nil }

    /// The fix "Accept All Recommendations" applies when both are offered: Shift for a constant
    /// offset (keeps every line's spacing, including lines the check couldn't hear), Re-time when
    /// the timing drifts (a two-point stretch can't follow a song whose timing varies).
    enum Fix { case shift, retime }
    var recommended: Fix? {
        guard verdict == "off" else { return nil }
        if retimeFile != nil && (!shiftOK || drifts) { return .retime }
        if shiftOK { return .shift }
        return nil
    }

    /// One reading to explain in words: the middle if there is one, else the start or end.
    var example: (Double, Double, String)? {
        for (t, v, text) in [(middleLRC, middle, middleText), (startLRC, start, startText), (endLRC, end, endText)] {
            if let t, let v, !text.isEmpty { return (t, v, text) }
        }
        return nil
    }

    var worst: Double { [start, end].compactMap { $0.map(abs) }.max() ?? 0 }
    /// Start and end disagree: drift (another version or speed) rather than a constant offset.
    var drifts: Bool {
        guard let s = start, let e = end else { return false }
        return abs(e - s) >= 0.5
    }
    /// The mapping the check implies (same as an automatic sync).
    var mapping: (LRCShifter.Mapping, String)? {
        guard let s = start, let a0 = startLRC else {
            guard let e = end, let a1 = endLRC else { return nil }
            var m = LRCShifter.Mapping()
            m.shift = a1 - (a1 + e)
            return (m, String(format: "Lyrics moved %+.1f s", e))
        }
        var m = LRCShifter.Mapping()
        var detail = String(format: "Lyrics moved %+.1f s", s)
        if let e = end, let a1 = endLRC, a1 - a0 > 30 {
            let scale = ((a1 + e) - (a0 + s)) / (a1 - a0)
            if (0.9...1.1).contains(scale) {
                m.scale = scale
                if abs(scale - 1) > 0.0005 { detail += String(format: ", stretched %.2f%%", (scale - 1) * 100) }
            }
        }
        m.shift = m.scale * a0 - (a0 + s)
        return (m, detail)
    }
}

@MainActor
final class TimingReviewModel: ObservableObject {
    @Published var items: [TimingCheck] = []
    @Published var group = TimingCheck.Group.shift
    @Published var search = ""
    @Published var summary = ""
    var play: (TimingCheck, Double) -> Void = { _, _ in }
    var accept: (String) -> Void = { _ in }
    var undo: (String) -> Void = { _ in }
    var retime: (String) -> Void = { _ in }
    var ignore: (String) -> Void = { _ in }
    var refresh: () -> Void = {}
    var acceptAll: () -> Void = {}
    @Published var bulkMessage = ""

    /// Rows in the current tab that "Accept All Recommendations" would change.
    var acceptable: [TimingCheck] {
        guard search.isEmpty, group == .shift || group == .retime else { return [] }
        return items.filter { $0.group == group && $0.state == .pending && $0.recommended != nil }
    }

    /// With a search, every group is searched (so a song can't hide in another tab).
    var shown: [TimingCheck] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return items.filter { c in
            guard c.state != .ignored else { return false }
            if q.isEmpty { return c.group == group }
            return c.name.localizedCaseInsensitiveContains(q) || c.artist.localizedCaseInsensitiveContains(q)
        }
    }
    func count(_ g: TimingCheck.Group) -> Int { items.filter { $0.group == g && $0.state != .ignored }.count }
}

struct TimingReviewView: View {
    @ObservedObject var model: TimingReviewModel

    static func secs(_ v: Double?) -> String {
        guard let v else { return "—" }
        return String(format: "%+.1f s", v)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("", selection: $model.group) {
                    Text("One shift fixes it (\(model.count(.shift)))").tag(TimingCheck.Group.shift)
                    Text("Re-time (\(model.count(.retime)))").tag(TimingCheck.Group.retime)
                    Text("Listen first (\(model.count(.listen)))").tag(TimingCheck.Group.listen)
                    Text("Unclear (\(model.count(.unclear)))").tag(TimingCheck.Group.unclear)
                }
                .pickerStyle(.segmented).labelsHidden().disabled(!model.search.isEmpty)
                TextField("Search song or artist", text: $model.search)
                    .textFieldStyle(.roundedBorder).frame(width: 180)
                Spacer()
                Button("Refresh") { model.refresh() }.help("Read the latest results from the background worker")
            }
            if model.search.isEmpty && (model.group == .shift || model.group == .retime) {
                HStack {
                    Button("Accept All Recommendations (\(model.acceptable.count))") { model.acceptAll() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.acceptable.isEmpty)
                        .help("Applies the highlighted fix on every song still waiting in this tab: Shift for a constant offset, Re-time when the timing drifts. Each file as it was is kept; Undo on a row restores it exactly.")
                    if !model.bulkMessage.isEmpty {
                        Text(model.bulkMessage).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            Text(model.summary).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.group == .unclear && model.search.isEmpty
                 ? "Unclear: the check couldn't match these lyrics to what it heard (instrumental passages, very different words, or another song). ▶ plays the song so you can judge; nothing else can be done automatically."
                 : "Each reading is taken on one lyric line (shown under the song). ▶ plays from just before that line is actually SUNG, so before a fix the lyrics window shows a different line there: that mismatch is the error. Shift or Re-time, then ▶ again: the line should now appear as it is sung. Undo if it isn't better.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.shown.isEmpty {
                Text(model.items.isEmpty ? "No timing check results yet: the background worker checks lyrics after it finishes aligning."
                                         : "Nothing to review here.")
                    .padding(.vertical, 20)
                Spacer()
            } else {
                List(model.shown) { c in row(c) }
            }
        }
        .padding(14)
        .frame(minWidth: 980, minHeight: 460)
    }

    @ViewBuilder func row(_ c: TimingCheck) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.name).bold().lineLimit(1)
                Text(c.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let (t, v, text) = c.example {
                    Text("“\(text)” is sung at \(SuggestView.clock(t + v)); the lyrics show it at \(SuggestView.clock(t))")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        .help("\(text)\n\(String(format: "%.1f s", abs(v))) \(v < 0 ? "too late" : "too early") here")
                }
            }
            .frame(width: 260, alignment: .leading)
            if c.verdict == "off" {
                offset("Start", c.start, at: c.startLRC, c)
                if c.rechecked { offset("Middle", c.middle, at: c.middleLRC, c) }
                offset("End", c.end, at: c.endLRC, c)
                VStack(alignment: .leading, spacing: 2) {
                    if !c.listenReason.isEmpty {
                        Text(!c.crammed.isEmpty ? "Broken file" : c.recheckVerdict == "other version" ? "Other version" : c.live ? "Live" : "Listen first")
                            .foregroundStyle(.orange)
                            .help(c.listenReason)
                        Text(c.retimeFile != nil ? "re-time fits it" : "no single shift fits").font(.caption2).foregroundStyle(.secondary)
                            .help(c.listenReason)
                    } else if c.drifts {
                        Text("Drifts").foregroundStyle(.orange)
                            .help("Start and end disagree. Often the lyrics were timed to another version (radio edit, remaster, live); then no single fix is right. ▶ both spots to judge.")
                        Text("may be another version").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("Constant offset")
                        Text("one shift fixes it").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 130, alignment: .leading)
            } else {
                Button("▶") { model.play(c, 0) }.help("Play the song")
            }
            Spacer()
            switch c.state {
            case .pending:
                if c.retimeFile != nil {
                    fixButton("Re-time", recommended: c.recommended == .retime) { model.retime(c.id) }
                        .help("Re-time to this recording: the same words, each line placed where it was heard (\(Int(c.placed * 100))% of lines heard). Undo restores the file exactly.")
                }
                if c.verdict == "off" && c.shiftOK {
                    fixButton(c.drifts ? "Shift & Stretch" : "Shift", recommended: c.recommended == .shift) { model.accept(c.id) }
                        .help(c.mapping?.1 ?? "")
                } else if c.verdict == "off" && c.retimeFile == nil {
                    Text("Listen first").foregroundStyle(.secondary)
                        .help(c.listenReason + (c.rechecked ? " Too few lines were heard to re-time it automatically." : " Not re-checked yet."))
                }
                Button("Ignore") { model.ignore(c.id) }
            case .accepted:
                Text("✓ \(c.message)").foregroundStyle(.green).lineLimit(1)
                Button("Undo") { model.undo(c.id) }
            case .stale:
                Text("Changed since the check").foregroundStyle(.secondary)
                    .help("This lyrics file was edited or re-timed after it was checked, so the result no longer applies.")
                Button("Ignore") { model.ignore(c.id) }
            case .failed:
                Text(c.message).foregroundStyle(.red).lineLimit(2)
                Button("Ignore") { model.ignore(c.id) }
            case .ignored:
                EmptyView()
            }
        }
        .padding(.vertical, 3)
    }

    /// The recommended fix is drawn prominent (what Accept All applies) when a row offers two.
    @ViewBuilder func fixButton(_ title: String, recommended: Bool, action: @escaping () -> Void) -> some View {
        if recommended {
            Button(title, action: action).buttonStyle(.borderedProminent)
        } else {
            Button(title, action: action)
        }
    }

    @ViewBuilder func offset(_ label: String, _ v: Double?, at t: Double?, _ c: TimingCheck) -> some View {
        HStack(spacing: 4) {
            VStack(alignment: .trailing, spacing: 1) {
                Text(Self.secs(v)).monospacedDigit()
                    .foregroundStyle(v.map { abs($0) >= 0.4 } ?? false ? .primary : .secondary)
                Text(label).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 58, alignment: .trailing)
            if let t, let v {
                let text = label == "Start" ? c.startText : label == "Middle" ? c.middleText : c.endText
                Button("▶") { model.play(c, t + v) }
                    .help("Plays from just before “\(text)” is sung (\(SuggestView.clock(t + v))). The lyrics currently show that line at \(SuggestView.clock(t)).")
            }
        }
    }
}

extension AppDelegate {
    static var reviewFile: URL { supportDir.appendingPathComponent("timing-review.json") }

    /// The user's choices: pid → "accepted" / "ignored".
    func reviewChoices() -> [String: String] {
        guard let d = try? Data(contentsOf: Self.reviewFile),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return [:] }
        return j
    }
    func saveReviewChoice(_ pid: String, _ choice: String?) {
        var j = reviewChoices()
        j[pid] = choice
        if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: Self.reviewFile, options: .atomic)
        }
    }

    /// Live recordings (album folder or title): the timing of a studio .lrc varies through them.
    nonisolated static let liveHint = try! NSRegularExpression(
        pattern: #"\blive\b|unplugged|in concert|\bconcert\b|\btour\b|budokan|alive at|depeche mode 101|\bsessions?\b"#,
        options: [.caseInsensitive])
    nonisolated static func looksLive(song: String, name: String) -> Bool {
        let s = URL(fileURLWithPath: song).deletingLastPathComponent().lastPathComponent + " " + name
        return liveHint.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }

    /// Timing-check results from the worker's status.json, overlaid with the re-check
    /// (recheck.json: whole-song alignment) where there is one.
    nonisolated static func loadTimingChecks(status: URL, choices: [String: String]) -> [TimingCheck] {
        guard let d = try? Data(contentsOf: status),
              let all = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return [] }
        let rechecks = (try? Data(contentsOf: status.deletingLastPathComponent().appendingPathComponent("recheck.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: Any]] } ?? [:]
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        var out: [TimingCheck] = []
        for (pid, e) in all where e["method"] as? String == "check" && e["state"] as? String == "checked" {
            guard var verdict = e["verdict"] as? String, verdict != "ok", let lrc = e["lrc"] as? String else { continue }
            var start = e["start"] as? Double, end = e["end"] as? Double
            var startLRC = e["start_lrc"] as? Double, endLRC = e["end_lrc"] as? Double
            var checked = (e["date"] as? String).flatMap { f.date(from: $0) }
            let r = rechecks[pid]
            let rv = r?["verdict"] as? String ?? ""
            var parts: [String: [String: Any]] = [:]
            if r != nil && rv != "failed" {
                if rv == "ok" { continue }                       // the re-check found it on time
                parts = r?["parts"] as? [String: [String: Any]] ?? [:]
                start = parts["start"]?["offset"] as? Double; startLRC = parts["start"]?["lrc"] as? Double
                end = parts["end"]?["offset"] as? Double; endLRC = parts["end"]?["lrc"] as? Double
                verdict = rv == "unclear" ? "unclear" : "off"
                checked = (r?["date"] as? String).flatMap { f.date(from: $0) } ?? checked
            }
            let song = e["path"] as? String ?? ""
            var c = TimingCheck(pid: pid, artist: e["artist"] as? String ?? "", name: e["name"] as? String ?? "",
                                lrc: URL(fileURLWithPath: lrc), song: song,
                                start: start, end: end, startLRC: startLRC, endLRC: endLRC,
                                checked: checked, verdict: verdict)
            c.live = looksLive(song: song, name: c.name)
            if let r, rv != "failed" {
                c.rechecked = true
                c.recheckVerdict = rv
                c.middle = parts["middle"]?["offset"] as? Double
                c.middleLRC = parts["middle"]?["lrc"] as? Double
                c.lrcLast = r["lrc_last"] as? Double ?? 0
                c.duration = r["duration"] as? Double ?? 0
                c.placed = r["placed"] as? Double ?? 0
                c.retimeSHA = r["lrc_sha256"] as? String ?? ""
                if let file = r["retime"] as? String, FileManager.default.fileExists(atPath: file) {
                    c.retimeFile = URL(fileURLWithPath: file)
                }
            }
            if let src = try? String(contentsOf: c.lrc, encoding: .utf8) {
                let (lines, off) = LRC.parse(src)
                func text(_ t: Double?) -> String {
                    guard let t, let l = lines.min(by: { abs($0.time - off - t) < abs($1.time - off - t) }),
                          abs(l.time - off - t) < 0.6 else { return "" }
                    return l.text
                }
                c.startText = text(startLRC); c.middleText = text(c.middleLRC); c.endText = text(endLRC)
                // A broken file: every line squeezed into a few seconds (no sync can fix that).
                let sung = lines.filter { !$0.text.isEmpty }
                if sung.count >= 8, let a = sung.first?.time, let b = sung.last?.time, b - a < Double(sung.count) * 1.2 {
                    c.crammed = "Broken lyrics file: all \(sung.count) lines are timed within \(Int((b - a).rounded())) s (\(SuggestView.clock(a))–\(SuggestView.clock(b))). No shift or hand sync can fix that: it needs another lyrics file."
                }
            }
            let copy = URL(fileURLWithPath: song).deletingPathExtension().appendingPathExtension("lrc")
            switch choices[pid] {
            case "ignored": c.state = .ignored
            case "retimed":
                let done = LRCShifter.isRetimed(c.lrc) || (!song.isEmpty && LRCShifter.isRetimed(copy))
                c.state = done ? .accepted : .stale
                c.message = done ? "Re-timed to this recording" : ""
            case "accepted":
                let retimed = !LRCShifter.mapping(for: c.lrc).isIdentity
                    || (!song.isEmpty && !LRCShifter.mapping(for: copy).isIdentity)
                c.state = retimed ? .accepted : .stale
                c.message = c.state == .accepted ? "Re-timed" : ""
            default:
                if !FileManager.default.fileExists(atPath: lrc) {
                    c.state = .stale
                } else if c.rechecked {
                    // Exact: the file must still be the one that was re-checked.
                    if LRCShifter.sha256(c.lrc) != c.retimeSHA { c.state = .stale }
                } else {
                    // Edited or re-timed after the check: the measured offsets no longer apply.
                    let modified = (try? c.lrc.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    let changed = !LRCShifter.mapping(for: c.lrc).isIdentity
                        || (modified != nil && c.checked != nil && modified! > c.checked!.addingTimeInterval(60))
                    if changed { c.state = .stale }
                }
            }
            out.append(c)
        }
        return out.sorted { $0.worst > $1.worst }
    }

    func timingReviewCount() -> Int {
        Self.loadTimingChecks(status: Self.supportDir.appendingPathComponent("status.json"), choices: reviewChoices())
            .filter { $0.verdict == "off" && $0.state == .pending }.count
    }

    func refreshTimingReview() {
        let r = timingReview
        r.items = Self.loadTimingChecks(status: Self.supportDir.appendingPathComponent("status.json"), choices: reviewChoices())
        let checked = (try? Data(contentsOf: Self.supportDir.appendingPathComponent("status.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: Any]] }?
            .values.filter { $0["method"] as? String == "check" }.count ?? 0
        let ok = checked - r.items.count
        r.summary = checked == 0 ? "" : "\(checked) lyrics files checked so far: \(ok) on time (within 0.4 s), \(r.items.filter { $0.verdict == "off" }.count) off, \(r.items.filter { $0.verdict == "unclear" }.count) unclear. "
            + "Shift and Re-time change the lyrics file; the file as it was is kept, and Undo restores it exactly."
    }

    @objc func showTimingReview() {
        let r = timingReview
        refreshTimingReview()
        r.refresh = { [weak self] in self?.refreshTimingReview() }
        r.play = { [weak self] c, t in
            guard let self else { return }
            let at = max(0, t - 2)
            if !self.model.fullMode { self.toggleFull() }   // the scrollable view, for ⌥-click sync
            if self.model.trackID == c.pid { _ = self.music.jump(to: at) }
            else if !self.music.play(persistentID: c.pid, at: at) { NSSound.beep() }
        }
        r.ignore = { [weak self, weak r] id in
            guard let self, let r, let i = r.items.firstIndex(where: { $0.id == id }) else { return }
            r.items[i].state = .ignored
            self.saveReviewChoice(id, "ignored")
        }
        r.accept = { [weak self, weak r] id in
            guard let self, let r, let i = r.items.firstIndex(where: { $0.id == id }) else { return }
            let c = r.items[i]
            guard let (m, detail) = c.mapping else { return }
            guard LRCShifter.mapping(for: c.lrc).isIdentity else { r.items[i].state = .stale; return }
            guard let url = self.songSpecificURL(c.lrc, songPath: c.song) else { return }
            do {
                try LRCShifter.applyAuto(url, m)
                r.items[i].state = .accepted
                r.items[i].message = detail
                self.saveReviewChoice(id, "accepted")
                self.search.invalidate()
                if self.currentLRC?.standardizedFileURL == c.lrc.standardizedFileURL
                    || self.currentLRC?.standardizedFileURL == url.standardizedFileURL { self.reloadKeepingPosition() }
            } catch {
                r.items[i].state = .failed
                r.items[i].message = error.localizedDescription
            }
        }
        r.retime = { [weak self, weak r] id in
            guard let self, let r, let i = r.items.firstIndex(where: { $0.id == id }) else { return }
            let c = r.items[i]
            guard let file = c.retimeFile, let text = try? String(contentsOf: file, encoding: .utf8) else { return }
            // Only if the .lrc is still exactly the one the re-check placed on the recording.
            guard LRCShifter.sha256(c.lrc) == c.retimeSHA else { r.items[i].state = .stale; return }
            guard let url = self.songSpecificURL(c.lrc, songPath: c.song) else { return }
            do {
                try LRCShifter.applyRetime(url, text: text)
                r.items[i].state = .accepted
                r.items[i].message = "Re-timed to this recording"
                self.saveReviewChoice(id, "retimed")
                self.search.invalidate()
                if self.currentLRC?.standardizedFileURL == c.lrc.standardizedFileURL
                    || self.currentLRC?.standardizedFileURL == url.standardizedFileURL { self.reloadKeepingPosition() }
            } catch {
                r.items[i].state = .failed
                r.items[i].message = error.localizedDescription
            }
        }
        r.undo = { [weak self, weak r] id in
            guard let self, let r, let i = r.items.firstIndex(where: { $0.id == id }) else { return }
            let c = r.items[i]
            if self.reviewChoices()[id] == "retimed" {
                let copy = URL(fileURLWithPath: c.song).deletingPathExtension().appendingPathExtension("lrc")
                let target = !c.song.isEmpty && LRCShifter.isRetimed(copy) ? copy : c.lrc
                do {
                    try LRCShifter.undoRetime(target)
                    r.items[i].state = .pending
                    r.items[i].message = ""
                    self.saveReviewChoice(id, nil)
                    self.search.invalidate()
                    if self.currentLRC?.standardizedFileURL == target.standardizedFileURL { self.reloadKeepingPosition() }
                } catch {
                    r.items[i].state = .failed
                    r.items[i].message = error.localizedDescription
                }
                return
            }
            // A song-specific copy may have been made beside the song: undo that one.
            let copy = URL(fileURLWithPath: c.song).deletingPathExtension().appendingPathExtension("lrc")
            let target = !c.song.isEmpty && !LRCShifter.mapping(for: copy).isIdentity ? copy : c.lrc
            do {
                try LRCShifter.reset(target)
                r.items[i].state = .pending
                r.items[i].message = ""
                self.saveReviewChoice(id, nil)
                self.search.invalidate()
                if self.currentLRC?.standardizedFileURL == target.standardizedFileURL { self.reloadKeepingPosition() }
            } catch {
                r.items[i].state = .failed
                r.items[i].message = error.localizedDescription
            }
        }
        r.acceptAll = { [weak r] in
            guard let r else { return }
            let todo = r.acceptable
            guard !todo.isEmpty else { return }
            let shifts = todo.filter { $0.recommended == .shift }.count
            let retimes = todo.count - shifts
            let a = NSAlert()
            a.messageText = "Accept all \(todo.count) recommendations in this tab?"
            a.informativeText = [shifts > 0 ? "\(shifts) shifted" : nil, retimes > 0 ? "\(retimes) re-timed" : nil]
                .compactMap { $0 }.joined(separator: ", ")
                + ". Each lyrics file as it was is kept; Undo on a row restores it exactly."
            a.addButton(withTitle: "Accept All")
            a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
            for c in todo {
                if c.recommended == .retime { r.retime(c.id) } else { r.accept(c.id) }
            }
            let ids = Set(todo.map(\.id))
            let done = r.items.filter { ids.contains($0.id) && $0.state == .accepted }.count
            let stale = r.items.filter { ids.contains($0.id) && $0.state == .stale }.count
            let failed = r.items.filter { ids.contains($0.id) && $0.state == .failed }.count
            r.bulkMessage = "✓ \(done) fixed"
                + (stale > 0 ? ", \(stale) skipped (file changed since the check)" : "")
                + (failed > 0 ? ", \(failed) failed (see the red rows)" : "")
                + (done < todo.count ? "" : ".")
        }
        if timingWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 620),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Timing Check Results"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: TimingReviewView(model: r))
            w.setFrameAutosaveName("TimingReview")
            if !w.setFrameUsingName("TimingReview") { w.center() }
            timingWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        timingWindow?.makeKeyAndOrderFront(nil)
    }
}
