import Foundation

/// One timed line of lyrics.
struct LyricLine: Identifiable, Equatable {
    let id: Int
    let time: Double   // seconds from the start of the song
    let text: String
}

/// Parser for the common LRC lyrics format:
///   [ar:Artist]  [ti:Title]  [offset:+250]
///   [00:21.43]A line of lyrics
///   [01:02.10][02:40.55]A repeated chorus line
enum LRC {
    private static let stamp = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]"#)

    /// Returns the lines sorted by time, plus the file's [offset:] in seconds
    /// (positive = show lyrics earlier, per the LRC convention).
    static func parse(_ source: String) -> (lines: [LyricLine], offset: Double) {
        var timed: [(Double, String)] = []
        var offset = 0.0
        for raw in source.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("[offset:"), line.hasSuffix("]") {
                let value = line.dropFirst(8).dropLast().trimmingCharacters(in: .whitespaces)
                offset = (Double(value) ?? 0) / 1000
                continue
            }
            let ns = line as NSString
            let matches = stamp.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last, matches.first?.range.location == 0 else { continue }
            let text = ns.substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespaces)
            for m in matches {
                let minutes = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let seconds = Double(ns.substring(with: m.range(at: 2)).replacingOccurrences(of: ":", with: ".")) ?? 0
                timed.append((minutes * 60 + seconds, text))
            }
        }
        timed.sort { $0.0 < $1.0 }
        let lines = timed.enumerated().map { LyricLine(id: $0.offset, time: $0.element.0, text: $0.element.1) }
        return (lines, offset)
    }

    /// Index of the line being sung at `position` seconds, or -1 before the first line.
    static func index(of position: Double, in lines: [LyricLine]) -> Int {
        var lo = 0, hi = lines.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= position { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }
}
