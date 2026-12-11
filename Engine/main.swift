// lyrics-listen-engine: transcribes short audio windows handed over through a pipe.
//
// Input (stdin): one JSON line {"model": path, "windows": [{"name": "start", "start": 12.3,
// "samples": N}, ...]} followed by each window's audio, 16 kHz mono Float32, in order.
// Output (stdout): {"start": [[token text, song time, probability], ...], "end": [...]}.
//
// Audio arrives through the pipe and stays in memory: nothing is written to disk.
import Foundation

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}

let input = FileHandle.standardInput

func readLine() -> Data {
    var line = Data()
    while true {
        let b = input.readData(ofLength: 1)
        if b.isEmpty || b[b.startIndex] == 0x0A { return line }
        line.append(b)
    }
}

func readExactly(_ count: Int) -> Data {
    var d = Data(capacity: count)
    while d.count < count {
        let chunk = input.readData(ofLength: min(1 << 20, count - d.count))
        if chunk.isEmpty { fail("audio ended early") }
        d.append(chunk)
    }
    return d
}

guard let header = try? JSONSerialization.jsonObject(with: readLine()) as? [String: Any],
      let modelPath = header["model"] as? String,
      let windows = header["windows"] as? [[String: Any]] else { fail("bad header") }
// "dtw": precise word times (timing checks of short windows). Off for whole songs: DTW makes
// long transcriptions unstable, and suggestions only need times to about a second.
let useDTW = header["dtw"] as? Bool ?? true

var audio: [(name: String, start: Double, pcm: [Float])] = []
for w in windows {
    guard let name = w["name"] as? String, let start = w["start"] as? Double,
          let n = w["samples"] as? Int, n > 0, n < 16_000 * 1_800 else { fail("bad window") }
    let bytes = readExactly(n * 4)
    let pcm = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    audio.append((name, start, pcm))
}

whisper_log_set({ _, _, _ in }, nil)          // keep stderr quiet
ggml_backend_load_all()                       // Metal/CPU backends are loaded at run time
var cparams = whisper_context_default_params()
if useDTW {
    cparams.flash_attn = false                // DTW token times need flash attention off
    cparams.dtw_token_timestamps = true
    cparams.dtw_aheads_preset = WHISPER_AHEADS_LARGE_V3_TURBO
}
guard let ctx = whisper_init_from_file_with_params(modelPath, cparams) else { fail("couldn't load model") }

var params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
params.beam_search.beam_size = 5              // same as whisper-cli's defaults
params.greedy.best_of = 5
params.n_threads = 4
params.token_timestamps = !useDTW
params.print_progress = false
params.print_realtime = false
params.print_timestamps = false
params.print_special = false
let lang = strdup("en")
params.language = UnsafePointer(lang)

let eot = whisper_token_eot(ctx)
var result: [String: [[Any]]] = [:]
for w in audio {
    var tokens: [[Any]] = []
    let rc = w.pcm.withUnsafeBufferPointer { whisper_full(ctx, params, $0.baseAddress, Int32($0.count)) }
    if rc != 0 { fail("transcription failed (\(rc))") }
    for s in 0..<whisper_full_n_segments(ctx) {
        for t in 0..<whisper_full_n_tokens(ctx, s) {
            let data = whisper_full_get_token_data(ctx, s, t)
            let time = useDTW ? data.t_dtw : data.t0                  // centiseconds
            if data.id >= eot || time < 0 { continue }                // special tokens
            guard let cText = whisper_full_get_token_text(ctx, s, t) else { continue }
            tokens.append([String(cString: cText), w.start + Double(time) / 100, Double(data.p)])
        }
    }
    result[w.name] = tokens
}
whisper_free(ctx)
let out = try! JSONSerialization.data(withJSONObject: result)
FileHandle.standardOutput.write(out)
