"""Two-sample lyric timing check: does this .lrc match this recording?
Usage: python anchor.py SONG_AUDIO LRC_FILE
       python anchor.py --windows LRC_FILE DURATION     (which song times to listen to; JSON)
       python anchor.py --tokens LRC_FILE < tokens.json  (match words heard while listening)
Transcribes ~45 s around the first and last sung lines with whisper.cpp, matches the
known lyric words, and reports the offset (recording time − .lrc time) at each end.
--tokens takes {"start": [[token text, song time], ...], "end": [...]} from the helper's
listening engine, so audio heard in Music never needs to be saved as a file."""
import json, os, re, subprocess, sys, tempfile, statistics
from difflib import SequenceMatcher

MODEL = os.path.expanduser("~/Library/Application Support/LyricsHelper/models/ggml-large-v3-turbo-q5_0.bin")
STAMP = re.compile(r"\[(\d+):(\d+(?:[.:]\d+)?)\]")


def parse_lrc(path):
    offset, lines = 0.0, []
    for raw in open(path, encoding="utf-8-sig", errors="replace"):
        m = re.match(r"\s*\[offset:\s*([+-]?\d+)\s*\]", raw, re.I)
        if m:
            offset = int(m.group(1)) / 1000
            continue
        stamps = STAMP.findall(raw)
        text = STAMP.sub("", raw).strip()
        text = re.sub(r"<\d+:\d+(?:[.:]\d+)?>", "", text).strip()
        for mm, ss in stamps:
            if text:
                lines.append((int(mm) * 60 + float(ss.replace(":", ".")) - offset, text))
    return sorted(lines)


def words(s):
    return re.findall(r"[a-z0-9']+", s.lower().replace("’", "'"))


def transcribe(audio, start, length, tmp):
    wav = os.path.join(tmp, "w.wav")
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-ss", f"{start:.2f}", "-t", f"{length:.2f}",
                    "-i", audio, "-ac", "1", "-ar", "16000", wav], check=True)
    base = os.path.join(tmp, "out")
    cmd = ["whisper-cli", "-m", MODEL, "-f", wav, "-ojf", "-of", base, "-np", "-l", "en",
           "-dtw", "large.v3.turbo", "-nfa"]          # DTW word times need flash attention off
    subprocess.run(cmd, capture_output=True, text=True, check=True)
    data = json.load(open(base + ".json", errors="replace"))
    return token_words([(tok["text"], start + tok["t_dtw"] / 100)
                        for seg in data["transcription"] for tok in seg["tokens"]
                        if not tok["text"].startswith("[_") and tok.get("t_dtw", -1) >= 0])


def token_words(tokens):
    """(word, start time) from whisper tokens with DTW times ((text, time) pairs)."""
    out = []
    for tok in tokens:
        text, t = tok[0], tok[1]                        # (text, time[, probability])
        w = words(text)
        if not w:
            continue
        if text.startswith(" ") or not out:
            out.append([w[0], t])
            out.extend([x, t] for x in w[1:])
        else:
            out[-1][0] += w[0]                          # continuation of a word ("low" + "ly")
            out.extend([x, t] for x in w[1:])
    return [tuple(x) for x in out]


def offsets_in(window, lines, ws, we, prior=None):
    """Where each lyric line expected in the window was heard. Lines that occur once in the
    song anchor first; repeated lines (choruses) then take the occurrence nearest that anchor."""
    T = [w for w, _ in window]
    counts = {}
    for _, text in lines:
        counts[" ".join(words(text))] = counts.get(" ".join(words(text)), 0) + 1
    cands = []
    for t, text in lines:
        if not (ws - 5 <= t <= we + 5):
            continue
        L = words(text)
        if len(L) < 3:
            continue                                       # too short to match reliably
        opts = []
        for i in range(len(T)):
            sm = SequenceMatcher(None, L, T[i:i + len(L) + 3], autojunk=False)
            blocks = [b for b in sm.get_matching_blocks() if b.size]
            if not blocks or blocks[0].a != 0 or blocks[0].b != 0:
                continue                                   # anchor on the line's first word
            score = sum(b.size for b in blocks) / len(L)
            if score >= 0.6:
                opts.append((score, window[i][1]))
        if opts:
            cands.append((t, text, counts[" ".join(L)] == 1, opts))
    unique = [(t, max(o)[1] - t) for t, _, u, o in cands if u]
    guess = prior if prior is not None else (statistics.median([d for _, d in unique]) if unique else None)
    found = []
    for t, text, u, opts in cands:
        if guess is None:
            score, heard = max(opts)
        else:
            score, heard = min(opts, key=lambda o: abs(o[1] - (t + guess)))
        found.append(dict(lrc=t, heard=heard, offset=heard - t, score=round(score, 2), text=text[:45], unique=u))
    return found


def matchable(text):
    """A line worth matching: 3+ words, mostly different (not "Ay, ay, ay" or "Ha ha ha")."""
    w = words(text)
    return len(w) >= 3 and len(set(w)) / len(w) >= 0.5


def windows(lines, dur):
    """The two ~45 s stretches of the song to listen to: around the first and last real
    lyric lines (intros like "All aboard! Ha ha ha" can't be matched reliably)."""
    good = [t for t, text in lines if matchable(text)] or [t for t, _ in lines]
    first, last = good[0], good[-1]
    out = []
    for name, ws in (("start", max(0, first - 15)), ("end", max(0, min(dur - 45, last - 30)))):
        out.append((name, ws, min(dur, ws + 45)))
    return out


def summarize(lines, heard):
    """heard: [(name, ws, we, [(word, time), ...])] -> offsets at each end."""
    result, prior = {}, None
    for name, ws, we, window in heard:
        hits = offsets_in(window, lines, ws, we, prior)
        offs = [h["offset"] for h in hits]
        med = statistics.median(offs) if offs else None
        agree = [h for h in hits if med is not None and abs(h["offset"] - med) <= 0.6]
        result[name] = dict(window=(round(ws, 1), round(we, 1)), lines=hits,
                            offset=round(statistics.median([h["offset"] for h in agree]), 2) if len(agree) >= 2 else None,
                            lrc_time=agree[0]["lrc"] if agree else None)
        prior = result[name]["offset"]          # the end is searched around the start's offset
    return result


def check(audio, lrc):
    lines = parse_lrc(lrc)
    dur = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", audio],
                               capture_output=True, text=True).stdout)
    with tempfile.TemporaryDirectory() as tmp:
        return summarize(lines, [(n, ws, we, transcribe(audio, ws, we - ws, tmp)) for n, ws, we in windows(lines, dur)])


def check_tokens(lrc, tokens):
    lines = parse_lrc(lrc)
    heard = []
    for name, ws, we in windows(lines, tokens.get("duration", 1e9)):
        if name in tokens:
            heard.append((name, ws, we, token_words([tuple(t) for t in tokens[name]])))
    return summarize(lines, heard)


if __name__ == "__main__":
    if sys.argv[1] == "--windows":
        lines = parse_lrc(sys.argv[2])
        print(json.dumps([dict(name=n, start=ws, end=we) for n, ws, we in windows(lines, float(sys.argv[3]))]))
        sys.exit(0 if lines else 1)
    if sys.argv[1] == "--tokens":
        r = check_tokens(sys.argv[2], json.load(sys.stdin))
    else:
        r = check(sys.argv[1], sys.argv[2])
    for name, v in r.items():
        print(f"{name}: window {v['window']} s → offset {v['offset']} s")
        for h in v["lines"]:
            print(f"   lrc {h['lrc']:7.2f}  heard {h['heard']:7.2f}  Δ {h['offset']:+6.2f}  ({h['score']})  {h['text']}")
    json.dump(r, open(os.environ.get("ANCHOR_OUT", "/dev/null"), "w"), default=str)
