"""Timed lyrics from a song file, on this Mac (whisper.cpp through lyrics-listen-engine).
- heard(audio): whisper words with times, transcribed in overlapping 45 s windows with DTW
  word times (short windows keep whisper stable; whole-song DTW runs drift and loop).
- align(plain lyrics, heard): known words placed on the recording -> line times.
- transcribe(heard): draft lyric lines from what was heard (no lyrics known).
Audio is decoded into memory and piped to the engine; nothing is written to disk."""
import json, os, re, subprocess
from difflib import SequenceMatcher
import suggest                                  # word normalization shared with suggestions

ENGINE = os.path.expanduser("~/Applications/Lyrics Helper.app/Contents/MacOS/lyrics-listen-engine")
MODEL = os.path.expanduser("~/Library/Application Support/LyricsHelper/models/ggml-large-v3-turbo-q5_0.bin")
WIN, STEP = 45.0, 30.0
DEMUCS_PY = os.path.expanduser("~/Library/Application Support/LyricsHelper/demucs-venv/bin/python")
last_vocals = {}                                # stats from the last Demucs run


def heard(audio, vocals=False):
    """[(norm word, display word, time, probability)] for the whole song, plus duration.
    vocals=True: whisper hears only the singing, isolated by Demucs (tools/vocals.py)."""
    if vocals:
        r = subprocess.run([DEMUCS_PY, os.path.join(os.path.dirname(__file__), "vocals.py"), audio],
                           capture_output=True, check=True)
        pcm = r.stdout
        last_vocals.clear()
        last_vocals.update(json.loads(r.stderr.decode().strip().splitlines()[-1]))
    else:
        pcm = subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", audio, "-map", "0:a:0", "-ac", "1",
                              "-ar", "16000", "-f", "f32le", "-"], capture_output=True, check=True).stdout
    dur = len(pcm) / 4 / 16000
    starts, s = [], 0.0
    while True:
        starts.append(s)
        if s + WIN >= dur:
            break
        s += STEP
    windows, body = [], []
    for i, s in enumerate(starts):
        e = min(dur, s + WIN)
        a, b = int(s * 16000) * 4, int(e * 16000) * 4
        windows.append(dict(name=str(i), start=s, samples=(b - a) // 4))
        body.append(pcm[a:b])
    header = json.dumps(dict(model=MODEL, dtw=True, windows=windows)).encode() + b"\n"
    r = subprocess.run([ENGINE], input=header + b"".join(body), capture_output=True)
    del pcm, body
    if r.returncode != 0:
        raise RuntimeError("engine failed: " + r.stderr.decode(errors="replace")[:200])
    tokens = json.loads(r.stdout)
    out = []
    overlap = (WIN - STEP) / 2
    for i, s in enumerate(starts):
        lo = s + overlap if i > 0 else -1
        hi = s + WIN - overlap if i < len(starts) - 1 else 1e9
        words = suggest.heard_words(tokens.get(str(i), []))
        out.extend(w for w in words if lo <= w[2] < hi)      # each moment from one window only
    return out, dur


HEADER = re.compile(r"^\s*[\[(](verse|chorus|bridge|intro|outro|hook|pre-chorus|refrain|instrumental|"
                    r"repeat|x\d|\d+x)[^\])]*[\])]\s*$", re.I)


def plain_lines(text):
    """Lyric lines from Music's plain lyrics: [(text, verse number)]. Blank lines separate
    verses; section headings ("[Chorus]") are dropped."""
    lines, verse, gap = [], 0, False
    for raw in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        t = raw.strip()
        if not t:
            gap = True
            continue
        if HEADER.match(t) or not suggest.word_spans(t):
            continue
        if gap and lines:
            verse += 1
        gap = False
        lines.append((t, verse))
    return lines


def _line_score(L, H, j):
    """How well lyric line L (words) matches heard words starting at H[j]: share of L heard,
    in order, within a little more than L's length. The line must start at j (its first or
    second or third word heard there), so a line can't be matched by its tail alone."""
    if H[j] not in L[:3]:
        return 0.0, 0
    span = H[j:j + len(L) + 3]
    sm = SequenceMatcher(None, L, span, autojunk=False)
    blocks = [b for b in sm.get_matching_blocks() if b.size]
    hit = sum(b.size for b in blocks)
    used = (blocks[-1].b + blocks[-1].size) if blocks else 1
    return hit / len(L), used


def align(lines, words, verses=None, found_out=None):
    """Line start times for known lyrics. lines: [text]; verses: verse number per line.
    Returns ([(time, text)], share of lines found in the recording).
    Every line is placed in order along the heard words (dynamic programming), so a repeated
    chorus can't jump to another repeat; partial matches count, so one misheard word doesn't
    lose a line. Lines not found are put next to the found lines of their own verse."""
    verses = verses or [0] * len(lines)
    Ls = [[w for _, _, w in suggest.word_spans(t)] for t in lines]
    H = [w[0] for w in words]
    n, m = len(lines), len(H)
    NEG = -1.0
    # best[i][j]: best total score placing lines i.. using heard words j..
    best = [[0.0] * (m + 1) for _ in range(n + 1)]
    choice = [[None] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        L = Ls[i]
        need = 0.5 if len(L) >= 3 else 0.99           # short lines must match fully
        for j in range(m, -1, -1):
            b, c = best[i + 1][j], ("skip",)            # line not found
            if j < m and best[i][j + 1] > b:
                b, c = best[i][j + 1], ("next",)        # line starts later
            if j < m and L:
                sc, used = _line_score(L, H, j)
                if sc >= need:
                    v = sc + best[i + 1][j + max(1, used)]
                    if v >= b - 1e-9:                   # ties: the earliest place wins
                        b, c = v, ("here", used)
            best[i][j], choice[i][j] = b, c
    found, i, j = {}, 0, 0
    while i < n:
        c = choice[i][j]
        if c[0] == "skip":
            i += 1
        elif c[0] == "next":
            j += 1
        else:
            lead = 0.3 * Ls[i][:3].index(H[j])           # started on its 2nd/3rd word
            found[i] = words[j][2] - lead
            j += max(1, c[1]); i += 1
    if found_out is not None:
        found_out.update(found)                         # line index -> heard time (found lines only)
    if not found:
        return [], 0.0
    nw = [max(1, len(L)) for L in Ls]
    pace = lambda k: 0.35 * nw[k] + 0.6                 # typical time a line takes
    times = [found.get(k) for k in range(n)]
    for k in range(n):
        if times[k] is not None:
            continue
        before = max((x for x in found if x < k), default=None)
        after = min((x for x in found if x > k), default=None)
        same_b = before is not None and verses[before] == verses[k]
        same_a = after is not None and verses[after] == verses[k]
        if before is not None and after is not None and (same_b == same_a):
            # same verse as both (or neither): spread by word count between them
            span = sum(nw[before:after]) or 1
            times[k] = found[before] + (found[after] - found[before]) * sum(nw[before:k]) / span
        elif same_b or after is None:
            times[k] = found[before] + sum(pace(x) for x in range(before, k))
        else:
            times[k] = found[after] - sum(pace(x) for x in range(k, after))
    for k in range(1, n):                               # keep lines in order
        times[k] = max(times[k], times[k - 1] + 0.1)
    return [(max(0.0, t), lines[k]) for k, t in enumerate(times)], len(found) / n


def transcribe(words, min_words=25):
    """Draft lines from heard words: a new line at a pause, sentence end, or 10 words.
    Returns [] when too little was sung (instrumental, or whisper heard only noise)."""
    good = [w for w in words if w[3] >= 0.3]
    if len(good) < min_words:
        return []
    lines, cur = [], []
    for k, (_, disp, t, p) in enumerate(words):
        if cur and (t - cur[-1][1] > 1.2 or len(cur) >= 10):
            lines.append(cur); cur = []
        cur.append((disp, t))
        if re.search(r"[.?!]$", disp):
            lines.append(cur); cur = []
    if cur:
        lines.append(cur)
    out = []
    for ln in lines:
        text = " ".join(d for d, _ in ln)
        out.append((ln[0][1], text[:1].upper() + text[1:]))
    return out


def stamp(t):
    t = max(0.0, t)
    return f"[{int(t // 60):02d}:{t % 60:05.2f}]"


def lrc_text(song, lines, method, duration):
    head = [f"[ar:{song['artist']}]", f"[ti:{song['name']}]",
            f"[length:{int(duration // 60):02d}:{int(duration % 60):02d}]",
            f"[re:LyricsHelper {method}]"]
    return "\n".join(head + [stamp(t) + text for t, text in lines]) + "\n"
