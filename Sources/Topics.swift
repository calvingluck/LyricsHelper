import CryptoKit
import Foundation
import NaturalLanguage

/// Lyric topics for the Mashup Finder (DESIGN-mashup.md step 4): for every song with lyrics, one
/// vector (Apple's English sentence embedding, averaged over its different lines) and its
/// commonest meaningful words. Written to Mashup/topics.json; tools/pairs.py compares them.
/// Everything happens on this Mac. Lyrics come from the song's .lrc, else from the lyrics stored
/// in Music (library.json). Only the numbers and single words are saved, never lines.
///
/// `LyricsHelper --topics [OUT.json]`: resumable; songs whose lyrics haven't changed are kept.
enum Topics {
    struct Song: Decodable { let pid, name, artist, path, lyrics: String }
    struct Library: Decodable { let songs: [Song] }
    struct Entry: Codable {
        var hash: String
        var language: String
        var lines: Int
        var vector: [Int]?              // 512 numbers × 1000, unit length; nil = not English or too short
        var words: [String: Int]        // dictionary form -> in how many lines
    }
    struct File: Codable { var version = Topics.version; var songs: [String: Entry] = [:] }
    static let version = 1
    static let minLines = 6

    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LyricsHelper")
    static var url: URL { support.appendingPathComponent("Mashup/topics.json") }

    /// The song's different lines, credits and tags removed.
    static func lines(_ s: Song) -> [String] {
        var raw: [String] = []
        if let f = LyricsStore.findLRC(songPath: s.path, artist: s.artist, title: s.name) {
            raw = LRC.parse(f.text).lines.map(\.text)
        }
        if raw.isEmpty { raw = s.lyrics.components(separatedBy: CharacterSet(charactersIn: "\r\n")) }
        var seen = Set<String>(), out: [String] = []
        for r in raw {
            let t = r.trimmingCharacters(in: .whitespaces)
            let key = t.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
            if key.split(separator: " ").count < 2 || t.hasPrefix("[") || seen.contains(key) { continue }
            seen.insert(key)
            out.append(t)
        }
        return out
    }

    static func analyze(_ lines: [String], hash: String, embedding: NLEmbedding) -> Entry {
        let text = lines.joined(separator: "\n")
        let lang = NLLanguageRecognizer.dominantLanguage(for: text) ?? .undetermined
        var e = Entry(hash: hash, language: lang.rawValue, lines: lines.count, vector: nil, words: [:])
        guard lang == .english, lines.count >= minLines else { return e }
        var sum = [Double](repeating: 0, count: embedding.dimension), n = 0
        for l in lines {
            guard let v = embedding.vector(for: l.lowercased()) else { continue }
            let len = sqrt(v.reduce(0) { $0 + $1 * $1 })
            guard len > 0 else { continue }
            for i in v.indices { sum[i] += v[i] / len }
            n += 1
        }
        let len = sqrt(sum.reduce(0) { $0 + $1 * $1 })
        if n >= minLines, len > 0 { e.vector = sum.map { Int((1000 * $0 / len).rounded()) } }
        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        for l in lines {
            let s = l.lowercased()
            tagger.string = s
            tagger.setLanguage(.english, range: s.startIndex..<s.endIndex)
            var inLine = Set<String>()
            tagger.enumerateTags(in: s.startIndex..<s.endIndex, unit: .word, scheme: .lexicalClass,
                                 options: [.omitPunctuation, .omitWhitespace]) { tag, r in
                if tag == .noun || tag == .verb || tag == .adjective {
                    let w = tagger.tag(at: r.lowerBound, unit: .word, scheme: .lemma).0?.rawValue ?? String(s[r])
                    if w.count >= 3, w.allSatisfy(\.isLetter) { inLine.insert(w) }
                }
                return true
            }
            for w in inLine { e.words[w, default: 0] += 1 }
        }
        return e
    }

    static func run(out: URL) -> Int32 {
        guard let data = try? Data(contentsOf: support.appendingPathComponent("library.json")),
              let lib = try? JSONDecoder().decode(Library.self, from: data) else { print("no library.json"); return 1 }
        var file = (try? JSONDecoder().decode(File.self, from: Data(contentsOf: out))) ?? File()
        if file.version != version { file = File() }
        var work: [(pid: String, lines: [String], hash: String)] = [], keep: [String: Entry] = [:]
        for s in lib.songs {
            let l = lines(s)
            guard !l.isEmpty else { continue }
            let h = SHA256.hash(data: Data(l.joined(separator: "\n").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            if let old = file.songs[s.pid], old.hash == h { keep[s.pid] = old } else { work.append((s.pid, l, h)) }
        }
        print("with lyrics: \(keep.count + work.count), to do: \(work.count)")
        file.songs = keep
        let lock = NSLock()
        // four threads, each with its own embedding and tagger
        let threads = 4, t0 = Date()
        var failed = false
        DispatchQueue.concurrentPerform(iterations: threads) { k in
            guard let emb = NLEmbedding.sentenceEmbedding(for: .english) else { lock.withLock { failed = true }; return }
            for i in stride(from: k, to: work.count, by: threads) {
                let e = autoreleasepool { analyze(work[i].lines, hash: work[i].hash, embedding: emb) }
                lock.withLock { file.songs[work[i].pid] = e }
            }
        }
        if failed { print("The English sentence embedding isn't available on this Mac."); return 1 }
        do {
            try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(file).write(to: out, options: .atomic)
        } catch { print("couldn't save:", error.localizedDescription); return 1 }
        print(String(format: "done in %.0f s; %d with a topic vector", Date().timeIntervalSince(t0),
                     file.songs.values.filter { $0.vector != nil }.count))
        return 0
    }
}
