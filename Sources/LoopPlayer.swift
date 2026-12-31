import AVFoundation
import os

/// Plays one loop on repeat and can hand over to another at an exact sample inside the current
/// one ("play this until bar 8, then that"). AVAudioPlayerNode can only hand over at a loop's
/// end, so the samples come from a source node instead. Audio stays in memory.
final class LoopPlayer {
    final class Voice {
        let tag: String
        let buffer: AVAudioPCMBuffer
        init(tag: String, buffer: AVAudioPCMBuffer) { self.tag = tag; self.buffer = buffer }
    }

    /// Shared with the audio thread; every access holds `lock`, briefly.
    private struct State {
        var current: Voice?
        var pos = 0                 // next frame of `current`
        var next: Voice?
        var untilSwitch = 0         // frames left before `next` takes over
        var fading: Voice?          // the old loop, played on for `fadeFrames` so the cut can't click
        var fadePos = 0
        var fadeLeft = 0
    }
    private var state = State()
    private var lock = os_unfair_lock_s()
    private var voices: [Voice] = []        // keeps buffers alive so none is freed on the audio thread
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private var fadeFrames = 1

    private func locked<T>(_ body: (inout State) -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body(&state)
    }

    var currentTag: String? { locked { $0.current?.tag } }

    /// Sets the loop without touching the audio device (also used by the self-test).
    func load(_ v: Voice) {
        fadeFrames = max(1, Int(v.buffer.format.sampleRate * 0.005))
        voices = [v]
        locked { $0 = State(current: v) }
    }

    func start(_ v: Voice) throws {
        stop()
        load(v)
        let n = AVAudioSourceNode(format: v.buffer.format) { [weak self] silence, _, frames, abl in
            self?.render(Int(frames), UnsafeMutableAudioBufferListPointer(abl))
            silence.pointee = false
            return noErr
        }
        engine.attach(n)
        engine.connect(n, to: engine.mainMixerNode, format: v.buffer.format)
        node = n
        do { try engine.start() } catch { stop(); throw error }
    }

    func stop() {
        if engine.isRunning { engine.stop() }
        if let n = node { engine.detach(n); node = nil }
        locked { $0 = State() }
        voices = []
    }

    /// Queues `v` to take over at the first of `points` (frames from the loop's start, the loop's
    /// end included) still at least `lead` frames away; replaces anything queued before.
    /// Returns the chosen point, or nil if nothing is playing.
    @discardableResult
    func queue(_ v: Voice, at points: [Int], lead: Int) -> Int? {
        voices.append(v)
        let chosen: Int? = locked { s in
            guard let cur = s.current else { return nil }
            let length = Int(cur.buffer.frameLength)
            let sorted = points.filter { $0 > 0 && $0 < length } .sorted() + [length]
            for lap in 0...1 {
                for p in sorted where p + lap * length - s.pos >= lead {
                    s.next = v
                    s.untilSwitch = p + lap * length - s.pos
                    return p
                }
            }
            s.next = v
            s.untilSwitch = 2 * length - s.pos
            return length
        }
        prune()
        return chosen
    }

    func cancelQueued() {
        locked { $0.next = nil }
        prune()
    }

    /// Drops buffers the audio thread no longer uses (call from the main thread).
    func prune() {
        let used = locked { [$0.current, $0.next, $0.fading] }
        voices.removeAll { v in !used.contains { $0 === v } }
    }

    func render(_ frames: Int, _ out: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        for f in 0..<frames {
            if state.next != nil, state.untilSwitch == 0 {
                state.fading = state.current
                state.fadePos = state.pos
                state.fadeLeft = fadeFrames
                state.current = state.next
                state.pos = 0
                state.next = nil
            }
            let old = state.fadeLeft > 0 ? Float(state.fadeLeft) / Float(fadeFrames) : 0
            for ch in 0..<out.count {
                guard let dst = out[ch].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var x: Float = 0
                if let c = state.current, let d = c.buffer.floatChannelData {
                    x = d[min(ch, Int(c.buffer.format.channelCount) - 1)][state.pos] * (1 - old)
                }
                if old > 0, let o = state.fading, let d = o.buffer.floatChannelData {
                    x += d[min(ch, Int(o.buffer.format.channelCount) - 1)][state.fadePos] * old
                }
                dst[f] = x
            }
            if let c = state.current { state.pos = (state.pos + 1) % Int(c.buffer.frameLength) }
            if state.next != nil { state.untilSwitch -= 1 }
            if state.fadeLeft > 0 {
                state.fadeLeft -= 1
                if let o = state.fading { state.fadePos = (state.fadePos + 1) % Int(o.buffer.frameLength) }
                if state.fadeLeft == 0 { state.fading = nil }
            }
        }
    }

    /// `--loop-selftest`: renders in small blocks, as the audio thread does, and checks each switch.
    static func selftest() -> Bool {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        func voice(_ tag: String, _ base: Float, _ n: Int) -> Voice {    // sample value = base + position
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            for ch in 0..<2 { for i in 0..<n { b.floatChannelData![ch][i] = base + Float(i) } }
            return Voice(tag: tag, buffer: b)
        }
        func run(_ p: LoopPlayer, _ total: Int) -> [Float] {
            var all: [Float] = []
            while all.count < total {
                let n = min(512, total - all.count)
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 512)!
                b.frameLength = AVAudioFrameCount(n)
                p.render(n, UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList))
                all += (0..<n).map { b.floatChannelData![1][$0] }
            }
            return all
        }
        var ok = true
        func check(_ name: String, _ pass: Bool) { print(pass ? "ok  " : "FAIL", name); ok = ok && pass }
        let n = 10_000
        // started, played `before` frames, then queued: expect the switch at frame `want`
        func trial(_ name: String, before: Int, points: [Int], lead: Int, point: Int, want: Int) {
            let p = LoopPlayer()
            p.load(voice("A", 0, n))
            var got = run(p, before)
            let chosen = p.queue(voice("B", 100_000, n), at: points, lead: lead)
            got += run(p, want + 2_000 - before)
            let fade = p.fadeFrames
            let oldOK = (0..<want).allSatisfy { got[$0] == Float($0 % n) }
            let newOK = (want + fade..<want + 2_000).allSatisfy { got[$0] == 100_000 + Float($0 - want) }
            check(name, chosen == point && oldOK && newOK && p.currentTag == "B")
        }
        trial("next phrase in this pass", before: 3_000, points: [2_500, 5_000, 7_500], lead: 100, point: 5_000, want: 5_000)
        trial("phrase too close: the one after", before: 4_950, points: [5_000, 7_500], lead: 100, point: 7_500, want: 7_500)
        trial("no phrase points: loop end", before: 3_000, points: [], lead: 100, point: n, want: n)
        trial("loop end too close: next pass", before: 9_950, points: [5_000], lead: 100, point: 5_000, want: 15_000)
        let p = LoopPlayer()
        p.load(voice("A", 0, n)); _ = run(p, 1_000)
        p.queue(voice("B", 100_000, n), at: [5_000], lead: 100)
        p.queue(voice("C", 200_000, n), at: [5_000], lead: 100)
        _ = run(p, 6_000)
        check("a second choice replaces the first", p.currentTag == "C")
        p.queue(voice("D", 300_000, n), at: [5_000], lead: 100); p.cancelQueued()
        _ = run(p, 20_000); p.prune()
        check("cancelled: keeps looping, buffers freed", p.currentTag == "C" && p.voices.count == 1)
        return ok
    }
}
