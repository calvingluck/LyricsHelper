import Foundation
import CryptoKit

/// Per-song timing fixes, written into the .lrc itself so every LRC player benefits.
///
/// Safeguards:
/// - The untouched file is saved once (in Application Support, not beside the song) and
///   every shift is recomputed from it, so nudges never accumulate rounding and Reset
///   restores the exact original bytes.
/// - Writes are atomic (temp file + rename).
/// - Each file keeps its own encoding, byte-order mark, line endings and time-stamp
///   precision; files that aren't clean UTF-8/UTF-16 are refused, not rewritten.
/// - Line *and* word (<mm:ss.xx>) time stamps are shifted; an [offset:] tag is folded
///   into the times and removed so no player applies it twice.
/// - Lines that would start before 0:00 are left out (they come back on reset or a
///   later shift, since the original is kept).
enum LRCShifter {
    enum ShiftError: LocalizedError {
        case unreadable(String)
        var errorDescription: String? {
            switch self { case .unreadable(let why): return "This lyrics file can't be adjusted safely: \(why)" }
        }
    }

    /// Positive = lyrics earlier. Suggest the file is for another version beyond this.
    static let suspiciousShift = 5.0

    // MARK: Storage of originals

    static var originalsFolder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("LyricsHelper/Originals", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static var indexURL: URL { originalsFolder.appendingPathComponent("index.json") }

    /// A line whose original time (with any [offset:] applied) should be written at `target`.
    struct SyncPoint: Codable, Equatable { var original: Double; var target: Double }

    /// written time = scale × original time − shift (shift positive = lyrics sooner).
    struct Mapping: Equatable {
        var scale = 1.0
        var shift = 0.0
        var points: [SyncPoint] = []
        var isIdentity: Bool { scale == 1 && shift == 0 }
        /// Inverse: original time of a line now written at `written`.
        func original(ofWritten written: Double) -> Double { (written + shift) / scale }
    }

    /// A hand (Option-click) sync kept aside while an automatic sync is in use.
    struct HandSync: Codable { var scale: Double; var shift: Double; var points: [SyncPoint] }

    private struct Entry: Codable {
        var original: String
        var shift: Double
        var scale: Double?
        var points: [SyncPoint]?
        var method: String?            // "hand" (Option-click / nudges) or "auto"
        var hand: HandSync?
    }

    /// One adjusted .lrc file, for the "Synced by Hand" menu.
    struct Record {
        let lrc: URL
        let mapping: Mapping
        let isAuto: Bool
        let hasHandBackup: Bool
        var isHandSynced: Bool { !isAuto && !mapping.points.isEmpty }
    }

    static func records() -> [Record] {
        loadIndex().map { path, e in
            Record(lrc: URL(fileURLWithPath: path),
                   mapping: Mapping(scale: e.scale ?? 1, shift: e.shift, points: e.points ?? []),
                   isAuto: e.method == "auto", hasHandBackup: e.hand != nil)
        }.sorted { $0.lrc.lastPathComponent.localizedCaseInsensitiveCompare($1.lrc.lastPathComponent) == .orderedAscending }
    }

    /// Replaces the timing with an automatic sync, keeping any hand sync for Restore.
    static func applyAuto(_ url: URL, _ wanted: Mapping) throws {
        let before = loadIndex()[key(url)]
        var m = wanted
        m.points = []
        if m.isIdentity { m.shift = 0.001 }            // keep the entry (and the hand backup)
        try apply(url, m, method: "auto")
        var index = loadIndex()
        if let b = before, let pts = b.points, !pts.isEmpty, b.method != "auto" {
            index[key(url)]?.hand = HandSync(scale: b.scale ?? 1, shift: b.shift, points: pts)
        } else if let kept = before?.hand {
            index[key(url)]?.hand = kept
        }
        try saveIndex(index)
    }

    /// Puts the saved hand sync back.
    static func restoreHand(_ url: URL) throws {
        guard let h = loadIndex()[key(url)]?.hand else { return }
        try apply(url, Mapping(scale: h.scale, shift: h.shift, points: h.points), method: "hand")
        var index = loadIndex()
        index[key(url)]?.hand = nil
        try saveIndex(index)
    }

    /// The untouched original of an adjusted file (for re-checking timing from scratch).
    static func originalFile(for url: URL) -> URL? {
        loadIndex()[key(url)].map { originalsFolder.appendingPathComponent($0.original) }
    }

    private static func loadIndex() -> [String: Entry] {
        guard let data = try? Data(contentsOf: indexURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }
    private static func saveIndex(_ index: [String: Entry]) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(index).write(to: indexURL, options: .atomic)
    }
    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }
    private static func backupName(_ url: URL) -> String {
        SHA256.hash(data: Data(key(url).utf8)).map { String(format: "%02x", $0) }.joined().prefix(24) + ".lrc"
    }

    /// Current per-song shift for this file (0 if never adjusted).
    static func currentShift(for url: URL) -> Double { loadIndex()[key(url)]?.shift ?? 0 }

    static func mapping(for url: URL) -> Mapping {
        guard let e = loadIndex()[key(url)] else { return Mapping() }
        return Mapping(scale: e.scale ?? 1, shift: e.shift, points: e.points ?? [])
    }

    // MARK: Public operations

    /// Adds `delta` seconds (positive = earlier) to this file's shift and rewrites it.
    /// Returns the new total shift.
    @discardableResult
    static func adjust(_ url: URL, by delta: Double) throws -> Double {
        var m = mapping(for: url)
        m.shift += delta
        // Sync points move with the nudge, so a later Option-click builds on it.
        m.points = m.points.map { SyncPoint(original: $0.original, target: $0.target - delta) }
        return try apply(url, m).shift
    }

    /// Writes the file with this mapping, from the saved original. Returns what was stored.
    @discardableResult
    static func apply(_ url: URL, _ wanted: Mapping, method: String? = nil) throws -> Mapping {
        var m = wanted
        m.shift = (m.shift * 1000).rounded() / 1000
        m.scale = (m.scale * 1_000_000).rounded() / 1_000_000
        var index = loadIndex()
        let k = key(url)
        let originalData: Data
        if let entry = index[k] {
            originalData = try Data(contentsOf: originalsFolder.appendingPathComponent(entry.original))
        } else {
            originalData = try Data(contentsOf: url)
            _ = try decode(originalData)          // refuse before saving anything if unreadable
            let name = backupName(url)
            try originalData.write(to: originalsFolder.appendingPathComponent(name), options: .atomic)
            index[k] = Entry(original: name, shift: 0)
        }
        if m.isIdentity {
            // Back to the original timing: same as Reset (restore bytes, drop the backup).
            try saveIndex(index)
            try reset(url)
            return Mapping()
        }
        try shifted(originalData, scale: m.scale, by: m.shift).write(to: url, options: .atomic)
        index[k]!.shift = m.shift
        index[k]!.scale = m.scale == 1 ? nil : m.scale
        index[k]!.points = m.points.isEmpty ? nil : m.points
        if let method { index[k]!.method = method }
        if !m.points.isEmpty { index[k]!.method = "hand" }    // Option-click points = hand sync
        try saveIndex(index)
        return m
    }

    /// Restores the exact original bytes and forgets the adjustment.
    static func reset(_ url: URL) throws {
        var index = loadIndex()
        let k = key(url)
        guard let entry = index[k] else { return }
        let backup = originalsFolder.appendingPathComponent(entry.original)
        try Data(contentsOf: backup).write(to: url, options: .atomic)
        index[k] = nil
        try saveIndex(index)
        try? FileManager.default.removeItem(at: backup)
    }

    // MARK: Text handling

    struct Decoded { var text: String; var encoding: String.Encoding; var bom: Data }

    static func decode(_ data: Data) throws -> Decoded {
        let utf8BOM = Data([0xEF, 0xBB, 0xBF])
        if data.starts(with: utf8BOM) {
            guard let s = String(data: data.dropFirst(3), encoding: .utf8) else { throw ShiftError.unreadable("invalid UTF-8") }
            return Decoded(text: s, encoding: .utf8, bom: utf8BOM)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            let bom = Data(data.prefix(2))
            let enc: String.Encoding = data.starts(with: [0xFF, 0xFE]) ? .utf16LittleEndian : .utf16BigEndian
            guard let s = String(data: data.dropFirst(2), encoding: enc) else { throw ShiftError.unreadable("invalid UTF-16") }
            return Decoded(text: s, encoding: enc, bom: bom)
        }
        guard let s = String(data: data, encoding: .utf8) else {
            throw ShiftError.unreadable("it isn't UTF-8 text (it may use an older encoding)")
        }
        return Decoded(text: s, encoding: .utf8, bom: Data())
    }

    private static let lineStamp = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:([.:])(\d{1,3}))?\]"#)
    private static let wordStamp = try! NSRegularExpression(pattern: #"<(\d{1,3}):(\d{1,2})(?:([.:])(\d{1,3}))?>"#)
    private static let offsetTag = try! NSRegularExpression(pattern: #"^\s*\[offset:\s*([+-]?\d+)\s*\]\s*$"#, options: [.caseInsensitive])

    /// Returns the original data with every time stamp moved `shift` seconds earlier
    /// (negative = later), keeping encoding, BOM, line endings and number formats.
    static func shifted(_ data: Data, scale: Double = 1, by shift: Double) throws -> Data {
        let d = try decode(data)
        let ns = d.text as NSString

        // Fold an [offset:] tag (ms, positive = earlier) into the shift and drop its line.
        var total = shift
        var out = ""
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, lineRange, _, _ in
            let line = ns.substring(with: lineRange)
            if let m = offsetTag.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                total += scale * (Double((line as NSString).substring(with: m.range(at: 1))) ?? 0) / 1000
            }
        }
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, lineRange, enclosing, _ in
            let line = ns.substring(with: lineRange)
            let ending = ns.substring(with: NSRange(location: lineRange.upperBound, length: enclosing.upperBound - lineRange.upperBound))
            let l = line as NSString
            if offsetTag.firstMatch(in: line, range: NSRange(location: 0, length: l.length)) != nil { return }

            let stamps = lineStamp.matches(in: line, range: NSRange(location: 0, length: l.length))
            guard !stamps.isEmpty, stamps[0].range.location == 0 || l.substring(to: stamps[0].range.location).trimmingCharacters(in: .whitespaces).isEmpty else {
                out += line + ending       // metadata or plain text: untouched
                return
            }
            // Leading run of line stamps, then the lyric text.
            var lead: [NSTextCheckingResult] = []
            var cursor = stamps[0].range.location
            for m in stamps where m.range.location == cursor { lead.append(m); cursor = m.range.upperBound }
            var kept: [String] = []
            for m in lead {
                if let s = format(m, in: l, scale: scale, minus: total, open: "[", close: "]") { kept.append(s) }
            }
            if kept.isEmpty { return }     // whole line would start before 0:00: leave it out
            let rest = l.substring(from: cursor)
            let restNS = rest as NSString
            var newRest = ""
            var pos = 0
            for m in wordStamp.matches(in: rest, range: NSRange(location: 0, length: restNS.length)) {
                newRest += restNS.substring(with: NSRange(location: pos, length: m.range.location - pos))
                newRest += format(m, in: restNS, scale: scale, minus: total, open: "<", close: ">", clamp: true) ?? restNS.substring(with: m.range)
                pos = m.range.upperBound
            }
            newRest += restNS.substring(from: pos)
            out += l.substring(to: stamps[0].range.location) + kept.joined() + newRest + ending
        }
        guard let body = out.data(using: d.encoding) else { throw ShiftError.unreadable("couldn't re-encode the text") }
        return d.bom + body
    }

    /// Re-formats one time stamp after subtracting `minus` seconds, in the same style
    /// (minute width, "." or ":" separator, number of fraction digits).
    private static func format(_ m: NSTextCheckingResult, in s: NSString, scale: Double = 1, minus: Double,
                               open: String, close: String, clamp: Bool = false) -> String? {
        let minStr = s.substring(with: m.range(at: 1))
        let secStr = s.substring(with: m.range(at: 2))
        let hasFrac = m.range(at: 4).location != NSNotFound
        let sep = hasFrac ? s.substring(with: m.range(at: 3)) : ""
        let fracStr = hasFrac ? s.substring(with: m.range(at: 4)) : ""
        let digits = fracStr.count
        let unit = pow(10.0, Double(digits))
        let original = Double(minStr)! * 60 + Double(secStr)! + (hasFrac ? Double(fracStr)! / unit : 0)
        var t = original * scale - minus
        if t < 0 { if clamp { t = 0 } else { return nil } }
        let units = Int((t * unit).rounded())
        let whole = units / Int(unit)
        let frac = units % Int(unit)
        let mm = String(format: "%0\(minStr.count)d", whole / 60)
        let ss = String(format: "%02d", whole % 60)
        let ff = hasFrac ? sep + String(format: "%0\(digits)d", frac) : ""
        return open + mm + ":" + ss + ff + close
    }
}

// MARK: - Re-timing (the .lrc's words placed on this recording, line by line)

/// "Re-time to This Recording": replaces an .lrc with the same words at the times they were
/// heard in this recording (tools/recheck.py), for live or other versions where no single
/// shift or stretch fits. Undo restores the exact previous file, including any hand sync or
/// shift (which this takes out of the timing store, because those were computed for the old
/// timing). Kept in Application Support/LyricsHelper/Retimed.
extension LRCShifter {
    static var retimedFolder: URL {
        let u = originalsFolder.deletingLastPathComponent().appendingPathComponent("Retimed")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private struct RetimeEntry: Codable {
        var before: String                 // the file as it was (exact bytes)
        var shifter: Entry?                // its timing-store entry, if it had one
        var shifterOriginal: String?       // and that entry's saved original
        var date: Date
    }
    private static var retimeIndexURL: URL { retimedFolder.appendingPathComponent("index.json") }
    private static func loadRetimes() -> [String: RetimeEntry] {
        guard let d = try? Data(contentsOf: retimeIndexURL) else { return [:] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([String: RetimeEntry].self, from: d)) ?? [:]
    }
    private static func saveRetimes(_ r: [String: RetimeEntry]) throws {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try enc.encode(r).write(to: retimeIndexURL, options: .atomic)
    }

    static func isRetimed(_ url: URL) -> Bool { loadRetimes()[key(url)] != nil }

    static func sha256(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// Writes `text` (UTF-8) as the new .lrc, after saving everything Undo needs.
    static func applyRetime(_ url: URL, text: String) throws {
        let k = key(url)
        var retimes = loadRetimes()
        guard retimes[k] == nil else { throw ShiftError.unreadable("it was already re-timed (Undo first)") }
        let current = try Data(contentsOf: url)
        _ = try decode(current)                                  // refuse unreadable files before changing anything
        guard !LRC.parse(text).lines.isEmpty, let out = text.data(using: .utf8) else {
            throw ShiftError.unreadable("the re-timed lyrics are empty")
        }
        let base = String(backupName(url).dropLast(4))
        let beforeName = base + ".before.lrc"
        try current.write(to: retimedFolder.appendingPathComponent(beforeName), options: .atomic)
        var entry = RetimeEntry(before: beforeName, shifter: nil, shifterOriginal: nil, date: Date())
        var index = loadIndex()
        if let e = index[k] {
            let origName = base + ".shifter-original.lrc"
            try Data(contentsOf: originalsFolder.appendingPathComponent(e.original))
                .write(to: retimedFolder.appendingPathComponent(origName), options: .atomic)
            entry.shifter = e
            entry.shifterOriginal = origName
        }
        retimes[k] = entry
        try saveRetimes(retimes)                                 // Undo is possible from here on
        if let e = index[k] {
            index[k] = nil
            try saveIndex(index)
            try? FileManager.default.removeItem(at: originalsFolder.appendingPathComponent(e.original))
        }
        try out.write(to: url, options: .atomic)
    }

    /// Puts back the file (and its shift or hand sync) exactly as before the re-time.
    static func undoRetime(_ url: URL) throws {
        let k = key(url)
        var retimes = loadRetimes()
        guard let r = retimes[k] else { return }
        let before = try Data(contentsOf: retimedFolder.appendingPathComponent(r.before))
        if let e = r.shifter, let o = r.shifterOriginal {
            try Data(contentsOf: retimedFolder.appendingPathComponent(o))
                .write(to: originalsFolder.appendingPathComponent(e.original), options: .atomic)
            var index = loadIndex()
            index[k] = e
            try saveIndex(index)
        } else {
            var index = loadIndex()
            if let e = index[k] {                                // shifted after the re-time: drop that too
                index[k] = nil
                try saveIndex(index)
                try? FileManager.default.removeItem(at: originalsFolder.appendingPathComponent(e.original))
            }
        }
        try before.write(to: url, options: .atomic)
        retimes[k] = nil
        try saveRetimes(retimes)
        for name in [r.before, r.shifterOriginal].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: retimedFolder.appendingPathComponent(name))
        }
    }
}
