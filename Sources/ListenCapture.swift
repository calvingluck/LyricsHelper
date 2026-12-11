import Foundation
import CoreAudio
import AudioToolbox

/// "Check Timing While I Listen" (test): hears Music's own audio output through a Core Audio
/// process tap while the user plays a song normally, and keeps only the two short stretches
/// needed (around the first and last sung lines) in memory. Nothing is written to disk; the
/// audio is dropped as soon as it has been transcribed. The tap never changes or mutes playback.
///
/// Timing: each audio buffer carries the host clock time it was heard; every poll of Music
/// records (host time, player position). Per stretch of uninterrupted playing, song time =
/// host time + a constant, so pauses and seeks are handled; a stretch not fully heard is
/// reported as incomplete instead of guessed.
final class ListenCapture: @unchecked Sendable {
    struct Window { var name: String; var start: Double; var end: Double }
    struct Heard {
        var window: Window; var pcm: [Float]; var coverage: Double
        var missing: [(from: Double, to: Double)]          // song times not heard (≥ 0.25 s)
    }

    private struct Observation { var host: Double; var position: Double; var playing: Bool }
    private struct Block { var host: Double; var samples: [Float] }

    let pid: String
    let windows: [Window]
    private let lock = NSLock()
    private var blocks: [Block] = []
    private var observations: [Observation] = []
    private var peak: Float = 0            // loudest sample while Music said "playing"
    private var playingHeard = 0.0         // seconds of audio received while playing
    private var sampleRate = 48_000.0

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "local.lyricshelper.listen", qos: .userInitiated)
    private(set) var audioProcesses: [String] = []

    init(pid: String, windows: [Window]) {
        self.pid = pid
        self.windows = windows
    }

    static func seconds(host: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(host)) / 1e9 }
    static var now: Double { seconds(host: mach_absolute_time()) }

    // MARK: Core Audio plumbing

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func get<T>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value)
    }

    private static func ids(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }

    private static func string(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &ref) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
        guard status == noErr, let s = ref?.takeRetainedValue() else { return nil }
        return s as String
    }

    /// Starts listening to Music. Returns an error message, or nil when listening.
    func start() -> String? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var music: [AudioObjectID] = []
        for p in Self.ids(system, kAudioHardwarePropertyProcessObjectList) {
            guard let bundle = Self.string(p, kAudioProcessPropertyBundleID) else { continue }
            audioProcesses.append(bundle)
            if bundle.hasPrefix("com.apple.Music") { music.append(p) }
        }
        guard !music.isEmpty else { return "Music isn't sending any audio yet. Start the song, then try again." }

        let desc = CATapDescription(stereoMixdownOfProcesses: music)
        desc.uuid = UUID()
        desc.name = "Lyrics Helper timing check"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted                     // the user keeps hearing everything
        var status = AudioHardwareCreateProcessTap(desc, &tapID)
        guard status == noErr else { return "macOS didn't allow listening to Music (error \(status))." }

        var format = AudioStreamBasicDescription()
        status = Self.get(tapID, kAudioTapPropertyFormat, &format)
        guard status == noErr, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
            stop(); return "Music's audio came in an unexpected format."
        }
        sampleRate = format.mSampleRate

        var output = AudioObjectID(kAudioObjectUnknown)
        _ = Self.get(system, kAudioHardwarePropertyDefaultSystemOutputDevice, &output)
        let outputUID = Self.string(output, kAudioDevicePropertyDeviceUID) ?? ""
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Lyrics Helper timing check",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { stop(); return "Couldn't set up listening (error \(status))." }

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, inputTime, _, _ in
            self?.receive(input, inputTime)
        }
        guard status == noErr else { stop(); return "Couldn't set up listening (error \(status))." }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { stop(); return "Couldn't start listening (error \(status))." }
        return nil
    }

    /// Stops listening and releases the tap. Safe to call more than once.
    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func receive(_ input: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = list.first, first.mData != nil, first.mDataByteSize > 0 else { return }
        var mono: [Float]
        if list.count == 1 {                              // interleaved channels
            let ch = max(1, Int(first.mNumberChannels))
            let frames = Int(first.mDataByteSize) / 4 / ch
            let f = first.mData!.assumingMemoryBound(to: Float.self)
            mono = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                var s: Float = 0
                for c in 0..<ch { s += f[i * ch + c] }
                mono[i] = s / Float(ch)
            }
        } else {                                          // one buffer per channel
            let frames = Int(first.mDataByteSize) / 4
            mono = [Float](repeating: 0, count: frames)
            for b in list {
                guard let d = b.mData else { continue }
                let f = d.assumingMemoryBound(to: Float.self)
                for i in 0..<min(frames, Int(b.mDataByteSize) / 4) { mono[i] += f[i] }
            }
            let k = Float(list.count)
            for i in 0..<frames { mono[i] /= k }
        }
        let host = time.pointee.mFlags.contains(.hostTimeValid) ? Self.seconds(host: time.pointee.mHostTime) : Self.now
        var loud: Float = 0
        for v in mono { loud = max(loud, abs(v)) }

        keep(host: host, mono: mono, loud: loud)
    }

    private func keep(host: Double, mono: [Float], loud: Float) {
        lock.lock(); defer { lock.unlock() }
        guard let last = observations.last, last.playing, host - last.host < 3 else { return }
        peak = max(peak, loud)
        playingHeard += Double(mono.count) / sampleRate
        let songTime = last.position + (host - last.host)          // rough: only to decide what to keep
        if windows.contains(where: { songTime > $0.start - 3 && songTime < $0.end + 3 }) {
            blocks.append(Block(host: host, samples: mono))
        }
    }

    // MARK: Following the song

    /// One reading of Music's player (host time = middle of the request).
    func observe(host: Double, position: Double, playing: Bool) {
        lock.lock(); defer { lock.unlock() }
        observations.append(Observation(host: host, position: position, playing: playing))
    }

    /// Loudest sample and seconds of audio received while Music was playing.
    var levels: (peak: Float, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        return (peak, playingHeard)
    }

    /// The two stretches as 16 kHz mono, placed by song time. Empties the buffers.
    /// `spread` is how consistently Music's position followed the clock (seconds).
    func extract() -> (heard: [Heard], spread: Double, runs: [[Double]]) {
        lock.lock()
        let obs = observations, blks = blocks
        blocks = []
        lock.unlock()

        // Stretches of uninterrupted playing: song time = host time + offset.
        struct Run { var lo: Double; var hi: Double; var offsets: [Double] }
        var runs: [Run] = []
        var previous: Observation?
        for o in obs {
            defer { previous = o }
            guard o.playing else { continue }
            let off = o.position - o.host
            if var r = runs.last, let p = previous, p.playing, o.host - p.host < 5,
               abs(off - median(r.offsets)) < 0.3 {
                r.hi = o.host
                r.offsets.append(off)
                runs[runs.count - 1] = r
            } else {
                runs.append(Run(lo: o.host, hi: o.host, offsets: [off]))
            }
        }
        runs = runs.filter { $0.offsets.count >= 3 }
        var fits: [(lo: Double, hi: Double, offset: Double)] = []
        var residuals: [Double] = []
        for (i, r) in runs.enumerated() {
            let m = median(r.offsets)
            residuals += r.offsets.map { abs($0 - m) }
            let next = i + 1 < runs.count ? runs[i + 1].lo : .infinity
            fits.append((r.lo, min(r.hi + 1.2, next), m))     // polls come about once a second
        }

        var heard: [Heard] = []
        for w in windows {
            let n = Int((w.end - w.start) * 16_000)
            guard n > 0 else { continue }
            var sum = [Float](repeating: 0, count: n)
            var count = [Float](repeating: 0, count: n)
            for b in blks {
                guard let f = fits.first(where: { b.host >= $0.lo && b.host < $0.hi }) else { continue }
                let start = (b.host + f.offset - w.start) * 16_000
                let step = 16_000 / sampleRate
                for (k, v) in b.samples.enumerated() {
                    let j = Int(start + Double(k) * step)
                    if j >= 0 && j < n { sum[j] += v; count[j] += 1 }
                }
            }
            var covered = 0
            var missing: [(from: Double, to: Double)] = []
            var gapStart: Int?
            for j in 0...n {
                if j < n && count[j] > 0 { sum[j] /= count[j]; covered += 1 }
                let isGap = j < n && count[j] == 0
                if isGap && gapStart == nil { gapStart = j }
                if !isGap, let g = gapStart {
                    if j - g >= 4_000 { missing.append((w.start + Double(g) / 16_000, w.start + Double(j) / 16_000)) }
                    gapStart = nil
                }
            }
            heard.append(Heard(window: w, pcm: sum, coverage: Double(covered) / Double(n), missing: missing))
        }
        // Each stretch of playing, as song times (for the log).
        let runSummary = runs.map { r -> [Double] in
            let m = median(r.offsets)
            return [((r.lo + m) * 100).rounded() / 100, ((r.hi + m) * 100).rounded() / 100, Double(r.offsets.count)]
        }
        return (heard, residuals.isEmpty ? .nan : median(residuals), runSummary)
    }

    /// Test hook: audio as if it had come from the tap.
    func inject(host: Double, samples: [Float], rate: Double) {
        sampleRate = rate
        keep(host: host, mono: samples, loud: samples.map { abs($0) }.max() ?? 0)
    }

    private func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.isEmpty ? 0 : (s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2)
    }
}
