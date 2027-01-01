import AVFoundation

/// Renders a rough preview of a pair in memory: a loop of one song with a passage of another laid
/// over it at the loop's speed and key (Apple's time-pitch unit). Nothing is written to disk.
/// Until the singing is separated (step 5) it uses the full recordings, so it sounds crowded;
/// it is meant for judging whether beats and keys fit.
enum PairMixer {
    struct Mix: Decodable, Equatable {
        let bars: Int
        let bedStart, length, voxStart, rate, cents: Double
    }
    enum Part: String { case both, music, singing }
    struct Failure: LocalizedError { let errorDescription: String? }

    static func render(bed: URL, vox: URL, mix: Mix, part: Part) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: bed)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: file.processingFormat.sampleRate, channels: 2)!
        let n = AVAudioFrameCount((mix.length * fmt.sampleRate).rounded())
        guard n > 0 else { throw Failure(errorDescription: "The loop is empty.") }
        var layers: [AVAudioPCMBuffer] = []
        if part != .singing { layers.append(try layer(bed, from: mix.bedStart, rate: 1, cents: 0, frames: n, format: fmt)) }
        if part != .music { layers.append(try layer(vox, from: mix.voxStart, rate: mix.rate, cents: mix.cents, frames: n, format: fmt)) }
        // same loudness for both songs, then one peak limit
        let out = layers[0]
        for l in layers { scale(l, 0.12 / max(rms(l), 0.001)) }
        for l in layers.dropFirst() {
            for c in 0..<2 { for i in 0..<Int(n) { out.floatChannelData![c][i] += l.floatChannelData![c][i] } }
        }
        var peak: Float = 0
        for c in 0..<2 { for i in 0..<Int(n) { peak = max(peak, abs(out.floatChannelData![c][i])) } }
        if peak > 0.95 { scale(out, 0.95 / peak) }
        let fade = min(Int(fmt.sampleRate * 0.004), Int(n) / 2)      // the loop's ends can't click
        for c in 0..<2 { for i in 0..<fade {
            let g = Float(i) / Float(fade)
            out.floatChannelData![c][i] *= g
            out.floatChannelData![c][Int(n) - 1 - i] *= g
        } }
        return out
    }

    private static func rms(_ b: AVAudioPCMBuffer) -> Float {
        var s: Double = 0
        for c in 0..<2 { for i in 0..<Int(b.frameLength) { let x = Double(b.floatChannelData![c][i]); s += x * x } }
        return Float((s / Double(2 * max(1, b.frameLength))).squareRoot())
    }
    private static func scale(_ b: AVAudioPCMBuffer, _ g: Float) {
        for c in 0..<2 { for i in 0..<Int(b.frameLength) { b.floatChannelData![c][i] *= g } }
    }

    /// `frames` frames of a file from `start`, played at `rate` and shifted by `cents`. Rendering
    /// begins `lead` seconds early, so the time-pitch unit has settled, and its delay is cut off.
    static func layer(_ url: URL, from start: Double, rate: Double, cents: Double,
                      frames: AVAudioFrameCount, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let src = file.processingFormat, sr = src.sampleRate
        let lead = 0.5, need = Double(frames) / format.sampleRate
        let from = start - lead * rate, to = start + (need + 0.5) * rate
        let silence = AVAudioFrameCount(max(0, (-from * sr).rounded(.up)))      // before the file's start
        let first = max(0, AVAudioFramePosition((from * sr).rounded()))
        let want = AVAudioFrameCount(max(0, min(Double(file.length), to * sr) - Double(first)))
        guard want > 0, let input = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: want) else {
            throw Failure(errorDescription: "That passage runs past the end of the file.")
        }
        file.framePosition = first
        try file.read(into: input, frameCount: want)

        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch()
        let stretched = abs(rate - 1) > 1e-6 || abs(cents) > 0.5
        engine.attach(player)
        if stretched {
            pitch.rate = Float(rate)
            pitch.pitch = Float(cents)
            pitch.overlap = 16
            engine.attach(pitch)
            engine.connect(player, to: pitch, format: src)
            engine.connect(pitch, to: engine.mainMixerNode, format: src)
        } else {
            engine.connect(player, to: engine.mainMixerNode, format: src)
        }
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        if silence > 0, let quiet = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: silence) {
            quiet.frameLength = silence
            for c in 0..<Int(src.channelCount) { quiet.floatChannelData![c].update(repeating: 0, count: Int(silence)) }
            player.scheduleBuffer(quiet)
        }
        player.scheduleBuffer(input)
        player.play()
        defer { player.stop(); engine.stop() }

        let skip = Int((lead * format.sampleRate).rounded())
        let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        out.frameLength = frames
        for c in 0..<2 { out.floatChannelData![c].update(repeating: 0, count: Int(frames)) }
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var pos = 0
        while pos < skip + Int(frames) {
            let status = try engine.renderOffline(AVAudioFrameCount(min(4096, skip + Int(frames) - pos)), to: block)
            guard status == .success, block.frameLength > 0 else { throw Failure(errorDescription: "The preview couldn't be rendered.") }
            for i in 0..<Int(block.frameLength) where pos + i >= skip {
                for c in 0..<2 { out.floatChannelData![c][pos + i - skip] = block.floatChannelData![c][i] }
            }
            pos += Int(block.frameLength)
        }
        return out
    }

    /// `--mix-selftest`: clicks every half second at other speeds, pitches and sample rates must land
    /// where the bed's beats are.
    static func selftest() -> Bool {
        var ok = true
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lh-mix-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        for (rate, cents, sr, ch) in [(1.0, 0.0, 44_100.0, 2), (1.05, 0, 44_100, 2), (0.94, 0, 44_100, 2), (1.0, 200, 44_100, 2),
                                      (1.06, -200, 48_000, 1), (0.9, 100, 48_000, 2), (1.1, 0, 22_050, 1)] {
            do {
                let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: AVAudioChannelCount(ch))!
                let url = dir.appendingPathComponent("c.caf")
                try? FileManager.default.removeItem(at: url)
                let total = AVAudioFrameCount(sr * 12)
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: total)!
                b.frameLength = total
                for c in 0..<ch {
                    let d = b.floatChannelData![c]
                    for i in 0..<Int(total) {       // a short 1 kHz burst every 0.5 s
                        let t = (Double(i) / sr).truncatingRemainder(dividingBy: 0.5)
                        d[i] = t < 0.03 ? Float(sin(2 * .pi * 1000 * t) * exp(-t * 120) * 0.8) : 0
                    }
                }
                do { let f = try AVAudioFile(forWriting: url, settings: fmt.settings); try f.write(from: b) }
                // from 2.0 s: clicks expected at 0, 0.5/rate, 1/rate ... in the output
                let r = try layer(url, from: 2, rate: rate, cents: cents, frames: 44_100 * 4, format: out)
                let d = r.floatChannelData![0]
                var worst = 0.0, sum = 0.0, count = 0.0
                for k in 1..<Int(3.8 * rate / 0.5) {
                    let at = Double(k) * 0.5 / rate
                    let lo = Int((at - 0.08) * 44_100), hi = Int((at + 0.12) * 44_100)
                    let peak = (lo..<hi).map { abs(d[$0]) }.max() ?? 0
                    let hit = (lo..<hi).first { abs(d[$0]) > peak * 0.5 } ?? lo
                    let err = 1000 * (Double(hit) / 44_100 - at)
                    worst = max(worst, abs(err)); sum += err; count += 1
                }
                let pass = worst < 10
                ok = ok && pass
                print(pass ? "ok  " : "FAIL", String(format: "rate %.2f, %+.0f cents, %.0f Hz %d ch: clicks off by %+.1f ms on average, at most %.1f ms",
                                                     rate, cents, sr, ch, sum / count, worst))
            } catch { ok = false; print("FAIL", error.localizedDescription) }
        }
        return ok
    }
}
